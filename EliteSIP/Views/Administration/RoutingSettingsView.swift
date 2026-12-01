import PanelLink
import SwiftUI

struct RoutingSettingsView: View {
    @EnvironmentObject private var model: AppModel
    let isTransfer: Bool

    private var policy: Binding<RoutingPolicy> {
        Binding(get: { isTransfer ? model.settings.autoTransfer : model.settings.callFilter }, set: { updated in
            var value = updated
            if isTransfer {
                model.settings.autoTransfer = value
            } else {
                if value.presets != nil {
                    value.enabled = value.active(for: model.settings.panel.presetID)
                    value.presets = nil
                }
                model.settings.callFilter = value
            }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(get: { policy.wrappedValue.active(for: model.settings.panel.presetID) }, set: { enabled in
                var value = policy.wrappedValue
                value.enabled = enabled
                value.presets = nil
                policy.wrappedValue = value
            }).deferred()) { Text(isTransfer ? "Автоперевод" : "Фильтр входящих") }
            ForEach(policy.wrappedValue.rules.indices, id: \.self) { index in
                editor(index)
            }
            HStack {
                Button("Добавить правило") {
                    policy.wrappedValue.rules.append(RoutingRule(action: isTransfer ? nil : "reject"))
                }
                if !isTransfer {
                    Button("Городские — занято") {
                        policy.wrappedValue.rules.append(RoutingRule(match: "category", value: "landline", action: "reject"))
                    }
                }
            }
        }
    }

    private func field(_ index: Int, _ key: WritableKeyPath<RoutingRule, String?>, fallback: String = "") -> Binding<String> {
        Binding(get: {
            let rules = policy.wrappedValue.rules
            return rules.indices.contains(index) ? rules[index][keyPath: key] ?? fallback : fallback
        }, set: { newValue in
            guard policy.wrappedValue.rules.indices.contains(index) else { return }
            policy.wrappedValue.rules[index][keyPath: key] = newValue
        })
    }

    private func required(_ index: Int, _ key: WritableKeyPath<RoutingRule, String>) -> Binding<String> {
        Binding(get: {
            let rules = policy.wrappedValue.rules
            return rules.indices.contains(index) ? rules[index][keyPath: key] : ""
        }, set: { newValue in
            guard policy.wrappedValue.rules.indices.contains(index) else { return }
            var rule = policy.wrappedValue.rules[index]
            rule[keyPath: key] = newValue
            if key == \.match && newValue == "category" { rule.value = "landline" }
            policy.wrappedValue.rules[index] = rule
        })
    }

    private func move(_ index: Int, by offset: Int) {
        let destination = index + offset
        let indices = policy.wrappedValue.rules.indices
        guard indices.contains(index), indices.contains(destination) else { return }
        policy.wrappedValue.rules.swapAt(index, destination)
    }

    private func editor(_ index: Int) -> some View {
        VStack(alignment: .leading) {
            Picker("Условие", selection: required(index, \.match).deferred()) {
                Text("Номер").tag("number")
                Text("Префикс").tag("prefix")
                Text("Категория").tag("category")
            }
            if required(index, \.match).wrappedValue.lowercased() == "category" {
                Picker("Категория", selection: required(index, \.value).deferred()) {
                    Text("Внутренний").tag("internal")
                    Text("Мобильный РФ").tag("mobile")
                    Text("Городской РФ").tag("landline")
                    Text("8-800").tag("tollfree")
                    Text("Международный").tag("international")
                    Text("Скрытый").tag("hidden")
                    Text("Прочее").tag("other")
                }
            } else {
                TextField("Номер или префикс", text: required(index, \.value))
            }
            if isTransfer {
                TextField("Номер перевода", text: field(index, \.target))
            } else {
                Picker("Действие", selection: field(index, \.action, fallback: "reject").deferred()) {
                    Text("Занято").tag("reject")
                    Text("Не показывать").tag("skip")
                    Text("Без звука").tag("silent")
                }
                TextField("Комментарий", text: field(index, \.comment))
                TextField("Срок (ISO 8601)", text: field(index, \.expiresAt))
            }
            HStack {
                Button("Выше") { move(index, by: -1) }.disabled(index == 0)
                Button("Ниже") { move(index, by: 1) }.disabled(index + 1 >= policy.wrappedValue.rules.count)
                Button("Удалить правило") {
                    guard policy.wrappedValue.rules.indices.contains(index) else { return }
                    policy.wrappedValue.rules.remove(at: index)
                }
            }
            Divider()
        }
    }
}
