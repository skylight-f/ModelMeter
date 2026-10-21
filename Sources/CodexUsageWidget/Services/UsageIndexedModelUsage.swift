import Foundation

// Compact model aggregates for the published archive. No transcripts are reopened.
struct IndexedModelUsageAccumulator {
    var usage: [String: PricedTokenUsage] = [:]
    private var output: [String: Int64] = [:]
    private var duration: [String: Double] = [:]

    mutating func add(_ value: UsageDayContribution) throws {
        let key = modelUsageBucketKey(model: value.model ?? "未知模型", provider: value.modelProvider)
        var total = usage[key] ?? .zero
        total.tokens = try checkedTokenSum(total.tokens, value.tokens)
        total.estimatedCostUSD += value.estimatedCostUSD
        total.usesReferencePricing = total.usesReferencePricing || value.usesReferencePricing
        guard total.estimatedCostUSD.isFinite else { throw UsageIndexError.resourceLimited }
        usage[key] = total
        guard usage.count <= 256 else { throw UsageIndexError.resourceLimited }
        if let tokens = value.throughputOutputTokens, tokens > 0,
           let elapsed = value.throughputDurationMs, elapsed.isFinite, elapsed > 0 {
            let sum = output[key, default: 0].addingReportingOverflow(tokens)
            let time = duration[key, default: 0] + elapsed
            guard !sum.overflow, time.isFinite else { throw UsageIndexError.resourceLimited }
            output[key] = sum.partialValue
            duration[key] = time
        }
    }

    var items: [ModelUsageItem] {
        sortedModelUsageItems(usage, throughput: calculateModelThroughput(output, duration))
    }
}

extension UsageIndexStore {
    /// Daily archives cannot approximate a rolling 24h boundary. Read only token
    /// facts within the published cut, applying the same fork/ownership rules as
    /// day projections; bounded pages never retain raw history in memory.
    func archiveRollingUsage(manifest: UsageArchiveManifest, statistics: StatisticsContext,
                             runtime: String) throws -> (usage: PricedTokenUsage, models: IndexedModelUsageAccumulator) {
        let start = statistics.calendar.date(byAdding: .hour, value: -24, to: statistics.now)!
        let cut = manifest.inputRevision
        let kind = runtime == "codex" ? "token" : "claudeToken"
        let query = """
            WITH effective AS (
              SELECT f.*,p.dependency_revision dependency_cut,json_extract(v.payload,'$.model') fallback_model
              FROM fact f JOIN build_member m ON m.source_id=f.source_id AND m.build_id=?
              JOIN source_projection p ON p.id=m.projection_id AND p.generation=f.generation
              LEFT JOIN source_metadata_version v ON v.source_id=f.source_id AND v.valid_from<=p.input_revision
                AND (v.valid_to IS NULL OR v.valid_to>p.input_revision)
              WHERE f.kind=? AND f.commit_revision<=\(cut) AND f.commit_revision<=p.input_revision AND f.operation='upsert'
              AND NOT EXISTS (SELECT 1 FROM fact n WHERE n.source_id=f.source_id AND n.generation=f.generation
                AND n.kind=f.kind AND n.logical_key=f.logical_key AND n.commit_revision<=\(cut) AND n.commit_revision<=p.input_revision
                AND (n.commit_revision>f.commit_revision OR (n.commit_revision=f.commit_revision AND n.sequence>f.sequence)))),
              ranked AS (SELECT *,row_number() OVER(PARTITION BY source_id ORDER BY logical_key) ordinal FROM effective)
            SELECT source_id,logical_key,payload,fallback_model FROM ranked r
            WHERE occurred_at_ms>=? AND occurred_at_ms<=?
              AND (r.kind<>'token' OR ordinal>coalesce((SELECT token_prefix FROM dependency_version d
                WHERE d.child_source_id=r.source_id AND d.child_generation=r.generation AND d.valid_from=r.dependency_cut),0))
              AND (source_id>? OR (source_id=? AND logical_key>?))
            ORDER BY source_id,logical_key LIMIT 256
            """
        var usage = PricedTokenUsage.zero
        var models = IndexedModelUsageAccumulator()
        var source = "", key = ""
        while true {
            let page = try rows(query, [.text(manifest.buildID), .text(kind),
                .integer(try usageIndexMilliseconds(start)), .integer(try usageIndexMilliseconds(statistics.now)),
                .text(source), .text(source), .text(key)], limit: 256)
            if page.isEmpty { break }
            for row in page {
                guard let id = row[0].text, let logical = row[1].text, let payload = row[2].text else {
                    throw UsageIndexError.cacheInvalid
                }
                source = id; key = logical
                let fact = try JSONDecoder().decode(UsageFactPayload.self, from: Data(payload.utf8))
                var value: UsageDayContribution
                let priced: PricedTokenUsage
                switch fact {
                case .token(let delta):
                    value = UsageDayContribution(model: resolvedModelUsageName(turnContextModel: delta.model, threadModel: row[3].text),
                        serviceTier: delta.serviceTier, tokens: delta.tokens, events: 1)
                    value.modelProvider = delta.modelProvider
                    value.throughputOutputTokens = delta.throughputOutputTokens
                    value.throughputDurationMs = delta.endToEndDurationMs
                    priced = priceArchivedContribution(value)
                case .claudeToken(let delta):
                    if delta.messageId != nil, try !claudeOwnsMessage(source: id, key: logical, revision: cut) { continue }
                    value = UsageDayContribution(model: delta.model, serviceTier: nil, tokens: delta.tokens, events: 1)
                    priced = priceArchivedClaude(tokens: delta.tokens, model: delta.model)
                default: throw UsageIndexError.cacheInvalid
                }
                value.estimatedCostUSD = priced.estimatedCostUSD
                value.usesReferencePricing = priced.usesReferencePricing
                usage.tokens = try checkedTokenSum(usage.tokens, priced.tokens)
                usage.estimatedCostUSD += priced.estimatedCostUSD
                usage.usesReferencePricing = usage.usesReferencePricing || priced.usesReferencePricing
                guard usage.estimatedCostUSD.isFinite else { throw UsageIndexError.resourceLimited }
                try models.add(value)
            }
        }
        return (usage, models)
    }
}
