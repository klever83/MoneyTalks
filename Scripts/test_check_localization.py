"""Регрессии проверки локализации. Запуск из корня проекта через python3 -m unittest discover -s Scripts."""
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from check_localization import (
    FACE_ID, SCENARIOS, arguments, bank_keys, category_keys, check_table, load_catalog, missing_scenarios, pdf_type_names, translated,
)


def unit(value, state="translated"):
    return {"stringUnit": {"state": state, "value": value}}


def issues(key, english, russian=None, table="Localizable", resources=None):
    """По умолчанию имитируем сборку Xcode без явной записи для русского ключа."""
    locales = {"en": unit(english)}
    if russian is not None:
        locales["ru"] = unit(russian)
    catalog = {"sourceLanguage": "ru", "strings": {key: {"localizations": locales}}}
    if resources is None:
        resources = {"en": {key: english}, "ru": {} if russian is None else {key: russian}}
    return list(check_table(table, {key}, catalog, resources))


class CatalogTests(unittest.TestCase):
    def test_committed_catalogs_have_unique_keys(self):
        app = Path(__file__).resolve().parents[1] / "MoneyTalks"
        for name in ("Localizable.xcstrings", "InfoPlist.xcstrings"):
            with self.subTest(name=name):
                self.assertIn("strings", load_catalog(app / name))

    def test_reject_duplicate_even_when_values_match(self):
        cases = (
            ('{"strings":{"Выберите счёт":"Select an account","Выберите счёт":"Choose an account"}}', "Выберите счёт"),
            ('{"strings":{"a":1,"a":1}}', "a"),
            ('{"strings":{"a":{"localizations":{"en":{},"en":{}}}}}', "en"),
        )
        with TemporaryDirectory() as folder:
            path = Path(folder) / "Localizable.xcstrings"
            for data, key in cases:
                with self.subTest(data=data):
                    path.write_text(data, encoding="utf-8")
                    with self.assertRaises(ValueError) as error:
                        load_catalog(path)
                    self.assertIn(path.name, str(error.exception))
                    self.assertIn(repr(key), str(error.exception))

    def test_keys_can_repeat_in_different_objects_and_catalogs(self):
        with TemporaryDirectory() as folder:
            for name in ("Localizable.xcstrings", "InfoPlist.xcstrings"):
                path = Path(folder) / name
                path.write_text('{"strings":{"a":{"en":"same"},"b":{"en":"same"}}}', encoding="utf-8")
                self.assertEqual(len(load_catalog(path)["strings"]), 2)


