import Observation

/// Доступ вкладок к одной открытой базе. Восстановление исключает новые записи
/// с начала проверки файла. После замены старые формы остаются без права записи.
@MainActor
@Observable
public final class DatabaseSession {
    private enum State { case ready, restoring, replaced }
    private var state = State.ready
    private var writes = 0

    /// Создаётся вместе с репозиториями, в том числе при открытии вне главного потока.
    public nonisolated init() {}

    /// Проверка для кнопок и отложенных команд, включая старое превью после замены.
    package var canWrite: Bool { state == .ready }

    /// Приложение не начинает замену, пока выполняется хотя бы одна запись.
    package var canRestore: Bool { canWrite && writes == 0 }

    /// Удерживаем допуск до завершения всей операции, включая её асинхронные шаги.
    /// Вложенная запись репозитория имеет свой допуск. Обе завершаются через defer.
    package func beginWrite() -> Bool {
        guard canWrite else { return false }
        writes += 1
        return true
    }

    /// Освобождает один успешно полученный допуск независимо от результата.
    package func endWrite() { writes -= 1 }

    /// Вызывается до первого ожидания после подтверждения замены.
    package func beginRestore() -> Bool {
        guard canRestore else { return false }
        state = .restoring
        return true
    }

    /// При отказе или отмене до замены прежние формы снова действительны.
    package func endRestore(replaced: Bool) {
        guard state == .restoring else { return }
        state = replaced ? .replaced : .ready
    }
}
