import XCTest
@testable import ElinkAIBridge

final class PricingTests: XCTestCase {
    private func temporaryPath(_ name: String = UUID().uuidString) -> String {
        NSTemporaryDirectory() + "elink-pricing-\(name).json"
    }

    /// 官方公布价，改动内置表时这里必须跟着改——这是价格写错时唯一会响的地方
    func testBuiltInRatesMatchPublishedPricing() {
        let table = Pricing.builtIn
        XCTAssertEqual(table["claude-fable-5"],
                       ModelPricing(input: 10, output: 50, cacheRead: 1.0, cacheWrite: 12.5))
        XCTAssertEqual(table["claude-opus-5"],
                       ModelPricing(input: 5, output: 25, cacheRead: 0.5, cacheWrite: 6.25))
        XCTAssertEqual(table["claude-opus-5-5"],
                       ModelPricing(input: 4, output: 20, cacheRead: 0.2, cacheWrite: 5))
        XCTAssertEqual(table["claude-sonnet-5-5"],
                       ModelPricing(input: 2, output: 10, cacheRead: 0.1, cacheWrite: 2.5))
        XCTAssertEqual(table["claude-sonnet-5"],
                       ModelPricing(input: 2, output: 10, cacheRead: 0.2, cacheWrite: 2.5))
        XCTAssertEqual(table["claude-haiku-5-5"],
                       ModelPricing(input: 0.1, output: 0.5, cacheRead: 0.01, cacheWrite: 0.125))
        XCTAssertEqual(table["gpt-6.3-astra"],
                       ModelPricing(input: 8, output: 40, cacheRead: 0.4, cacheWrite: 10))
        XCTAssertEqual(table["gpt-6.2-astra"],
                       ModelPricing(input: 8, output: 40, cacheRead: 0.4, cacheWrite: 10))
        XCTAssertEqual(table["gpt-6.2-sol"],
                       ModelPricing(input: 2, output: 10, cacheRead: 0.1, cacheWrite: 2.5))
        XCTAssertEqual(table["gpt-6-astra"],
                       ModelPricing(input: 10, output: 50, cacheRead: 1.0, cacheWrite: 12.5))
        XCTAssertEqual(table["gpt-6-sol"],
                       ModelPricing(input: 2, output: 10, cacheRead: 0.2, cacheWrite: 2.5))
        XCTAssertEqual(table["gpt-5.6-sol"],
                       ModelPricing(input: 5, output: 30, cacheRead: 0.5, cacheWrite: 6.25))
        XCTAssertEqual(table["gpt-5.6-luna"],
                       ModelPricing(input: 0.2, output: 1.2, cacheRead: 0.02, cacheWrite: 0.25))
        XCTAssertEqual(table["gemini-4-carbon"],
                       ModelPricing(input: 4.0, output: 20.0, cacheRead: 0.20, cacheWrite: 0))
        XCTAssertEqual(table["gemini-4-hydrogen"],
                       ModelPricing(input: 1.5, output: 7.5, cacheRead: 0.075, cacheWrite: 0))
        XCTAssertEqual(table["gemini-helium"],
                       ModelPricing(input: 1.5, output: 7.5, cacheRead: 0.075, cacheWrite: 0))
        XCTAssertEqual(table["claude-fable-5-2"],
                       ModelPricing(input: 8, output: 40, cacheRead: 0.2, cacheWrite: 10))
        XCTAssertEqual(table["claude-opus-5-6"],
                       ModelPricing(input: 4, output: 20, cacheRead: 0.2, cacheWrite: 5))
        XCTAssertEqual(table["claude-sonnet-5-6"],
                       ModelPricing(input: 2, output: 10, cacheRead: 0.1, cacheWrite: 2.5))
        XCTAssertEqual(table["gpt-6.1-sol"],
                       ModelPricing(input: 2, output: 10, cacheRead: 0.1, cacheWrite: 2.5))
        XCTAssertEqual(table["gpt-6-luna"],
                       ModelPricing(input: 0.1, output: 0.5, cacheRead: 0.01, cacheWrite: 0.125))
        XCTAssertEqual(table["gpt-5.6-terra"],
                       ModelPricing(input: 2, output: 12, cacheRead: 0.2, cacheWrite: 2.5))
        XCTAssertEqual(table["gpt-5.5"],
                       ModelPricing(input: 5, output: 30, cacheRead: 0.5, cacheWrite: 5))
        XCTAssertEqual(table["gpt-5.4"],
                       ModelPricing(input: 2.5, output: 15, cacheRead: 0.25, cacheWrite: 2.5))
        XCTAssertEqual(table["codex-auto-review"], table["gpt-5.6-luna"])
    }

