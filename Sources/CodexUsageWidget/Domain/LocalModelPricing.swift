import Foundation

enum ModelTokenCurrency: String, Equatable, Codable {
    case usd = "$"
    case cny = "¥"
}

// Fork-only display pricing stays separate from the upstream USD catalog.
// Known catalog models share its rates; local CNY estimates never enter USD totals.
struct ModelUsageTokenPrice {
    let model: String
    let inputPerMillion: Double
    let cachedInputPerMillion: Double
    let cacheWriteInputPerMillion: Double
    let outputPerMillion: Double
    let currency: ModelTokenCurrency
    let usesReferencePricing: Bool
    private let catalogPrice: ModelTokenPrice?

    init(model: String, inputPerMillion: Double, cachedInputPerMillion: Double,
         outputPerMillion: Double, currency: ModelTokenCurrency = .usd,
         usesReferencePricing: Bool = false) {
        self.model = model
        self.inputPerMillion = inputPerMillion
        self.cachedInputPerMillion = cachedInputPerMillion
        self.cacheWriteInputPerMillion = inputPerMillion
        self.outputPerMillion = outputPerMillion
        self.currency = currency
        self.usesReferencePricing = usesReferencePricing
        self.catalogPrice = nil
    }

    init(_ price: ModelTokenPrice) {
        self.model = price.model
        self.inputPerMillion = price.inputPerMillion
        self.cachedInputPerMillion = price.cachedInputPerMillion
        self.cacheWriteInputPerMillion = price.cacheWriteInputPerMillion
        self.outputPerMillion = price.outputPerMillion
        self.currency = .usd
        self.usesReferencePricing = price.usesReferencePricing
        self.catalogPrice = price
    }

    func estimate(tokens: TokenBreakdown) -> Double {
        if let price = catalogPrice {
            return price.estimate(input: tokens.inputTokens, cached: tokens.cachedInputTokens,
                write: tokens.cacheWriteInputTokens, output: tokens.outputTokens, serviceTier: nil)
        }
        return (Double(tokens.ordinaryUncachedInputTokens) * inputPerMillion
            + Double(tokens.billableCachedInputTokens) * cachedInputPerMillion
            + Double(tokens.billableCacheWriteInputTokens) * cacheWriteInputPerMillion
            + Double(max(tokens.outputTokens, 0)) * outputPerMillion) / 1_000_000
    }
}

func modelUsageUsesReferencePricing(_ model: String?) -> Bool {
    modelUsageTokenPrice(for: model).usesReferencePricing
}

func modelUsageTokenPrice(for model: String?) -> ModelUsageTokenPrice {
    let normalized = (model ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if let shared = ModelPricingCatalog.shared.models.first(where: { $0.matches(normalized) }) {
        return ModelUsageTokenPrice(shared)
    }

    if normalized.contains("mimo-auto") || normalized.contains("mimo-v2.5") || normalized.contains("mimo") {
        return ModelUsageTokenPrice(model: "mimo", inputPerMillion: 2, cachedInputPerMillion: 0.5, outputPerMillion: 8, currency: .cny)
    }
    if normalized.contains("deepseek-v4-pro") || normalized.contains("deepseek-v4") || normalized.contains("ds-v4") {
        return ModelUsageTokenPrice(model: "deepseek-v4-pro", inputPerMillion: 4, cachedInputPerMillion: 1, outputPerMillion: 16, currency: .cny)
    }
    if normalized.contains("deepseek") || normalized.contains("ds-") {
        return ModelUsageTokenPrice(model: "deepseek", inputPerMillion: 1, cachedInputPerMillion: 0.2, outputPerMillion: 4, currency: .cny)
    }
    if normalized.contains("qwen3.7-max") || normalized.contains("qwen-max") {
        return ModelUsageTokenPrice(model: "qwen-max", inputPerMillion: 4, cachedInputPerMillion: 1, outputPerMillion: 16, currency: .cny)
    }
    if normalized.contains("qwen3.7-plus") || normalized.contains("qwen-plus") || normalized.contains("qwen") {
        return ModelUsageTokenPrice(model: "qwen", inputPerMillion: 0.8, cachedInputPerMillion: 0.2, outputPerMillion: 4, currency: .cny)
    }
    if normalized.contains("glm-5.2") || normalized.contains("glm-5.1") || normalized.contains("glm-5") {
        return ModelUsageTokenPrice(model: "glm-5", inputPerMillion: 2, cachedInputPerMillion: 0.5, outputPerMillion: 8, currency: .cny)
    }
    if normalized.contains("glm") {
        return ModelUsageTokenPrice(model: "glm", inputPerMillion: 0.5, cachedInputPerMillion: 0.15, outputPerMillion: 2, currency: .cny)
    }
    if normalized.contains("kimi") || normalized.contains("moonshot") {
        return ModelUsageTokenPrice(model: "kimi", inputPerMillion: 2, cachedInputPerMillion: 0.5, outputPerMillion: 8, currency: .cny)
    }
    if normalized.contains("minimax") {
        return ModelUsageTokenPrice(model: "minimax", inputPerMillion: 1, cachedInputPerMillion: 0.2, outputPerMillion: 4, currency: .cny)
    }
    if normalized.contains("opus") {
        return ModelUsageTokenPrice(model: "claude-opus", inputPerMillion: 15, cachedInputPerMillion: 1.5, outputPerMillion: 75)
    }
    if normalized.contains("sonnet") {
        return ModelUsageTokenPrice(model: "claude-sonnet", inputPerMillion: 3, cachedInputPerMillion: 0.3, outputPerMillion: 15)
    }
    if normalized.contains("haiku") {
        return ModelUsageTokenPrice(model: "claude-haiku", inputPerMillion: 0.8, cachedInputPerMillion: 0.08, outputPerMillion: 4)
    }
    if normalized.contains("github-copilot") || normalized.contains("copilot") {
        return ModelUsageTokenPrice(model: "copilot", inputPerMillion: 2.5, cachedInputPerMillion: 0.25, outputPerMillion: 15)
    }
    return ModelUsageTokenPrice(
        model: "unknown",
        inputPerMillion: 0,
        cachedInputPerMillion: 0,
        outputPerMillion: 0,
        usesReferencePricing: true
    )
}

func estimatedModelUsageCost(tokens: TokenBreakdown, price: ModelUsageTokenPrice) -> Double {
    price.estimate(tokens: tokens)
}
