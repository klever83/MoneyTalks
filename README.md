# MoneyTalks

iOS-приложение для учёта личных финансов: счета и наличные, импорт выписок белорусских банков,
категоризация, аналитика с графиками, мультивалютность (BYN, USD, EUR, RUB).

[Оформить задачу](https://github.com/klever83/MoneyTalks/issues/new/choose) · [Работа команды от требования до приёмки](docs/PROJECT.md#от-требования-до-приёмки)

При работе над задачами следуйте этому порядку, включая независимое ревью и передачу контекста.
Для продолжения работы откройте [карту MVP](docs/PROJECT.md) и [журнал решений](docs/DECISIONS.md).
Общие компоненты SwiftUI и проверка крупных шрифтов описаны в [руководстве по интерфейсу](docs/INTERFACE.md).
Приоритет и статус каждой задачи смотрите на [доске](https://github.com/users/klever83/projects/1/views/1).

Архитектурный документ: https://claude.ai/artifact/L377kdMDNaY4iuQZ6QdQZ7

## Требования

- Xcode 16+ (проект использует synchronized folders, objectVersion 77)
- iOS 18+

## Структура

```
MoneyTalks.xcodeproj        тонкий app-таргет: только точка входа и ресурсы
MoneyTalks/                 MoneyTalksApp.swift, Assets, Localizable.xcstrings (RU + EN)
Packages/FinanceKit/        весь код приложения, модули SPM
  Domain                    Money, Currency, Account, FinanceTransaction, FinanceCategory, CategoryRule, MerchantNormalizer, протоколы репозиториев
  Persistence               GRDB (SQLite): миграции, записи, репозитории (категории, правила, операции)
  StatementImport           протокол StatementParser, реестр парсеров, CSV, суммы, дедупликация
  BankParsersBY             парсеры выписок банков Беларуси и кошелька «Оплати»
  Categorization            движок правил, «всегда так», встроенные правила (мерчанты Беларуси, MCC), разбор «Без категории»
  ExchangeRates             курсы НБ РБ
  Analytics                 итоги, стороны операций (возвраты), диаграммы расходов; агрегаты в SQL — Persistence
  DesignSystem              форматирование сумм, тема, общие компоненты
  Feature*                  экраны + view model (MVVM на @Observable)
  AppComposition            сборка зависимостей и корневой TabView
```

Зависимости идут только сверху вниз: фичи знают протоколы из `Domain`, но не GRDB и не конкретные банки.

Исключение: протокол `AnalyticsRepository` и его типы (`PeriodSummary`, `CategoryTotal`, `AnalyticsSide`) лежат в `Analytics`, а не в `Domain`. Это модель аналитики, а не общий домен. Поэтому `Persistence` зависит от `Analytics`. Цикла нет: `Analytics` зависит только от `Domain`.

## Сборка и тесты

```bash
# Тесты пакета (быстро, на macOS)
swift test --package-path Packages/FinanceKit

# Сборка приложения
xcodebuild build -project MoneyTalks.xcodeproj -scheme MoneyTalks \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO
```

По запросу запустите [проверку импорта и анкеты на чистом симуляторе](docs/SMOKE.md)
командой `python3 Scripts/run_ui_smoke.py`. Используется вымышленный PDF.

## Соглашения

- Суммы только через `Money` (Int64 в минимальных единицах), никаких `Double`.
- Расход — отрицательная сумма, доход — положительная.
- Удаление мягкое (`deletedAt`), ключи — UUID: задел под синхронизацию iCloud.
- Типы названы `FinanceTransaction` и `FinanceCategory`, чтобы не конфликтовать с `SwiftUI.Transaction` и `ObjectiveC.Category`.
- Парсер банка пишется только под реальный файл-образец. Образцы обезличиваются и кладутся в
  `Packages/FinanceKit/Tests/BankParsersBYTests/Fixtures/<bank>/` вместе с ожидаемым результатом.
- Строки интерфейса пишутся по-русски и переводятся на английский в `Localizable.xcstrings`.
- Документируйте через `///` публичные контракты и неочевидные ограничения на русском.
  При изменении поведения обновляйте пример или регрессионный тест рядом с кодом.
  Если поменялось решение, добавьте его обоснование в [журнал](docs/DECISIONS.md).
- Перед слиянием каждый PR проверяет отдельный агент со свежим контекстом.
  После исправлений он проверяет обновлённый коммит. В PR фиксируются вывод ревью и результаты CI.

### Проверки CI

[Обычная команда](#сборка-и-тесты) запускает все тесты пакета. В CI замеры аналитики идут
после остальных тестов на той же сборке и не пересекаются с тестами импорта. Обязательны
оба замера — по валютам (`perCurrency()`) и с пересчётом в BYN (`converted()`).
Оба шага можно повторить из корня проекта.

```bash
BENCHMARK_SUITE=AnalyticsBenchmarkTests
swift test --package-path Packages/FinanceKit --force-resolved-versions --skip "$BENCHMARK_SUITE" &&
test_ids=$(swift test --package-path Packages/FinanceKit --force-resolved-versions list --skip-build) &&
grep -Fx "PersistenceTests.$BENCHMARK_SUITE/perCurrency()" <<< "$test_ids" &&
grep -Fx "PersistenceTests.$BENCHMARK_SUITE/converted()" <<< "$test_ids" &&
swift test --package-path Packages/FinanceKit --force-resolved-versions --skip-build --filter "$BENCHMARK_SUITE"
```

Если остался только тест плана запроса, цепочка должна завершиться с кодом 1 до `--filter`.
Для проверки замените строку `test_ids=$(...) &&` на
`test_ids="PersistenceTests.$BENCHMARK_SUITE/usesDateIndex()" &&`. Тот же результат
ожидается, если оставить только `perCurrency()` или только `converted()`.

Для диагностики на готовой сборке можно запустить каждый замер отдельно.

```bash
swift test --package-path Packages/FinanceKit --force-resolved-versions --skip-build --filter 'PersistenceTests\.AnalyticsBenchmarkTests/perCurrency\(\)'
swift test --package-path Packages/FinanceKit --force-resolved-versions --skip-build --filter 'PersistenceTests\.AnalyticsBenchmarkTests/converted\(\)'
```

Оба задания используют Xcode 26.3. При смене GRDB обновляйте обе копии `Package.resolved`
в FinanceKit и в `MoneyTalks.xcodeproj/project.xcworkspace/xcshareddata/swiftpm`.
Команда `python3 Scripts/check_repository.py` сравнивает версии и проверяет индекс Git
на наличие выписок вне каталогов синтетических фикстур.
Имена найденных файлов в логи не попадают.

Проверка скриптов `python3 -B -m unittest discover -s Scripts` читает оба каталога переводов.
После объединения веток проверьте, что в одном объекте JSON каждый ключ записан один раз.
Xcode и Python могут по-разному выбрать значение повторного ключа.

Для проверки локализации соберите схему с `SWIFT_EMIT_LOC_STRINGS=YES` и отдельным чистым
`-derivedDataPath`. Передайте этот путь в `python3 Scripts/check_localization.py ПУТЬ`.
Проверяются ключи таблицы Localizable, которые компилятор извлёк из приложения и пакета FinanceKit.
Текст, составленный динамически, требует отдельной проверки на устройстве.

### Конфиденциальность перед публикацией

[Манифест приложения](MoneyTalks/PrivacyInfo.xcprivacy) указывает причину
[CA92.1](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype) для собственных настроек MoneyTalks в
`UserDefaults` и `@AppStorage`. Сюда входят валюта, внешний вид, блокировка и состояние разбора.

При импорте [StatementInbox](Packages/FinanceKit/Sources/FeatureImport/StatementInbox.swift)
использует `fstat` и `fstatat` для проверки типа и идентичности файла. Основание `C617.1`
охватывает входящие копии в контейнере приложения, `3B52.1` — файлы, доступ к которым
пользователь дал через системный диалог. При изменении способа доступа заново
сверьте [основания для метаданных файлов](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype).

По [правилам Apple](https://developer.apple.com/documentation/bundleresources/privacy-manifest-files)
приложение и его зависимости описывают собственное использование API. CI проверяет файл в корне собранного приложения.

```bash
python3 -B Scripts/check_privacy.py /путь/к/MoneyTalks.xcarchive/Products/Applications/MoneyTalks.app
```

Перед публикацией сравните отчёт о конфиденциальности в Xcode с декларациями в App Store Connect.
Проверка файла не анализирует сетевой трафик. В текущем коде
[запрос курса](Packages/FinanceKit/Sources/ExchangeRates/ExchangeRateProvider.swift)
передаёт в НБРБ код валюты, дату и режим запроса. В него не входят PDF, описания и суммы операций.
Пользователь сам выбирает место экспорта резервной копии со всей историей.
При изменении запросов, зависимостей, общей группы приложений или состава собираемых данных
снова проверьте основания доступа, манифест и ожидаемые декларации в `Scripts/check_privacy.py`.
