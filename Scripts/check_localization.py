"""Проверка строк при чистой сборке iOS. Запускать из корня проекта с путём к DerivedData."""
from collections import defaultdict
import json
from pathlib import Path
import plistlib
import re
import sys


# Один ключ встречается и в TabView, и в заголовке экрана. Если в одном из этих
# мест появится обычный String, общий список ключей останется прежним.
SCENARIOS = {
    "AppRootView.swift": {"Обзор", "Операции", "Импорт", "Счета", "Настройки", "Восстановление"},
    "AnalyticsScreen.swift": {
        "Обзор", "Расходы", "Доходы", "Баланс", "Расходов нет", "Не удалось загрузить данные для обзора.",
        "Импортируйте выписку или добавьте операцию — здесь появятся траты по категориям",
    },
    "TransactionsScreen.swift": {
        "Операции", "Операций пока нет", "Импортируйте выписку или добавьте операцию вручную",
        "Разобрать без категории", "Не удалось сохранить операцию. Проверьте данные и повторите попытку.",
        "После операции остаток на счёте выйдет за допустимые пределы. Исправьте сумму и повторите попытку.",
        "Операция сохранена, но не удалось подобрать правило категории.",
        "Операция сохранена, но не удалось применить правило категории.",
    },
    "AddTransactionForm.swift": {"Новая операция", "Сумма", "Дата"},
    "TransactionDetailView.swift": {"Операция", "Возврат", "Удалить операцию?"},
    "QuickReviewView.swift": {
        "Разбор трат", "Разложим траты по категориям", "Начать", "Категория",
        "Другая категория", "Отложить на 30 дней",
    },
    "MerchantPurchases.swift": {
        "Итого", "Все операции (%lld)", "В обработке",
    },
    "QuickReviewChannelCard.swift": {
        "Порядок платежей", "Сначала новые", "Сначала крупные", "Сначала частые суммы",
        "Платежей по %@ · %lld", "Остальные платежи", "На каждом счёте все суммы разные.",
        "У платежей на одну сумму могут быть разные получатели. Проверь счёт и даты перед выбором.",
        "Часть платежей изменилась. Открой разбор заново, чтобы увидеть обновлённый список.",
        "Отметить группу", "Снять отметки в группе",
        "Платежи сгруппированы по валюте. В каждой валюте сначала крупные суммы.",
        "Один ответ", "Разные", "На свои счета", "Другим людям", "Оплата", "Пропустить", "Сохранить",
    },
    "QuickReviewSummary.swift": {
        "Расходы за всё время", "По количеству %@ → %@", "По сумме %@ → %@",
        "Расходы к разбору %lld · %@", "Возвраты без категории · %lld", "Готово",
    },
    "UncategorizedScreen.swift": {
        "Запомнили категорию «%@» для этого места", "Назначили категорию «%@»",
        "Без категории", "Операций без категории нет", "Не удалось сохранить результаты разбора операций.",
    },
    "ImportScreen.swift": {
        "Импорт", "Выбрать файл выписки", "Поддерживаемые банки", "Предупреждения",
        "Не получилось", "Импорт завершён", "Разложить по категориям", "Снятие наличных", "Перевод",
        "Сохранить выбор", "Заменить начальный остаток",
        "Я проверил платежи и подтверждаю итог для счёта «%@»",
    },
    "PostingReviewSections.swift": {
        "Сверяем платежи…", "Сравнить платежи", "Пропустить как повтор", "Пропустить как №%lld",
    },
    "ImportModel.swift": {
        "Не удалось открыть PDF.", "Формат файла не поддерживается.", "Нет операций для импорта.",
        "PDF защищён паролем. Выгрузите выписку без пароля.",
        "Не удалось прочитать файл. Сохраните CSV в кодировке UTF-8 или Windows-1251.",
        "Не удалось разобрать выписку: не найдено «%@».",
        "Не удалось разобрать выписку: строка %lld, %@ «%@».",
        "Не удалось загрузить историю импорта.", "Не удалось отменить импорт.",
        "Не удалось сохранить операции из выписки. Повторите импорт.",
        "Не удалось сверить платежи. Выберите файл ещё раз.",
    },
    "ParseWarning.swift": {
        "Отложено операций (%lld). Неясно, какие списания соответствуют холдам. Эти операции пропущены, чтобы не учесть сумму дважды.",
        "Страница %lld. Часть суммы оказалась между двумя операциями. Соседние строки пропущены. Проверьте выписку.",
        "Страница %lld. Непонятно, к какой операции относится фрагмент перед первой датой. Проверьте описания.",
        "Отложены операции с возможными дублями или холдами (%lld). Импортируйте полную выписку без ошибок.",
        "Строка %lld: %@", "Не удалось разобрать операцию №%lld: %@",
        "Импорт неполный. Проверьте операции на странице %lld без шапки таблицы.",
        "Сумма операций не сходится с балансом выписки: ожидалось %@, получилось %@",
        "Отложены операции, похожие на сохранённые холды (%lld). Импортируйте полную выписку без ошибок.",
    },
    "AccountsScreen.swift": {
        "Счета", "Нет счетов", "Добавьте карту, счёт или наличные", "Новый счёт", "Не удалось сохранить счёт.",
        "Общий баланс", "Не удалось загрузить курсы валют.", "Повторить загрузку курсов",
        "Остатки по счетам недоступны. Повторите загрузку.", "Список счетов недоступен. Повторите загрузку.",
        "Данные счёта изменились. Проверьте их перед сохранением.", "Оставить мои правки",
        "Счёт удалён или его валюта изменилась. Закройте форму и проверьте список счетов.",
        "Не удалось удалить счёт.", "Не удалось удалить счёт. Проверьте актуальные данные и повторите попытку.",
    },
    "SettingsScreen.swift": {"Настройки", "Основная валюта", "Тема", "Безопасность", "Категории"},
    "Appearance.swift": {"Как в системе", "Светлая", "Тёмная"},
    "DomainDisplay.swift": {"Карта", "Текущий счёт", "Вклад", "Наличные"},
    "CategoryEditor.swift": {"Новая категория", "Категория", "Скрыть"},
    "CategoriesScreen.swift": {"Категории", "Расходы", "Доходы", "Не удалось загрузить правила категорий."},
    "BackupSection.swift": {
        "Сохранить резервную копию", "Восстановить из копии", "Повторить попытку",
        "Резервная копия сохранена.", "Не удалось сохранить копию. Проверьте свободное место и повторите попытку.",
    },
    "AppLock.swift": {"Включить блокировку MoneyTalks", "Выключить блокировку MoneyTalks", "Разблокировать MoneyTalks"},
    "ErrorAlert.swift": {"Что-то пошло не так"},
}
FACE_ID = "NSFaceIDUsageDescription"
CYRILLIC = re.compile(r"[А-Яа-яЁё]")


