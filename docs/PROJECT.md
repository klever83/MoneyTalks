# Как продолжить работу над MoneyTalks

**Цель MVP** — загрузить банковскую выписку на iPhone, проверить операции до записи,
исправить категории и получить понятный остаток и разбор расходов. Данные хранятся
локально. Работа над сервером отложена до публикации приложения.

## Начало работы

1. Сверьте `git status -sb`, `git fetch origin` и `git log -5 --first-parent origin/main`.
   Сохраните локальные настройки подписи и незавершённые правки.
2. Посмотрите [доску](https://github.com/users/klever83/projects/1/views/1),
   [открытые PR](https://github.com/klever83/MoneyTalks/pulls) и последние записи
   [журнала](DECISIONS.md). Статус задачи и текущий приоритет ведём на доске.
3. Откройте связанную задачу и её PR. Сверьте последний проверенный SHA с текущим.
   Уточните, что проверено тестом, что подтверждено на устройстве и что ещё под вопросом.
4. Возьмите старшую доступную задачу. Ожидание проверки на iPhone не блокирует независимые задачи.

## Где менять и чем проверять

| Вопрос | Откуда начать | Что проверить |
| --- | --- | --- |
| Все ли строки попали в выписку | [Реестр форматов](../Packages/FinanceKit/Sources/BankParsersBY/BankParsersBY.swift), [разметка PDF](../Packages/FinanceKit/Sources/StatementImport/TextLayout.swift) | [Тесты парсеров](../Packages/FinanceKit/Tests/BankParsersBYTests). Сравните даты, суммы, описания и число строк. Одинаковый оборот не доказывает правильность описаний. |
| Можно ли сохранить превью | [Модель](../Packages/FinanceKit/Sources/FeatureImport/ImportModel.swift), [план](../Packages/FinanceKit/Sources/StatementImport/ImportPlanner.swift), [запись в GRDB](../Packages/FinanceKit/Sources/Persistence/GRDBRepositories.swift) | [Импорт](../Packages/FinanceKit/Tests/FeatureImportTests) и [хранилище](../Packages/FinanceKit/Tests/PersistenceTests). Повторите файл, пересеките периоды в обоих порядках, отмените партию и импортируйте снова. |
| Почему изменился остаток | [Холды](../Packages/FinanceKit/Sources/StatementImport/HoldMatcher.swift), [переводы](../Packages/FinanceKit/Sources/StatementImport/TransferMatcher.swift) | [Планирование](../Packages/FinanceKit/Tests/StatementImportTests). Проверьте сумму в валюте операции, обе стороны перевода и сохранность ручных правок. |
| Почему выбрана категория | [Правила](../Packages/FinanceKit/Sources/Categorization/Categorizer.swift), [разбор](../Packages/FinanceKit/Sources/Categorization/QuickReview.swift) | [Правила](../Packages/FinanceKit/Tests/CategorizationTests/BuiltInRulesCoverageTests.swift), [сценарии импорта](../Packages/FinanceKit/Tests/BankParsersBYTests/CategoryImportTests.swift) и [расчёт метрик](../Packages/FinanceKit/Tests/BankParsersBYTests/CategoryMetrics.swift). Сравните результат с MCC и без него, долю пропусков и ложные назначения отдельно. |
| Можно ли восстановить данные | [Проверка копии](../Packages/FinanceKit/Sources/Persistence/Backup.swift), [аварийный путь](../Packages/FinanceKit/Sources/Persistence/BackupRecovery.swift) | [Обычное восстановление](../Packages/FinanceKit/Tests/PersistenceTests/BackupTests.swift) и [восстановление при запуске](../Packages/FinanceKit/Tests/PersistenceTests/BackupRecoveryTests.swift). Нужен также отказ без потери исходной базы. |

## Передача работы

- Выполните [проверки пакета и приложения](../README.md#сборка-и-тесты). В PR укажите
  воспроизведение, проверенное поведение, границы проверки и оставшийся риск.
  Зафиксируйте отдельное ревью и CI на том же коммите. После правок повторите проверку.
- После изменений импорта или анкеты повторите [путь от PDF до повторного импорта](SMOKE.md) на симуляторе.
- Для ручной проверки оставьте в задаче сценарий, синтетические данные и ожидаемый результат.
  Не приравнивайте успешную сборку или тест модели к проверке экрана на устройстве.
- Если меняются правила работы с данными, архитектура или продуктовые ограничения,
  добавьте запись в [журнал](DECISIONS.md) и обновите `///` в том же PR.
  Если прерываетесь, оставьте в задаче последний проверенный коммит, препятствие и следующий шаг.
- В репозитории и на GitHub допустимы только синтетические или полностью обезличенные
  примеры. Не копируйте реальные выписки, пути к ним, тексты операций, реквизиты или сырые логи.