    func testCodexAstra63DailyCost() throws {
        let events = StatusService.codexUsageEvents(lines: [
            #"{"type":"turn_context","payload":{"model":"gpt-6.3-astra","effort":"ultra"}}"#,
            #"{"timestamp":"2026-12-12T12:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100000,"cached_input_tokens":60000,"output_tokens":40000,"reasoning_output_tokens":10000,"total_tokens":140000}}}}"#,
        ])
        let days = StatusService.bucketCodexModelCategories(events, dayKey: StatusService.dayKey)
        let result = StatusService.todayCost(try XCTUnwrap(days.values.first), prices: Pricing.builtIn)
        // 40k 非缓存输入 + 60k 缓存读取 + 40k 输出（已含 10k 推理）
        XCTAssertEqual(try XCTUnwrap(result.cost), 1.944, accuracy: 0.000_001)
        XCTAssertTrue(result.unpriced.isEmpty)
    }

    /// 缓存读远比输入便宜，缓存写更贵。分类单价搞混会让总额差一个数量级
    func testCategoryRatesAreDistinct() {
        let opus = Pricing.builtIn["claude-opus-5"]!
        XCTAssertEqual(opus.rate(for: "input"), 5)
        XCTAssertEqual(opus.rate(for: "output"), 25)
        XCTAssertEqual(opus.rate(for: "cache_read"), 0.5)
        XCTAssertEqual(opus.rate(for: "cache_write"), 6.25)
        XCTAssertNil(opus.rate(for: "nonsense"))
    }

    /// Codex 的 reasoning token 按输出价计费，不能漏算成 0
    func testReasoningIsBilledAsOutput() {
        let sol = Pricing.builtIn["gpt-5.6-sol"]!
        XCTAssertEqual(sol.rate(for: "reasoning"), sol.output)

        let cost = Pricing.cost(model: "gpt-5.6-sol",
                                categories: ["reasoning": 1_000_000],
                                table: Pricing.builtIn)
        XCTAssertEqual(cost ?? 0, 30, accuracy: 0.000_001)
    }

    func testCostSumsCategoriesAtTheirOwnRates() {
        // 100 万 input + 100 万 output + 100 万 cache_read = 5 + 25 + 0.5
        let cost = Pricing.cost(model: "claude-opus-5",
                                categories: ["input": 1_000_000,
                                             "output": 1_000_000,
                                             "cache_read": 1_000_000],
                                table: Pricing.builtIn)
        XCTAssertEqual(cost ?? 0, 30.5, accuracy: 0.000_001)
    }

    /// 未知模型返回 nil 而不是 0：算成 0 会让总额看着正常却少一截
    func testUnknownModelHasNoPriceRatherThanZero() {
        XCTAssertNil(Pricing.cost(model: "unlisted-model",
                                  categories: ["input": 1_000_000],
                                  table: Pricing.builtIn))
        XCTAssertNil(Pricing.cost(model: "<synthetic>",
                                  categories: ["input": 1_000_000],
                                  table: Pricing.builtIn))
    }

    /// 没定价的模型必须被点名带回来，否则调用方会把残缺的总额当成全部
    func testTotalReportsUnpricedModelsInsteadOfSwallowingThem() {
        let rows = [
            ModelCategoryUsage(day: "2026-07-31", provider: "claude",
                               model: "claude-opus-5", category: "input", tokens: 1_000_000),
            ModelCategoryUsage(day: "2026-07-31", provider: "codex",
                               model: "unlisted-model", category: "input", tokens: 9_000_000),
        ]
        let result = Pricing.total(rows: rows, table: Pricing.builtIn)
        XCTAssertEqual(result.cost, 5, accuracy: 0.000_001)
        XCTAssertEqual(result.unpriced, ["unlisted-model"])
    }