class LocalizationTests(unittest.TestCase):
    def test_missing_key_and_source_language(self):
        catalog = {"sourceLanguage": "en", "strings": {}}
        errors = list(check_table("Localizable", {"Счета"}, catalog, {"en": {}, "ru": {}}))
        self.assertEqual(len(errors), 2)
        self.assertIn("ru", errors[0])
        self.assertIn("Счета", errors[1])

    def test_tab_and_screen_are_checked_separately(self):
        for source in ("AppRootView.swift", "AnalyticsScreen.swift"):
            with self.subTest(source=source):
                sources = {**SCENARIOS, source: SCENARIOS[source] - {"Обзор"}}
                self.assertIn("Обзор", set().union(*sources.values()))
                errors = list(missing_scenarios(sources))
                self.assertEqual(len(errors), 1)
                self.assertIn(source, errors[0])

    def test_import_accounts_and_backup_need_extracted_messages(self):
        for source, key in (
            ("ImportModel.swift", "Не удалось разобрать выписку: строка %lld, %@ «%@»."),
            ("ParseWarning.swift", "Не удалось разобрать операцию №%lld: %@"),
            ("ImportModel.swift", "Не удалось сверить платежи. Выберите файл ещё раз."),
            ("ImportScreen.swift", "Я проверил платежи и подтверждаю итог для счёта «%@»"),
            ("PostingReviewSections.swift", "Пропустить как №%lld"),
            ("AccountsScreen.swift", "Не удалось загрузить курсы валют."),
            ("AccountsScreen.swift", "Остатки по счетам недоступны. Повторите загрузку."),
            ("AccountsScreen.swift", "Данные счёта изменились. Проверьте их перед сохранением."),
            ("AccountsScreen.swift", "Оставить мои правки"),
            ("AccountsScreen.swift", "Не удалось удалить счёт. Проверьте актуальные данные и повторите попытку."),
            ("BackupSection.swift", "Не удалось сохранить копию. Проверьте свободное место и повторите попытку."),
        ):
            with self.subTest(source=source):
                sources = {**SCENARIOS, source: SCENARIOS[source] - {key}}
                errors = list(missing_scenarios(sources))
                self.assertEqual(len(errors), 1)
                self.assertIn(source, errors[0])
                self.assertIn(key, errors[0])

    def test_pdf_type_uses_name_from_built_plist(self):
        key = "Выписка PDF"
        info = {"CFBundleDocumentTypes": [
            {"CFBundleTypeName": "Другое", "LSItemContentTypes": ["public.text"]},
            {"CFBundleTypeName": key, "LSItemContentTypes": ["com.adobe.pdf"]},
        ]}
        self.assertEqual(pdf_type_names(info), {key})
        self.assertEqual(pdf_type_names({}), set())
        self.assertTrue(issues(key, "PDF statement", table="InfoPlist"))
        self.assertTrue(issues(key, key, key, "InfoPlist"))
        self.assertFalse(issues(key, "PDF statement", key, "InfoPlist"))

    def test_bank_keys(self):
        source = 'BankInfo(id: "by.test", name: "Банк", country: "BY", hasOverlappingFormats: true)'
        self.assertEqual(bank_keys(source), {"Банк"})
        self.assertTrue(issues("Банк", "Банк"))
        self.assertFalse(issues("Банк", "Bank"))

    def test_explicit_russian_for_dynamic_categories(self):
        keys = category_keys('    expense("food", "Еда", "fork", "#fff"),\n    income("pay", "Оплата", "star", "#aaa")')
        self.assertEqual(keys, {"category.food", "category.pay"})
        self.assertTrue(issues("category.food", "Food"))
        self.assertFalse(issues("category.food", "Food", "Еда"))

    def test_face_id_needs_both_languages(self):
        self.assertTrue(issues(FACE_ID, "Protect your data", table="InfoPlist"))
        self.assertTrue(issues(FACE_ID, " ", "Защита данных", "InfoPlist"))
        self.assertFalse(issues(FACE_ID, "Protect your data", "Защита данных", "InfoPlist"))

    def test_russian_source_and_shared_names(self):
        self.assertFalse(issues("Расходов нет", "No expenses"))
        self.assertFalse(issues("Face ID", "Face ID", "Face ID"))
        self.assertFalse(issues(" · ", " · "))
        self.assertTrue(issues("Обзор", "Overview расходов"))
        self.assertTrue(issues("Обзор", " \t "))

    def test_bundle_must_match_catalog(self):
        for en in ({}, {"Счета": "Счета"}, {"Счета": "Old title"}):
            with self.subTest(en=en):
                self.assertTrue(issues("Счета", "Accounts", resources={"en": en, "ru": {}}))

    def test_format_arguments(self):
        self.assertFalse(issues("Файл %@, строка %lld", "Line %2$lld in %1$@"))
        self.assertEqual(arguments("%% %@"), [(1, "@")])
        self.assertTrue(issues("Операций: %lld", "Transactions"))
        self.assertTrue(issues("Операций: %lld", "Transactions: %@"))
        self.assertTrue(issues("%@ из %@", "%1$@ of %1$@"))

    def test_extra_and_escaped_arguments(self):
        for extra in ("%s", "%p", "%2$zu", "%04X", "%.02f", "%*.*f", "%c"):
            with self.subTest(extra=extra):
                self.assertTrue(issues("Операций: %lld", "Transactions: %lld " + extra))
        self.assertFalse(issues("Объём %lld%%", "Volume %lld%%"))
        self.assertEqual(arguments("%*.*f"), [(1, "d"), (2, "d"), (3, "f")])

    def test_language_and_arguments_in_variations(self):
        key = "Счетов: %lld"
        plural = {"one": unit("One account"), "other": unit("%lld accounts")}
        entry = {"variations": {"plural": plural}}
        compound = {**unit("%#@count@"), "substitutions": {"count": {
            **entry, "argNum": 1, "formatSpecifier": "lld",
        }}}
        for item in (entry, compound):
            catalog = {"sourceLanguage": "ru", "strings": {key: {"localizations": {"en": item}}}}

            def errors():
                return list(check_table("Localizable", {key}, catalog, {"en": {key: {}}, "ru": {}}))

            self.assertFalse(errors())
            plural["other"] = unit("%@ неверно")
            self.assertEqual(len(errors()), 2)
            plural["other"] = unit("%lld accounts")
            plural["one"] = unit("%s account")
            self.assertEqual(len(errors()), 1)
            plural["one"] = unit("One account")

    def test_russian_compound_template_checks_words_in_children(self):
        key = "Счетов: %lld"
        plural = {"one": unit("Один счёт"), "other": unit("%lld счетов")}
        entry = {**unit("%#@count@"), "substitutions": {"count": {
            "argNum": 1, "formatSpecifier": "lld", "variations": {"plural": plural},
        }}}
        catalog = {"sourceLanguage": "ru", "strings": {key: {"localizations": {"ru": entry}}}}

        def errors():
            return list(check_table("Localizable", {key}, catalog, {"ru": {key: {}}}))

        self.assertFalse(errors())
        for broken in ("%lld accounts", "%lld"):
            with self.subTest(broken=broken):
                plural["other"] = unit(broken)
                self.assertEqual(len(errors()), 1)

    def test_every_plural_form_is_required(self):
        plural = {"one": unit("One account"), "other": unit("%lld accounts")}
        entry = {"variations": {"plural": plural}}
        self.assertTrue(translated(entry))
        compound = {**unit("%#@count@"), "substitutions": {"count": entry}}
        self.assertTrue(translated(compound))
        plural["other"] = unit("%lld accounts", "needs_review")
        self.assertFalse(translated(compound))
        self.assertFalse(translated(entry))
        plural["other"] = unit(" ")
        self.assertFalse(translated(entry))
