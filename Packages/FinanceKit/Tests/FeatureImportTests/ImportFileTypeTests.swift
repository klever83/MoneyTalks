@testable import FeatureImport
import StatementImport
import Testing
import UniformTypeIdentifiers

extension ImportModelTests {
    @Test("Выбор файлов учитывает зарегистрированные форматы и доступные способы чтения")
    func allowedFileTypes() {
        func types(_ formats: Set<StatementFormat>) -> [UTType] {
            makeModel(FakeParser(formats: formats, rows: [])).allowedContentTypes
        }
        #expect(types([.pdf]) == [.pdf])
        #expect(types([.csv]) == [.commaSeparatedText, .plainText])
        #expect(types([.pdf, .csv]) == [.pdf, .commaSeparatedText, .plainText])
        #expect(types([.xlsx]).isEmpty)
    }

    @Test("Без CSV-парсера неподходящий файл не запускает выбор банка и не обещает CSV")
    func unsupportedFileWithPDFParsers() async throws {
        let model = makeModel(FakeParser(formats: [.pdf], rows: Self.rows))
        for name in ["table.csv", "table.txt", "table.xlsx"] {
            await model.open(try file(name))
            guard case let .failed(message, warnings) = model.phase else {
                Issue.record("Ожидалась ошибка для \(name)")
                continue
            }
            #expect(warnings.isEmpty)
            #expect(!message.contains("CSV"))
            #expect(model.bankOptions.isEmpty)
            #expect(model.plan == nil)
        }
    }
}
