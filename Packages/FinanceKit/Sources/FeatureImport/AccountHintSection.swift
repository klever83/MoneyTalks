import Domain
import StatementImport
import SwiftUI

/// Передаём в переключатель партию и счёт из показанного плана. Согласие относится
/// только к этой партии, маске и формату выписки.
/// Маска из выписки описывает источник. Подписи получателей берём из текущего
/// списка выбора, даже если исходная маска счёта отличается от маски в выписке.
/// Удаление доступно и для точного повтора без новых операций.
struct AccountHintSection: View {
    let model: ImportModel
    let plan: ImportPlan
    let titles: PreviewAccountTitles
    /// Запоминаем партию при открытии диалога. При перерисовке экрана тот же набор
    /// реквизитов может уже относиться к другому файлу.
    @State private var removing: (selection: ImportAccountSelection, batch: UUID)?

    var body: some View {
        Section {
            if let selection = model.accountSelection {
                let key = selection.key
                let mask = "•• \(key.digits) · \(key.currency.code)"
                switch key.source {
                case .card: LabeledContent("Карта в выписке", value: mask)
                case .account: LabeledContent("Договор в выписке", value: mask)
                }
                if let suggested = model.suggestedAccount {
                    Text("Раньше вы выбрали «\(titles[suggested])».")
                    if let previous = model.previousFileAccount, previous.id != suggested.id {
                        Text("Для этого файла сохранён счёт «\(titles[previous])».")
                    } else if model.target != .existing(suggested.id) {
                        Button("Выбрать счёт «\(titles[suggested])»") {
                            Task { await model.setTarget(.existing(suggested.id)) }
                        }
                    }
                    Button("Забыть связь", role: .destructive) { removing = (selection, plan.batchID) }
                }
                if model.canRememberAccount {
                    Toggle(isOn: Binding(
                        get: { model.rememberAccount },
                        set: { model.setRememberAccount($0, for: plan.account.id, batchID: plan.batchID) }
                    )) {
                        if selection.hint == nil {
                            Text("Запомнить счёт «\(titles[plan.account])»")
                        } else {
                            Text("Заменить связь на «\(titles[plan.account])»")
                        }
                    }
                }
            } else {
                Text("Не удалось определить одну маску и валюту. Запоминание недоступно.")
            }
        } header: {
            Text("Подсказка для следующих выписок")
        } footer: {
            if model.canRememberAccount || model.suggestedAccount != nil {
                Text("Запоминаем счёт только с вашего согласия. В превью следующей выписки того же типа можно выбрать другой счёт и заменить связь или забыть её. История не изменится. Повторы проверяйте отдельно.")
            }
        }
        .disabled(model.isPlanning)
        .confirmationDialog("Забыть связь?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { shown in
            Button("Забыть связь", role: .destructive) {
                Task { await model.forgetAccountHint(shown.selection, for: shown.batch) }
            }
            Button("Отмена", role: .cancel) {}
        } message: { _ in
            Text("Удалим подсказку сразу, даже если вы отмените импорт. Операции и выбор для уже загруженных файлов сохранятся.")
        }
    }
}
