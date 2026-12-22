import Testing
@testable import SkydriftApp

@Test func gatewayModelSearchMatchesProviderAndModelTerms() {
    #expect(GatewayModelPicker.matching("  ").count == 8)
    #expect(GatewayModelPicker.matching("ZAI flash") == ["zai/glm-5.3-flash"])
    #expect(GatewayModelPicker.matching("deepseek 1214") == ["deepseek/deepseek-v4.1-flash-1214"])
    #expect(GatewayModelPicker.matching("no-such-model").isEmpty)
}
