import Observation
import Testing

/// Все наблюдаемые свойства превью меняются на главном акторе. Подписываемся
/// до приостановки, чтобы не потерять первое обновление из GRDB. Срабатывание
/// приходит перед записью значения. Читаем его заново уже после возврата на актор.
@MainActor
func waitForPreview(
    _ event: String, sourceLocation: SourceLocation = #_sourceLocation, until condition: () -> Bool
) async throws {
    let ready = try await observedCondition(until: condition)
    try #require(ready, "Превью не обновилось. Ожидали \(event)", sourceLocation: sourceLocation)
}

@MainActor
private func observedCondition(timeout: Duration = .seconds(60), until condition: () -> Bool) async throws -> Bool {
    let (changes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    // Таймер ограничивает зависание при ошибке в сценарии. Скорость доставки
    // на загруженном CI не определяет число повторных проверок.
    let deadline = Task {
        try await Task.sleep(for: timeout)
        signal.finish()
    }
    defer {
        deadline.cancel()
        signal.finish()
    }
    var iterator = changes.makeAsyncIterator()
    while true {
        try Task.checkCancellation()
        let ready = withObservationTracking {
            condition()
        } onChange: {
            signal.yield(())
        }
        if ready { return true }
        guard await iterator.next() != nil else {
            try Task.checkCancellation()
            return condition()
        }
    }
}

@MainActor
@Suite("Ожидание обновления превью")
struct ImportObservationTests {
    @Observable
    @MainActor
    fileprivate final class State {
        var count = 0
    }

    @Test("Подписка сохраняется после промежуточного значения и видит уже готовый результат")
    func reobserve() async throws {
        let state = State()
        let (reads, read) = AsyncStream<Int>.makeStream()
        let observer = Task {
            defer { read.finish() }
            try await waitForPreview("две операции") {
                read.yield(state.count)
                return state.count == 2
            }
        }
        defer { observer.cancel() }
        var events = reads.makeAsyncIterator()
        try #require(await events.next() == 0)
        state.count = 1
        try #require(await events.next() == 1)
        state.count = 2
        try await observer.value
        try await waitForPreview("уже загруженные операции") { state.count == 2 }
    }

    @Test("Отмена прерывает ожидание без нового значения, зависшее условие ограничено таймером")
    func stopWaiting() async throws {
        let state = State()
        let (reads, read) = AsyncStream<Void>.makeStream()
        let observer = Task {
            defer { read.finish() }
            return try await observedCondition {
                read.yield(())
                return state.count > 0
            }
        }
        defer { observer.cancel() }
        var events = reads.makeAsyncIterator()
        try #require(await events.next() != nil)
        observer.cancel()
        do {
            _ = try await observer.value
            Issue.record("Ожидание проигнорировало отмену")
        } catch is CancellationError { }
        let ready = try await observedCondition(timeout: .zero) { state.count > 0 }
        #expect(!ready)
    }
}