def extracted(directory):
    """Объединяет данные архитектур, сохраняя привязку ключа к исходному файлу."""
    sources = defaultdict(set)
    for path in directory.rglob("*.stringsdata"):
        data = json.loads(path.read_text(encoding="utf-8"))
        source = Path(data.get("source", path.with_suffix(".swift"))).name
        sources[source].update(item["key"] for item in data["tables"].get("Localizable", []))
    if not sources:
        sys.exit(f"Нет данных о локализации в {directory}. Проверьте SWIFT_EMIT_LOC_STRINGS.")
    return sources


def missing_scenarios(sources):
    for source, keys in SCENARIOS.items():
        for key in sorted(keys - sources.get(source, set())):
            yield f"{source} — Xcode не извлёк {key!r}. Проверьте локализацию и SWIFT_EMIT_LOC_STRINGS."


def category_keys(source):
    """DomainDisplay строит ключ из systemKey во время выполнения, Swift его не извлекает."""
    keys = re.findall(r'^\s*(?:expense|income)\(\s*"([^"]+)"', source, re.MULTILINE)
    if not keys:
        sys.exit("Не найдены системные категории. Проверьте формат SystemCategories.swift.")
    return {f"category.{key}" for key in keys}


def translated(entry, allow_empty=False):
    """Каждый вариант, включая формы множественного числа, должен быть готов."""
    unit = entry.get("stringUnit")
    if unit is not None and not (
        unit.get("state") == "translated" and ((unit.get("value") or "").strip() or allow_empty)
    ):
        return False
    # При нескольких числах Xcode хранит формы каждого аргумента отдельно.
    if not all(translated(item, allow_empty) for item in entry.get("substitutions", {}).values()):
        return False
    variants = entry.get("variations", {})
    if not variants:
        return unit is not None
    return all(
        options and all(translated(child, allow_empty) for child in options.values())
        for options in variants.values()
    )


