import Foundation
import Testing
@testable import PanelLink

@Test("Форматы номеров и правила общей предустановки")
func routingRules() throws {
    let data = Data(#"{"revision":7,"presets":["office"],"rules":[{"match":"category","value":"Landline","action":"reject"},{"match":"number","value":"+7 906 199-39-10","action":"skip"}]}"#.utf8)
    let policy = try JSONDecoder().decode(RoutingPolicy.self, from: data)
    #expect(policy.active(for: "office"))
    #expect(!policy.active(for: "remote"))
    #expect(policy.rules[0].matches("3433568983"))
    #expect(policy.rules[1].matches("89061993910"))
    #expect(policy.rules[1].matches("9061993910"))
    #expect(RoutingRule.category("88001234567") == "tollfree")
    #expect(RoutingRule.category("+49 12345678") == "international")
    #expect(!RoutingRule(match: "prefix", value: "918").matches("anonymous918"))
    var expired = policy.rules[0]
    expired.expiresAt = "2020-01-01T10:00:00.001Z"
    #expect(!expired.matches("3433568983"))
    #expect(policy.filterAction(for: "74991234567", preset: "office") == "reject")
    #expect(policy.filterAction(for: "74991234567", preset: "remote") == nil)
    #expect(policy.filterAction(for: "89061993910", preset: "office") == "skip")
}