    func testOverrideFileReplacesBuiltInRate() {
        let path = temporaryPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let json = """
        {"claude-sonnet-5": {"input": 1, "output": 5, "cache_read": 0.1, "cache_write": 1.25}}
        """
        try? json.write(toFile: path, atomically: true, encoding: .utf8)

        let table = Pricing.table(overridePath: path)
        // 覆盖生效
        XCTAssertEqual(table["claude-sonnet-5"],
                       ModelPricing(input: 1, output: 5, cacheRead: 0.1, cacheWrite: 1.25))
        // 未被覆盖的仍是内置价
        XCTAssertEqual(table["claude-opus-5"], Pricing.builtIn["claude-opus-5"])
    }

    /// 覆盖表要能给新模型定价，否则新模型出来就得等发版
    func testOverrideCanPriceAModelTheBuiltInTableDoesNotKnow() {
        let path = temporaryPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        try? #"{"unlisted-model": {"input": 2, "output": 12}}"#
            .write(toFile: path, atomically: true, encoding: .utf8)

        let table = Pricing.table(overridePath: path)
        XCTAssertEqual(table["unlisted-model"]?.output, 12)
        // 缺省的缓存字段按 0 计，而不是让整条记录失效
        XCTAssertEqual(table["unlisted-model"]?.cacheRead, 0)
    }

    /// 覆盖文件坏了要退回内置价，不能让整个用量面板打不开
    func testBrokenOverrideFileFallsBackToBuiltIn() {
        let path = temporaryPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        try? "{ this is not json".write(toFile: path, atomically: true, encoding: .utf8)

        XCTAssertEqual(Pricing.table(overridePath: path)["claude-opus-5"],
                       Pricing.builtIn["claude-opus-5"])
    }

    func testMissingOverrideFileIsNotAnError() {
        XCTAssertTrue(Pricing.loadOverrides(path: temporaryPath("absent")).isEmpty)
        XCTAssertEqual(Pricing.table(overridePath: temporaryPath("absent")).count,
                       Pricing.builtIn.count)
    }

    func testPricingLookupResolvesHistoricalTieredSuffixAndRespectsOverride() {
        XCTAssertEqual(Pricing.pricing(for: "gemini-4-hydrogen-tiered", in: Pricing.builtIn),
                       Pricing.builtIn["gemini-4-hydrogen"])
        XCTAssertEqual(Pricing.pricing(for: "gemini-helium-tiered", in: Pricing.builtIn),
                       Pricing.builtIn["gemini-helium"])
        XCTAssertNil(Pricing.pricing(for: "unlisted-model", in: Pricing.builtIn))
        XCTAssertNil(Pricing.pricing(for: "unlisted-model-tiered", in: Pricing.builtIn))

        let tieredCost = Pricing.cost(
            model: "gemini-4-hydrogen-tiered",
            categories: ["input": 1_000_000, "output": 1_000_000],
            table: Pricing.builtIn
        )
        XCTAssertEqual(tieredCost ?? 0, 9.0, accuracy: 0.000_001)

        let path = temporaryPath("tiered-override")
        defer { try? FileManager.default.removeItem(atPath: path) }
        try? #"{"gemini-4-hydrogen-tiered": {"input": 9, "output": 45, "cache_read": 0.9, "cache_write": 0}}"#
            .write(toFile: path, atomically: true, encoding: .utf8)
        let table = Pricing.table(overridePath: path)
        XCTAssertEqual(Pricing.pricing(for: "gemini-4-hydrogen-tiered", in: table),
                       ModelPricing(input: 9, output: 45, cacheRead: 0.9, cacheWrite: 0))
    }

    func testTieredFallbackAppliesOnlyToGeminiModels() {
        var table = Pricing.builtIn
        table["private-model"] = ModelPricing(input: 1, output: 2, cacheRead: 0.1, cacheWrite: 0.2)

        XCTAssertNil(Pricing.pricing(for: "gpt-6.3-astra-tiered", in: table))
        XCTAssertNil(Pricing.pricing(for: "private-model-tiered", in: table))

        let rows = [
            ModelCategoryUsage(day: "2026-12-22", provider: "codex",
                               model: "gpt-6.3-astra-tiered", category: "input", tokens: 1_000_000),
            ModelCategoryUsage(day: "2026-12-22", provider: "custom",
                               model: "private-model-tiered", category: "input", tokens: 1_000_000),
        ]
        let result = Pricing.total(rows: rows, table: table)
        XCTAssertEqual(result.cost, 0, accuracy: 0.000_001)
        XCTAssertEqual(result.unpriced, ["gpt-6.3-astra-tiered", "private-model-tiered"])
    }
}