FORMAT = re.compile(
    r"%%|%(?:(\d+)\$)?[-+ 0#']*(\*|\d+)?(?:\.(\*|\d+))?"
    r"(@|(?:hh|ll|[hljztqL])?[diuoxXfFeEgGaAcCsSpnDOU])"
)


def arguments(value):
    """Сравниваем позиции и типы аргументов, включая ширину и точность через звёздочку."""
    result = []
    for match in FORMAT.finditer(value):
        position, width, precision, kind = match.groups()
        if not kind:
            continue
        for parameter in (width, precision):
            if parameter == "*":
                result.append((len(result) + 1, "d"))
        result.append((int(position) if position else len(result) + 1, kind))
    return sorted(result)


def translated_forms(entry, expected, form=None):
    """Обходим каждую форму каталога, включая подстановки Xcode с собственным типом."""
    substitutions = entry.get("substitutions", {})
    if "stringUnit" in entry:
        value = entry["stringUnit"]["value"]
        for name, child in substitutions.items():
            specifier = child.get("formatSpecifier", "")
            position = child.get("argNum")
            placeholder = (str(position) + "$" if position else "") + specifier
            value = value.replace(f"%#@{name}@", "%" + placeholder)
        actual = arguments(value)
        # В «One account» числовой аргумент может быть выражен словом.
        implicit = (form in ("zero", "one", "two") and not actual and len(expected) == 1
                    and expected[0][1].endswith(("d", "i", "u")))
        yield value, actual == expected or implicit, bool(substitutions)
    for axis, options in entry.get("variations", {}).items():
        for name, child in options.items():
            yield from translated_forms(child, expected, name if axis == "plural" else form)
    for child in substitutions.values():
        specifier = child.get("formatSpecifier")
        child_args = arguments("%" + specifier) if specifier else expected
        yield from translated_forms(child, child_args)


def bundled(app, table, language):
    """Читаем ресурсы главного bundle, в который обращаются SwiftUI и Bundle.main."""
    folder = app / f"{language}.lproj"
    values = {}
    for suffix in ("strings", "stringsdict"):
        path = folder / f"{table}.{suffix}"
        if path.is_file():
            values.update(plistlib.loads(path.read_bytes()))
    if not values:
        sys.exit(f"В MoneyTalks.app нет строк {language}.lproj/{table}.")
    return values


def load_catalog(path):
    """Xcode и json.loads могут выбрать разные переводы, если в объекте повторился ключ."""
    def unique_keys(pairs):
        values = {}
        for key, value in pairs:
            if key in values:
                raise ValueError(f"{path.name} — повторный ключ {key!r}")
            values[key] = value
        return values

    return json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique_keys)


def check_table(table, keys, catalog, resources):
    if catalog.get("sourceLanguage") != "ru":
        yield f"{table} — исходный язык должен быть ru."
    for key in sorted(keys):
        if key not in catalog["strings"]:
            yield f"{table} — отсутствует ключ {key!r}"
            continue
        locales = catalog["strings"][key].get("localizations", {})
        symbolic = table == "InfoPlist" or key.startswith("category.")
        for lang, values in resources.items():
            label = f"{table} ({lang}) {key!r}"
            # Для русского текста Xcode обычно не создаёт запись в ru.lproj.
            # У системных идентификаторов сам ключ не годится для показа.
            if lang == "ru" and lang not in locales and not symbolic:
                if values.get(key, key) != key:
                    yield f"{label} — в приложении остался другой русский текст."
                continue
            entry = locales.get(lang, {})
            if not translated(entry, allow_empty=not key):
                yield f"{label} — нет завершённого перевода."
                continue
            if key not in values:
                yield f"{label} — нет в MoneyTalks.app."
                continue
            # Для простых строк сверяем и фактическую сборку. Формы в .stringsdict
            # устроены иначе, поэтому их аргументы и язык проверяем в самом каталоге.
            if not ("variations" in entry or "substitutions" in entry) and values[key] != entry["stringUnit"]["value"]:
                yield f"{label} — перевод в MoneyTalks.app отличается от каталога."
            for value, compatible, is_template in translated_forms(entry, arguments(key)):
                if not compatible:
                    yield f"{label} — изменились аргументы форматирования."
                if lang == "en" and CYRILLIC.search(value):
                    yield f"{label} — кириллица в английском переводе."
                # У составного шаблона «%#@count@» слова находятся только
                # в дочерних формах. Их проверяет следующий шаг обхода.
                placeholder_only = is_template and not FORMAT.sub("", value).strip()
                if (lang == "ru" and (symbolic or CYRILLIC.search(key))
                        and not placeholder_only and not CYRILLIC.search(value)):
                    yield f"{label} — нет русского текста."


def bank_keys(source):
    """Имена выбираются парсером динамически и не попадают в извлечение SwiftUI."""
    return set(re.findall(r'BankInfo\(\s*id:\s*"by\.[^"]+",\s*name:\s*"([^"]+)"', source))


def pdf_type_names(info):
    """Система ищет перевод описания PDF по значению CFBundleTypeName из готового приложения."""
    return {
        item["CFBundleTypeName"] for item in info.get("CFBundleDocumentTypes", [])
        if "com.adobe.pdf" in item.get("LSItemContentTypes", []) and item.get("CFBundleTypeName")
    }


def main(derived_data):
    build = derived_data / "Build"
    apps = list((build / "Products").glob("*-iphonesimulator/MoneyTalks.app"))
    if len(apps) != 1:
        sys.exit("Нужна одна сборка MoneyTalks.app для iOS Simulator в отдельном DerivedData.")
    app = apps[0]
    intermediate = build / "Intermediates.noindex"
    package = extracted(intermediate / "FinanceKit.build" / app.parent.name)
    target = extracted(intermediate / "MoneyTalks.build" / app.parent.name)
    swift_keys = set().union(*package.values(), *target.values())
    source = Path("Packages/FinanceKit/Sources/Persistence/SystemCategories.swift")
    categories = category_keys(source.read_text(encoding="utf-8"))
    banks = bank_keys(Path("Packages/FinanceKit/Sources/BankParsersBY/BankParsersBY.swift").read_text(encoding="utf-8"))
    issues = list(missing_scenarios(package))
    if not banks:
        issues.append("Не удалось извлечь названия банков для проверки перевода.")
    info = plistlib.loads((app / "Info.plist").read_bytes())
    if info.get("CFBundleDevelopmentRegion") != "ru" or not info.get(FACE_ID):
        issues.append("Проверьте исходный язык и описание запроса Face ID в Info.plist.")
    pdf_names = pdf_type_names(info)
    if not pdf_names:
        issues.append("Не найдено название типа документа PDF в Info.plist.")
    for table, keys in (("Localizable", swift_keys | categories | banks), ("InfoPlist", {FACE_ID} | pdf_names)):
        catalog = load_catalog(Path(f"MoneyTalks/{table}.xcstrings"))
        resources = {lang: bundled(app, table, lang) for lang in ("ru", "en")}
        issues.extend(check_table(table, keys, catalog, resources))
    for issue in issues:
        print(issue)
    print(f"Ключей Swift — {len(swift_keys)}, категорий — {len(categories)}, банков и кошельков — {len(banks)}, проверены Face ID и название PDF. Замечаний — {len(issues)}.")
    return 1 if issues else 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Укажите путь к DerivedData после сборки с SWIFT_EMIT_LOC_STRINGS=YES.")
    try:
        sys.exit(main(Path(sys.argv[1])))
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        sys.exit(f"Не удалось прочитать данные локализации — {error}")
