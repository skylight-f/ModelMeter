import Foundation

struct MimoCodeRuntimeProvider: RuntimeUsageProvider {
    let scope: RuntimeScope = .mimoCode

    func loadQuotaSnapshot(context: RuntimeLoadContext) -> RuntimeUsageSnapshot {
        // MimoCode has no official quota source. Keep this fast slice separate
        // from token history and tasks, rather than falling back to loadSnapshot.
        runtimeSnapshot(context: context, account: MimoCodeLocalReader().loadAccount(context: context),
                        local: nil, messages: [])
    }

    func loadLocalSnapshot(context: RuntimeLoadContext) -> RuntimeUsageSnapshot {
        var messages: [String] = []
        let reader = MimoCodeLocalReader()
        let local = reader.loadLocalUsage(context: context, messages: &messages)
        reader.appendDiagnostics(to: &messages)
        return runtimeSnapshot(context: context, account: nil, local: local, messages: messages)
    }

    private func runtimeSnapshot(context: RuntimeLoadContext, account: AccountInfo?,
                                 local: LocalUsage?, messages: [String]) -> RuntimeUsageSnapshot {
        RuntimeUsageSnapshot(scope: scope, snapshot: UsageSnapshot(
            refreshedAt: context.now, account: account, limitId: scope.runtimeId, limitName: "MimoCode local",
            quotaReadSucceeded: false, fiveHourQuota: nil, sevenDayQuota: nil, monthlyQuota: nil,
            credits: nil, cloudLifetimeTokens: nil, local: local, taskBoard: nil, messages: messages),
            status: local == nil ? .unavailable : .localOnly,
            quotaSourceLabel: "MimoCode local records; quota unavailable",
            usageSourceLabel: "MimoCode local database")
    }

    func loadSnapshot(context: RuntimeLoadContext) -> RuntimeUsageSnapshot {
        var messages: [String] = []
        let reader = MimoCodeLocalReader()
        let account = reader.loadAccount(context: context)
        let local = reader.loadLocalUsage(context: context, messages: &messages)
        let taskBoard = reader.loadTaskBoard(context: context, messages: &messages)
        reader.appendDiagnostics(to: &messages)

        if local == nil {
            messages.append("暂无 MimoCode 本机用量记录")
        }

        let snapshot = UsageSnapshot(
            refreshedAt: context.now,
            account: account,
            limitId: scope.runtimeId,
            limitName: "MimoCode local",
            quotaReadSucceeded: false,
            fiveHourQuota: nil,
            sevenDayQuota: nil,
            monthlyQuota: nil,
            credits: nil,
            cloudLifetimeTokens: nil,
            local: local,
            taskBoard: taskBoard,
            messages: messages
        )

        return RuntimeUsageSnapshot(
            scope: scope,
            snapshot: snapshot,
            status: local == nil ? .unavailable : .localOnly,
            quotaSourceLabel: "MimoCode local records; quota unavailable",
            usageSourceLabel: "MimoCode local database"
        )
    }

    func loadTaskBoard(context: RuntimeLoadContext) -> TaskBoard? {
        var messages: [String] = []
        let reader = MimoCodeLocalReader()
        let board = reader.loadTaskBoard(context: context, messages: &messages)
        reader.appendDiagnostics(to: &messages)
        return board
    }
}

private struct MimoDatabaseFingerprint: Equatable {
    let databaseSize: Int64
    let databaseModifiedNanoseconds: Int64
    let walSize: Int64
    let walModifiedNanoseconds: Int64
}

private final class MimoUsageSnapshotCache: @unchecked Sendable {
    static let shared = MimoUsageSnapshotCache()

    private struct Entry {
        let fingerprint: MimoDatabaseFingerprint
        let timeBucket: Int64
        let timeZoneIdentifier: String
        let usage: LocalUsage
        let storedAt: Date
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private let maximumEntries = 8

    func value(
        database: URL,
        fingerprint: MimoDatabaseFingerprint,
        context: RuntimeLoadContext
    ) -> LocalUsage? {
        lock.lock()
        defer { lock.unlock() }
        let entry = entries[database.path]
        guard entry?.fingerprint == fingerprint,
              entry?.timeBucket == Self.timeBucket(context.now),
              entry?.timeZoneIdentifier == context.statistics.resolvedIdentifier
        else { return nil }
        return entry?.usage
    }

    func lastKnown(database: URL) -> LocalUsage? {
        lock.lock()
        defer { lock.unlock() }
        return entries[database.path]?.usage
    }

    func store(
        _ usage: LocalUsage,
        database: URL,
        fingerprint: MimoDatabaseFingerprint?,
        context: RuntimeLoadContext
    ) {
        guard let fingerprint else { return }
        lock.lock()
        defer { lock.unlock() }
        entries[database.path] = Entry(
            fingerprint: fingerprint,
            timeBucket: Self.timeBucket(context.now),
            timeZoneIdentifier: context.statistics.resolvedIdentifier,
            usage: usage,
            storedAt: context.now
        )
        if entries.count > maximumEntries,
           let oldest = entries.min(by: { $0.value.storedAt < $1.value.storedAt })?.key {
            entries.removeValue(forKey: oldest)
        }
    }

    private static func timeBucket(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970 / (5 * 60))
    }
}

private func mimoDatabaseFingerprint(_ database: URL) -> MimoDatabaseFingerprint? {
    guard let databaseValues = fileFingerprintValues(database) else { return nil }
    let walValues = fileFingerprintValues(URL(fileURLWithPath: database.path + "-wal")) ?? (0, 0)
    return MimoDatabaseFingerprint(
        databaseSize: databaseValues.size,
        databaseModifiedNanoseconds: databaseValues.modifiedNanoseconds,
        walSize: walValues.size,
        walModifiedNanoseconds: walValues.modifiedNanoseconds
    )
}

private func fileFingerprintValues(_ url: URL) -> (size: Int64, modifiedNanoseconds: Int64)? {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
          let size = (attributes[.size] as? NSNumber)?.int64Value,
          let modified = attributes[.modificationDate] as? Date
    else { return nil }
    return (size, Int64((modified.timeIntervalSince1970 * 1_000_000_000).rounded()))
}

private func isRegularFile(_ url: URL) -> Bool {
    let resolved = url.resolvingSymlinksInPath()
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: resolved.path),
          let type = attributes[.type] as? FileAttributeType
    else { return false }
    return type == .typeRegular
}

private func readBoundedRegularFile(_ url: URL, maximumBytes: Int) -> Data? {
    let resolved = url.resolvingSymlinksInPath()
    guard isRegularFile(resolved),
          let attributes = try? FileManager.default.attributesOfItem(atPath: resolved.path),
          let size = (attributes[.size] as? NSNumber)?.int64Value,
          size >= 0,
          size <= Int64(maximumBytes),
          let handle = try? FileHandle(forReadingFrom: resolved)
    else { return nil }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: maximumBytes + 1),
          data.count <= maximumBytes
    else { return nil }
    return data
}

private struct MimoCronSchedule {
    let expression: String
    private let minute: MimoCronField
    private let hour: MimoCronField
    private let dayOfMonth: MimoCronField
    private let month: MimoCronField
    private let dayOfWeek: MimoCronField

    init?(expression: String) {
        let fields = expression.split(whereSeparator: \.isWhitespace).map(String.init)
        guard fields.count == 5,
              let minute = MimoCronField(fields[0], range: 0...59),
              let hour = MimoCronField(fields[1], range: 0...23),
              let dayOfMonth = MimoCronField(fields[2], range: 1...31),
              let month = MimoCronField(fields[3], range: 1...12),
              let dayOfWeek = MimoCronField(fields[4], range: 0...6)
        else { return nil }
        self.expression = expression
        self.minute = minute
        self.hour = hour
        self.dayOfMonth = dayOfMonth
        self.month = month
        self.dayOfWeek = dayOfWeek
    }

    var summary: String {
        if hour.isWildcard, dayOfMonth.isWildcard, month.isWildcard, dayOfWeek.isWildcard {
            if minute.isWildcard { return "每分钟" }
            if let step = minute.wildcardStep { return "每 \(step) 分钟" }
        }
        if minute.values.count == 1,
           hour.values.count == 1,
           dayOfMonth.isWildcard,
           month.isWildcard,
           dayOfWeek.isWildcard,
           let hour = hour.values.first,
           let minute = minute.values.first {
            return String(format: "每天 %02d:%02d UTC", hour, minute)
        }
        return "Cron \(expression) · UTC"
    }

    func nextRun(anchor: Date, taskID: String, recurring: Bool) -> Date? {
        guard let first = baseNextRun(after: anchor) else { return nil }
        let unit = Self.hashUnit(taskID)

        if recurring {
            let everyNMinutes = expression.range(
                of: #"^\*/\d+ \* \* \* \*$"#,
                options: .regularExpression
            ) != nil
            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = TimeZone(secondsFromGMT: 0)!
            if everyNMinutes, utc.component(.minute, from: first).isMultiple(of: 5) {
                let target: Date
                if first.addingTimeInterval(-15) >= anchor {
                    target = first
                } else {
                    target = baseNextRun(after: first) ?? first
                }
                return target.addingTimeInterval(-unit * 15)
            }
            guard let following = baseNextRun(after: first) else { return first }
            let jitter = min(unit * 0.5 * following.timeIntervalSince(first), 30 * 60)
            return first.addingTimeInterval(jitter)
        }

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        guard utc.component(.minute, from: first).isMultiple(of: 30) else { return first }
        return max(first.addingTimeInterval(-unit * 90), anchor)
    }

    private func baseNextRun(after anchor: Date) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let startDay = calendar.startOfDay(for: anchor)
        let limit = anchor.addingTimeInterval(365 * 24 * 60 * 60)
        let hours = hour.values.sorted()
        let minutes = minute.values.sorted()

        for dayOffset in 0...365 {
            guard let day = calendar.date(byAdding: .day, value: dayOffset, to: startDay) else { continue }
            let components = calendar.dateComponents([.month, .day, .weekday], from: day)
            guard let monthValue = components.month,
                  let dayValue = components.day,
                  let calendarWeekday = components.weekday,
                  month.values.contains(monthValue)
            else { continue }

            let cronWeekday = calendarWeekday - 1
            let matchesDayOfMonth = dayOfMonth.values.contains(dayValue)
            let matchesDayOfWeek = dayOfWeek.values.contains(cronWeekday)
            let matchesDay: Bool
            if dayOfMonth.isWildcard {
                matchesDay = dayOfWeek.isWildcard || matchesDayOfWeek
            } else if dayOfWeek.isWildcard {
                matchesDay = matchesDayOfMonth
            } else {
                matchesDay = matchesDayOfMonth || matchesDayOfWeek
            }
            guard matchesDay else { continue }

            for hourValue in hours {
                for minuteValue in minutes {
                    guard let candidate = calendar.date(
                        bySettingHour: hourValue,
                        minute: minuteValue,
                        second: 0,
                        of: day
                    ), candidate > anchor, candidate <= limit else { continue }
                    return candidate
                }
            }
        }
        return nil
    }

    private static func hashUnit(_ value: String) -> TimeInterval {
        var hash: UInt32 = 0
        for codeUnit in value.utf16 {
            hash = hash &* 31 &+ UInt32(codeUnit)
        }
        return Double(hash % 1_000_000) / 1_000_000
    }
}

private struct MimoCronField {
    let values: Set<Int>
    let isWildcard: Bool
    let wildcardStep: Int?

    init?(_ raw: String, range: ClosedRange<Int>) {
        var parsed = Set<Int>()
        var detectedWildcardStep: Int?

        for component in raw.split(separator: ",").map(String.init) {
            let stepParts = component.split(separator: "/", maxSplits: 1).map(String.init)
            guard stepParts.count <= 2 else { return nil }
            let base = stepParts[0]
            let step = stepParts.count == 2 ? Int(stepParts[1]) : 1
            guard let step, step > 0 else { return nil }

            let lower: Int
            let upper: Int
            if base == "*" {
                lower = range.lowerBound
                upper = range.upperBound
                if step > 1 { detectedWildcardStep = step }
            } else if base.contains("-") {
                let bounds = base.split(separator: "-", maxSplits: 1).compactMap { Int($0) }
                guard bounds.count == 2 else { return nil }
                lower = bounds[0]
                upper = bounds[1]
            } else if let value = Int(base) {
                lower = value
                upper = stepParts.count == 2 ? range.upperBound : value
            } else {
                return nil
            }

            guard range.contains(lower), range.contains(upper), lower <= upper else { return nil }
            for value in stride(from: lower, through: upper, by: step) {
                parsed.insert(value)
            }
        }

        guard !parsed.isEmpty else { return nil }
        values = parsed
        isWildcard = raw == "*" || raw == "*/1"
        wildcardStep = detectedWildcardStep
    }
}

private final class MimoCodeLocalReader {
    private var didResolveDatabase = false
    private var resolvedDatabase: URL?
    private var didResolveSQLite = false
    private var resolvedSQLite: URL?
    private var cachedSessions: [MimoSession]?
    private var cachedSessionTokenTotals: [String: Int64]?
    private var cachedTableColumns: [String: Set<String>] = [:]
    private var sqliteDiagnostics: [String] = []
    private var queryFailureCount = 0

    func appendDiagnostics(to messages: inout [String]) {
        for diagnostic in sqliteDiagnostics where !messages.contains(diagnostic) {
            messages.append(diagnostic)
        }
    }

    func loadAccount(context: RuntimeLoadContext) -> AccountInfo? {
        guard let database = databaseURL(context: context), let sqlite = sqliteURL() else { return nil }
        let accountColumns = tableColumns("account", sqlite: sqlite, database: database)
        guard accountColumns.contains("email") else { return nil }
        let stateColumns = tableColumns("account_state", sqlite: sqlite, database: database)
        let hasActiveAccount = accountColumns.contains("id")
            && stateColumns.contains("active_account_id")
        let stateJoin = hasActiveAccount
            ? "LEFT JOIN account_state s ON s.active_account_id = a.id"
            : ""
        let activeOrder = hasActiveAccount ? "s.active_account_id IS NULL ASC," : ""
        let updatedOrder = accountColumns.contains("time_updated") ? "a.time_updated DESC" : "a.rowid DESC"
        let query = """
        SELECT a.email AS email
        FROM account a
        \(stateJoin)
        ORDER BY \(activeOrder) \(updatedOrder)
        LIMIT 1;
        """
        let email = runSQLite(sqlite: sqlite, database: database, query: query).first?["email"] as? String
        return AccountInfo(
            type: "local",
            planType: "MimoCode",
            emailPresent: !(email?.isEmpty ?? true)
        )
    }

    func loadLocalUsage(context: RuntimeLoadContext, messages: inout [String]) -> LocalUsage? {
        guard let database = databaseURL(context: context) else {
            messages.append("未找到 MimoCode mimocode.db")
            return nil
        }
        guard let sqlite = sqliteURL() else {
            messages.append("未找到 sqlite3")
            return nil
        }
        if let fingerprint = mimoDatabaseFingerprint(database),
           let cached = MimoUsageSnapshotCache.shared.value(
               database: database,
               fingerprint: fingerprint,
               context: context
           ) {
            return cached
        }

        let importedMessagePredicate = importedMessageExclusionPredicate(
            messageIDExpression: "m.id",
            sessionExpression: "m.session_id",
            sqlite: sqlite,
            database: database
        )
        let query = """
        SELECT
          m.id AS messageId,
          m.session_id AS sessionId,
          m.time_created AS timeCreated,
          json_extract(m.data, '$.tokens.total') AS totalTokens,
          json_extract(m.data, '$.tokens.input') AS inputTokens,
          json_extract(m.data, '$.tokens.output') AS outputTokens,
          json_extract(m.data, '$.tokens.reasoning') AS reasoningTokens,
          json_extract(m.data, '$.tokens.cache.read') AS cachedInputTokens,
          json_extract(m.data, '$.tokens.cache.write') AS cacheWriteTokens,
          json_extract(m.data, '$.modelID') AS model,
          json_extract(m.data, '$.providerID') AS provider,
          json_extract(m.data, '$.variant') AS inferenceEffort,
          json_extract(m.data, '$.cost') AS recordedCostUSD,
          json_extract(m.data, '$.time.completed') AS timeCompleted
        FROM message m
        WHERE json_valid(m.data)
          AND json_extract(m.data, '$.role') = 'assistant'
          AND (
            json_extract(m.data, '$.tokens.total') IS NOT NULL
            OR json_extract(m.data, '$.tokens.input') IS NOT NULL
            OR json_extract(m.data, '$.tokens.output') IS NOT NULL
            OR json_extract(m.data, '$.tokens.reasoning') IS NOT NULL
            OR json_extract(m.data, '$.tokens.cache.read') IS NOT NULL
            OR json_extract(m.data, '$.tokens.cache.write') IS NOT NULL
          )
          \(importedMessagePredicate)
        ORDER BY m.session_id ASC, m.time_created ASC, m.id ASC;
        """
        let failuresBeforeUsageQuery = queryFailureCount
        let events = runSQLite(sqlite: sqlite, database: database, query: query)
        guard !events.isEmpty else {
            if queryFailureCount > failuresBeforeUsageQuery,
               let cached = MimoUsageSnapshotCache.shared.lastKnown(database: database) {
                messages.append("MimoCode 数据暂时读取失败，显示上次成功结果")
                return cached
            }
            messages.append("未找到 MimoCode token 事件")
            return nil
        }

        let calendar = context.statistics.calendar
        let dayStart = calendar.startOfDay(for: context.now)
        let twentyFourHourStart = calendar.date(byAdding: .hour, value: -24, to: context.now) ?? dayStart
        let sevenDayStart = calendar.date(byAdding: .day, value: -6, to: dayStart) ?? dayStart
        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: context.now)) ?? dayStart
        let thirtyDayStart = calendar.date(byAdding: .day, value: -29, to: dayStart) ?? dayStart
        let trendStart = calendar.date(byAdding: .day, value: -190, to: dayStart) ?? sevenDayStart
        let sessions = loadSessions(sqlite: sqlite, database: database)
        let rootSessionIDs = makeRootSessionIDs(sessions: sessions)
        let rootSessions = sessions.filter { rootSessionIDs[$0.id] == $0.id }
        var sessionTokens: [String: Int64] = [:]
        var sessionRecordedCostUSD: [String: Double] = [:]
        var sessionTokenEventCounts: [String: Int64] = [:]
        var sessionCostEventCounts: [String: Int64] = [:]
        var sessionLastTokenAt: [String: Date] = [:]
        var recentSessionTokens: [String: Int64] = [:]
        var recentSessionRecordedCostUSD: [String: Double] = [:]
        var recentSessionTokenEventCounts: [String: Int64] = [:]
        var recentSessionCostEventCounts: [String: Int64] = [:]
        var recentSessionLastTokenAt: [String: Date] = [:]
        var dailyTokens: [String: Int64] = [:]
        var trendDailyUsage: [String: PricedTokenUsage] = [:]
        var trendDailyUsageByModel: [String: [String: PricedTokenUsage]] = [:]
        var trendDailyCostCoverage: [String: MimoCostCoverage] = [:]
        var trendDailyCostCoverageByModel: [String: [String: MimoCostCoverage]] = [:]
        var trendModelNamesByID: [String: String] = [:]
        var todayModels: [String: MimoModelAccumulator] = [:]
        var twentyFourHourModels: [String: MimoModelAccumulator] = [:]
        var sevenDayModels: [String: MimoModelAccumulator] = [:]
        var monthModels: [String: MimoModelAccumulator] = [:]
        var thirtyDayModels: [String: MimoModelAccumulator] = [:]
        var lifetimeModels: [String: MimoModelAccumulator] = [:]
        var sevenDayTrendModels: [String: (date: Date, models: [String: MimoModelAccumulator])] = [:]
        var todayDetailed = PricedTokenUsage.zero
        var twentyFourHourDetailed = PricedTokenUsage.zero
        var sevenDayDetailed = PricedTokenUsage.zero
        var monthDetailed = PricedTokenUsage.zero
        var thirtyDayDetailed = PricedTokenUsage.zero
        var lifetimeDetailed = PricedTokenUsage.zero
        var todayCostCoverage = MimoCostCoverage()
        var twentyFourHourCostCoverage = MimoCostCoverage()
        var sevenDayCostCoverage = MimoCostCoverage()
        var monthCostCoverage = MimoCostCoverage()
        var thirtyDayCostCoverage = MimoCostCoverage()
        var lifetimeCostCoverage = MimoCostCoverage()
        var inferenceSamples: [ModelInferenceSample] = []
        var tokenEventCount = 0
        var lifetimeTokens: Int64 = 0
        var todayTokens: Int64 = 0
        var sevenDayTokens: Int64 = 0
        var lastUpdatedAt: Date?

        for event in events {
            guard let sessionId = mimoString(event["sessionId"]),
                  let date = mimoDate(event["timeCreated"])
            else { continue }

            let cached = mimoNonnegativeSum(
                mimoTokenCount(event["cachedInputTokens"]),
                mimoTokenCount(event["cacheWriteTokens"])
            )
            let input = mimoNonnegativeSum(mimoTokenCount(event["inputTokens"]), cached)
            let reasoning = mimoTokenCount(event["reasoningTokens"])
            let output = mimoNonnegativeSum(mimoTokenCount(event["outputTokens"]), reasoning)
            let componentTotal = mimoNonnegativeSum(input, output)
            let storedTotal = mimoInt64(event["totalTokens"]).map { min(max($0, 0), 1_000_000_000_000) }
            let current = TokenBreakdown(
                inputTokens: input,
                cachedInputTokens: cached,
                outputTokens: output,
                reasoningOutputTokens: reasoning,
                totalTokens: storedTotal ?? componentTotal
            )
            guard !current.isZero else { continue }

            let model = mimoModelName(mimoString(event["model"]))
            let provider = mimoProviderName(mimoString(event["provider"]), model: model)
            let key = "\(provider)|\(model)"
            let price = modelUsageTokenPrice(for: model)
            // MiMoCode also writes zero when a provider has no pricing metadata,
            // so a zero value cannot prove that a non-empty message was free.
            let recordedCostUSD = mimoDouble(event["recordedCostUSD"]).flatMap { $0 > 0 ? $0 : nil }
            let referenceCost = estimatedMimoReferenceCost(tokens: current, price: price)
            let cost: MimoCostObservation?
            if let recordedCostUSD {
                cost = MimoCostObservation(amount: recordedCostUSD, currency: .usd, source: .recorded)
            } else if let referenceCost {
                cost = MimoCostObservation(amount: referenceCost, currency: price.currency, source: .reference)
            } else {
                cost = nil
            }
            let completedAt = mimoDate(event["timeCompleted"])
            let duration = completedAt.map { max(0, $0.timeIntervalSince(date)) }
            if let completedAt,
               let duration,
               duration >= modelInferenceMinimumCallDurationSeconds,
               current.outputTokens > 0 {
                let effort = normalizedMimoInferenceEffort(mimoString(event["inferenceEffort"]))
                    ?? modelInferenceUnspecifiedEffort
                let tokenSample = CodexTokenCounterSample(
                    inputTokens: current.inputTokens,
                    cachedInputTokens: current.cachedInputTokens,
                    cacheWriteInputTokens: current.cacheWriteInputTokens,
                    outputTokens: current.outputTokens,
                    reasoningOutputTokens: current.reasoningOutputTokens,
                    totalTokens: current.totalTokens
                )
                inferenceSamples.append(
                    ModelInferenceSample(
                        completedAt: completedAt,
                        durationSeconds: duration,
                        outputTokens: current.outputTokens,
                        reasoningOutputTokens: min(current.reasoningOutputTokens, current.outputTokens),
                        model: model,
                        effort: effort,
                        eventIdentity: CodexTokenEventIdentity(cumulative: nil, lastUsage: tokenSample)
                    )
                )
            }
            let visibleTokens = current.visibleTotalTokens
            tokenEventCount += 1
            lifetimeCostCoverage.record(hasRecordedCost: recordedCostUSD != nil)
            lifetimeTokens += visibleTokens
            sessionTokens[sessionId, default: 0] += visibleTokens
            sessionTokenEventCounts[sessionId, default: 0] += 1
            if let recordedCostUSD {
                sessionRecordedCostUSD[sessionId, default: 0] += recordedCostUSD
                sessionCostEventCounts[sessionId, default: 0] += 1
            }
            sessionLastTokenAt[sessionId] = maxDate(sessionLastTokenAt[sessionId], date)
            lifetimeDetailed.add(tokens: current, costUSD: recordedCostUSD ?? 0)
            add(tokens: current, cost: cost, model: model, provider: provider, duration: duration, key: key, to: &lifetimeModels)
            if date >= trendStart {
                let dayKey = context.statistics.dayKey(for: date)
                var dayUsage = trendDailyUsage[dayKey] ?? .zero
                // MiMoCode records message cost in USD. Reference estimates stay on the
                // per-model surface so CNY and USD are never mixed in aggregate trends.
                dayUsage.add(tokens: current, costUSD: recordedCostUSD ?? 0)
                trendDailyUsage[dayKey] = dayUsage

                var modelUsage = trendDailyUsageByModel[key] ?? [:]
                var modelDayUsage = modelUsage[dayKey] ?? .zero
                modelDayUsage.add(tokens: current, costUSD: recordedCostUSD ?? 0)
                modelUsage[dayKey] = modelDayUsage
                trendDailyUsageByModel[key] = modelUsage
                var dayCoverage = trendDailyCostCoverage[dayKey] ?? MimoCostCoverage()
                dayCoverage.record(hasRecordedCost: recordedCostUSD != nil)
                trendDailyCostCoverage[dayKey] = dayCoverage
                var modelCoverage = trendDailyCostCoverageByModel[key] ?? [:]
                var modelDayCoverage = modelCoverage[dayKey] ?? MimoCostCoverage()
                modelDayCoverage.record(hasRecordedCost: recordedCostUSD != nil)
                modelCoverage[dayKey] = modelDayCoverage
                trendDailyCostCoverageByModel[key] = modelCoverage
                trendModelNamesByID[key] = model
            }
            if date >= sevenDayStart {
                sevenDayCostCoverage.record(hasRecordedCost: recordedCostUSD != nil)
                sevenDayTokens += visibleTokens
                recentSessionTokens[sessionId, default: 0] += visibleTokens
                recentSessionTokenEventCounts[sessionId, default: 0] += 1
                if let recordedCostUSD {
                    recentSessionRecordedCostUSD[sessionId, default: 0] += recordedCostUSD
                    recentSessionCostEventCounts[sessionId, default: 0] += 1
                }
                recentSessionLastTokenAt[sessionId] = maxDate(recentSessionLastTokenAt[sessionId], date)
                dailyTokens[context.statistics.dayKey(for: date), default: 0] += visibleTokens
                sevenDayDetailed.add(tokens: current, costUSD: recordedCostUSD ?? 0)
                add(tokens: current, cost: cost, model: model, provider: provider, duration: duration, key: key, to: &sevenDayModels)
                let dayKey = context.statistics.dayKey(for: date)
                var trendDay = sevenDayTrendModels[dayKey] ?? (calendar.startOfDay(for: date), [:])
                add(tokens: current, cost: cost, model: model, provider: provider, duration: duration, key: key, to: &trendDay.models)
                sevenDayTrendModels[dayKey] = trendDay
            }
            if date >= monthStart {
                monthCostCoverage.record(hasRecordedCost: recordedCostUSD != nil)
                monthDetailed.add(tokens: current, costUSD: recordedCostUSD ?? 0)
                add(tokens: current, cost: cost, model: model, provider: provider, duration: duration, key: key, to: &monthModels)
            }
            if date >= thirtyDayStart {
                thirtyDayCostCoverage.record(hasRecordedCost: recordedCostUSD != nil)
                thirtyDayDetailed.add(tokens: current, costUSD: recordedCostUSD ?? 0)
                add(tokens: current, cost: cost, model: model, provider: provider, duration: duration, key: key, to: &thirtyDayModels)
            }
            if date >= twentyFourHourStart {
                twentyFourHourCostCoverage.record(hasRecordedCost: recordedCostUSD != nil)
                twentyFourHourDetailed.add(tokens: current, costUSD: recordedCostUSD ?? 0)
                add(tokens: current, cost: cost, model: model, provider: provider, duration: duration, key: key, to: &twentyFourHourModels)
            }
            if date >= dayStart {
                todayCostCoverage.record(hasRecordedCost: recordedCostUSD != nil)
                todayTokens += visibleTokens
                todayDetailed.add(tokens: current, costUSD: recordedCostUSD ?? 0)
                add(tokens: current, cost: cost, model: model, provider: provider, duration: duration, key: key, to: &todayModels)
            }
            lastUpdatedAt = maxDate(lastUpdatedAt, date)
        }

        let detailedCostAvailability = DetailedUsageCostAvailability(
            today: todayCostCoverage.isComplete,
            twentyFourHour: twentyFourHourCostCoverage.isComplete,
            sevenDay: sevenDayCostCoverage.isComplete,
            month: monthCostCoverage.isComplete,
            thirtyDay: thirtyDayCostCoverage.isComplete,
            lifetime: lifetimeCostCoverage.isComplete
        )
        if !detailedCostAvailability.today { todayDetailed.estimatedCostUSD = 0 }
        if !detailedCostAvailability.twentyFourHour { twentyFourHourDetailed.estimatedCostUSD = 0 }
        if !detailedCostAvailability.sevenDay { sevenDayDetailed.estimatedCostUSD = 0 }
        if !detailedCostAvailability.month { monthDetailed.estimatedCostUSD = 0 }
        if !detailedCostAvailability.thirtyDay { thirtyDayDetailed.estimatedCostUSD = 0 }
        if !detailedCostAvailability.lifetime { lifetimeDetailed.estimatedCostUSD = 0 }

        let dailyCostAvailability = trendDailyCostCoverage.mapValues(\.isComplete)
        let modelDailyCostAvailability = trendDailyCostCoverageByModel.mapValues { coverageByDay in
            coverageByDay.mapValues(\.isComplete)
        }
        for (dayKey, available) in dailyCostAvailability where !available {
            trendDailyUsage[dayKey]?.estimatedCostUSD = 0
        }
        for (modelID, coverageByDay) in modelDailyCostAvailability {
            for (dayKey, available) in coverageByDay where !available {
                trendDailyUsageByModel[modelID]?[dayKey]?.estimatedCostUSD = 0
            }
        }
        if !lifetimeCostCoverage.isComplete {
            messages.append("部分 MimoCode 消息缺少上游成本估算；仅隐藏受影响时间范围的汇总费用")
        }

        let attributedSessionTokens = aggregateByRoot(sessionValues: sessionTokens, rootSessionIDs: rootSessionIDs)
        let attributedSessionCosts = aggregateByRoot(sessionValues: sessionRecordedCostUSD, rootSessionIDs: rootSessionIDs)
        let attributedSessionTokenEventCounts = aggregateByRoot(
            sessionValues: sessionTokenEventCounts,
            rootSessionIDs: rootSessionIDs
        )
        let attributedSessionCostEventCounts = aggregateByRoot(
            sessionValues: sessionCostEventCounts,
            rootSessionIDs: rootSessionIDs
        )
        let completeAttributedSessionCosts = attributedSessionCosts.filter { sessionID, _ in
            let eventCount = attributedSessionTokenEventCounts[sessionID] ?? 0
            return eventCount > 0 && attributedSessionCostEventCounts[sessionID] == eventCount
        }
        let attributedSessionLastTokenAt = aggregateDatesByRoot(
            sessionValues: sessionLastTokenAt,
            rootSessionIDs: rootSessionIDs
        )
        let attributedRecentSessionTokens = aggregateByRoot(
            sessionValues: recentSessionTokens,
            rootSessionIDs: rootSessionIDs
        )
        let attributedRecentSessionCosts = aggregateByRoot(
            sessionValues: recentSessionRecordedCostUSD,
            rootSessionIDs: rootSessionIDs
        )
        let attributedRecentSessionTokenEventCounts = aggregateByRoot(
            sessionValues: recentSessionTokenEventCounts,
            rootSessionIDs: rootSessionIDs
        )
        let attributedRecentSessionCostEventCounts = aggregateByRoot(
            sessionValues: recentSessionCostEventCounts,
            rootSessionIDs: rootSessionIDs
        )
        let completeAttributedRecentSessionCosts = attributedRecentSessionCosts.filter { sessionID, _ in
            let eventCount = attributedRecentSessionTokenEventCounts[sessionID] ?? 0
            return eventCount > 0 && attributedRecentSessionCostEventCounts[sessionID] == eventCount
        }
        let attributedRecentSessionLastTokenAt = aggregateDatesByRoot(
            sessionValues: recentSessionLastTokenAt,
            rootSessionIDs: rootSessionIDs
        )
        cachedSessionTokenTotals = sessionTokens

        let recentThreads = rootSessions.prefix(5).map { session in
            LocalThread(
                id: session.id,
                title: session.title,
                tokens: attributedSessionTokens[session.id] ?? 0,
                updatedAt: session.updatedAt,
                model: nil,
                cwd: session.directory,
                archived: session.archivedAt != nil
            )
        }
        let projectBoard = makeProjectBoard(
            sessions: rootSessions,
            sessionTokens: attributedSessionTokens,
            sessionCosts: completeAttributedSessionCosts,
            sessionLastTokenAt: attributedSessionLastTokenAt,
            recentSessionTokens: attributedRecentSessionTokens,
            recentSessionCosts: completeAttributedRecentSessionCosts,
            recentSessionLastTokenAt: attributedRecentSessionLastTokenAt
        )
        let toolUsages = loadToolUsages(
            sqlite: sqlite,
            database: database,
            sessionTokens: sessionTokens,
            sessionRecordedCosts: sessionRecordedCostUSD,
            sessionsWithCompleteCost: Set(sessionTokenEventCounts.compactMap { sessionID, eventCount in
                eventCount > 0 && sessionCostEventCounts[sessionID] == eventCount ? sessionID : nil
            })
        )
        let skillUsages = loadSkillUsages(
            sqlite: sqlite,
            database: database,
            rootSessionIDs: rootSessionIDs
        )
        let inferencePerformance: ModelInferencePerformanceHistory? = {
            guard let firstSample = inferenceSamples.first else { return nil }
            return ModelInferencePerformanceBuilder.makeHistory(
                samples: inferenceSamples,
                recordingStartedAt: inferenceSamples.reduce(firstSample.completedAt) {
                    min($0, $1.completedAt)
                },
                dayStart: dayStart,
                calendar: calendar
            )
        }()

        let usage = LocalUsage(
            lifetimeTokens: lifetimeTokens,
            todayTokens: todayTokens,
            sevenDayTokens: sevenDayTokens,
            threadCount: rootSessions.count,
            lastUpdatedAt: lastUpdatedAt ?? rootSessions.compactMap(\.updatedAt).max(),
            dailyBuckets: sevenDayBuckets(
                dailyTokens: dailyTokens,
                dayStart: dayStart,
                calendar: calendar,
                statistics: context.statistics
            ),
            recentThreads: recentThreads,
            detailedUsage: DetailedUsage(
                today: todayDetailed,
                twentyFourHour: twentyFourHourDetailed,
                sevenDay: sevenDayDetailed,
                month: monthDetailed,
                thirtyDay: thirtyDayDetailed,
                lifetime: lifetimeDetailed,
                parsedFileCount: tokenEventCount > 0 ? 1 : 0,
                tokenEventCount: tokenEventCount,
                costAvailability: detailedCostAvailability
            ),
            usageTrend: makeUsageTrend(
                dailyUsage: trendDailyUsage,
                dayStart: dayStart,
                sevenDayStart: sevenDayStart,
                trendStart: trendStart,
                monthStart: monthStart,
                calendar: calendar,
                statistics: context.statistics,
                modelDailyUsage: trendDailyUsageByModel,
                modelNamesByID: trendModelNamesByID,
                dailyCostAvailability: dailyCostAvailability,
                modelDailyCostAvailability: modelDailyCostAvailability
            ),
            inferencePerformance: inferencePerformance,
            projectBoard: projectBoard,
            toolUsages: toolUsages,
            skillUsages: skillUsages,
            modelUsage: ModelUsageBreakdown(
                today: makeModelItems(todayModels),
                twentyFourHour: makeModelItems(twentyFourHourModels),
                sevenDay: makeModelItems(sevenDayModels),
                month: makeModelItems(monthModels),
                thirtyDay: makeModelItems(thirtyDayModels),
                lifetime: makeModelItems(lifetimeModels),
                sevenDayTrend: makeTrendDays(
                    values: sevenDayTrendModels,
                    dayStart: dayStart,
                    calendar: calendar,
                    statistics: context.statistics
                )
            )
        )
        MimoUsageSnapshotCache.shared.store(
            usage,
            database: database,
            fingerprint: mimoDatabaseFingerprint(database),
            context: context
        )
        return usage
    }

    private func makeProjectBoard(
        sessions: [MimoSession],
        sessionTokens: [String: Int64],
        sessionCosts: [String: Double],
        sessionLastTokenAt: [String: Date],
        recentSessionTokens: [String: Int64],
        recentSessionCosts: [String: Double],
        recentSessionLastTokenAt: [String: Date]
    ) -> ProjectBoard {
        ProjectBoard(
            recentProjects: makeProjects(
                sessions: sessions,
                tokensBySession: recentSessionTokens,
                costsBySession: recentSessionCosts,
                lastTokenAtBySession: recentSessionLastTokenAt
            ),
            allProjects: makeProjects(
                sessions: sessions,
                tokensBySession: sessionTokens,
                costsBySession: sessionCosts,
                lastTokenAtBySession: sessionLastTokenAt
            )
        )
    }

    private func makeProjects(
        sessions: [MimoSession],
        tokensBySession: [String: Int64],
        costsBySession: [String: Double],
        lastTokenAtBySession: [String: Date]
    ) -> [ProjectUsage] {
        var projects: [String: MimoProjectAccumulator] = [:]
        for session in sessions {
            let tokens = tokensBySession[session.id] ?? 0
            guard tokens > 0 else { continue }
            let path = session.projectPath.isEmpty ? session.directory : session.projectPath
            let projectID = session.projectID.isEmpty ? (path.isEmpty ? "uncategorized" : path) : session.projectID
            let name = path.isEmpty ? "未归类" : URL(fileURLWithPath: path).lastPathComponent
            var project = projects[projectID] ?? MimoProjectAccumulator(
                id: projectID,
                name: name.isEmpty ? "未归类" : name,
                fullPath: path
            )
            project.add(
                sessionID: session.id,
                tokens: tokens,
                recordedCostUSD: costsBySession[session.id],
                lastActiveAt: lastTokenAtBySession[session.id] ?? session.updatedAt
            )
            projects[projectID] = project
        }
        return projects.values
            .map { $0.makeUsage() }
            .sorted {
                if $0.tokens != $1.tokens { return $0.tokens > $1.tokens }
                return ($0.lastActiveAt ?? .distantPast) > ($1.lastActiveAt ?? .distantPast)
            }
    }

    private func loadToolUsages(
        sqlite: URL,
        database: URL,
        sessionTokens: [String: Int64],
        sessionRecordedCosts: [String: Double],
        sessionsWithCompleteCost: Set<String>
    ) -> [ToolUsage] {
        let partColumns = tableColumns("part", sqlite: sqlite, database: database)
        guard partColumns.contains("session_id"), partColumns.contains("data") else { return [] }
        let importedPartPredicate = importedPartExclusionPredicate(
            partAlias: "pt",
            sqlite: sqlite,
            database: database
        )
        let query = """
        SELECT
          pt.session_id AS sessionId,
          json_extract(pt.data, '$.tool') AS tool,
          COUNT(*) AS callCount
        FROM part pt
        WHERE json_valid(pt.data)
          AND json_extract(pt.data, '$.type') = 'tool'
          AND json_extract(pt.data, '$.tool') IS NOT NULL
          \(importedPartPredicate)
        GROUP BY pt.session_id, json_extract(pt.data, '$.tool');
        """
        let rows = runSQLite(sqlite: sqlite, database: database, query: query)
        var callsBySession: [String: [(name: String, count: Int)]] = [:]
        for row in rows {
            guard let sessionID = mimoString(row["sessionId"]),
                  let name = mimoString(row["tool"]),
                  !name.isEmpty
            else { continue }
            let count = max(0, Int(mimoInt64(row["callCount"]) ?? 0))
            guard count > 0 else { continue }
            callsBySession[sessionID, default: []].append((name, count))
        }

        var tools: [String: MimoToolAccumulator] = [:]
        for (sessionID, calls) in callsBySession {
            let totalCalls = calls.reduce(0) { $0 + $1.count }
            let tokens = sessionTokens[sessionID] ?? 0
            let recordedCostUSD = sessionsWithCompleteCost.contains(sessionID)
                ? sessionRecordedCosts[sessionID]
                : nil
            for call in calls {
                var tool = tools[call.name] ?? MimoToolAccumulator(name: call.name)
                let estimatedTokens: Int64
                if totalCalls > 0, tokens > 0 {
                    estimatedTokens = Int64(
                        (Double(tokens) * Double(call.count) / Double(totalCalls)).rounded()
                    )
                } else {
                    estimatedTokens = 0
                }
                let allocatedCostUSD = recordedCostUSD.map {
                    totalCalls > 0 ? $0 * Double(call.count) / Double(totalCalls) : 0
                }
                tool.add(
                    callCount: call.count,
                    estimatedTokens: estimatedTokens,
                    recordedCostUSD: allocatedCostUSD
                )
                tools[call.name] = tool
            }
        }
        return tools.values
            .map { $0.makeUsage() }
            .sorted {
                if $0.callCount != $1.callCount { return $0.callCount > $1.callCount }
                return $0.name < $1.name
            }
    }

    private func loadSkillUsages(
        sqlite: URL,
        database: URL,
        rootSessionIDs: [String: String]
    ) -> [SkillUsage] {
        let partColumns = tableColumns("part", sqlite: sqlite, database: database)
        guard partColumns.contains("session_id"), partColumns.contains("data") else { return [] }
        let timeCreatedExpression = partColumns.contains("time_created") ? "pt.time_created" : "NULL"
        let importedPartPredicate = importedPartExclusionPredicate(
            partAlias: "pt",
            sqlite: sqlite,
            database: database
        )
        let query = """
        SELECT
          pt.session_id AS sessionId,
          \(timeCreatedExpression) AS timeCreated,
          json_extract(pt.data, '$.state.input.name') AS skillName,
          json_extract(pt.data, '$.state.metadata.dir') AS skillDirectory
        FROM part pt
        WHERE json_valid(pt.data)
          AND json_extract(pt.data, '$.type') = 'tool'
          AND json_extract(pt.data, '$.tool') = 'skill'
          \(importedPartPredicate)
        ORDER BY timeCreated ASC;
        """
        let rows = runSQLite(sqlite: sqlite, database: database, query: query)
        var skills: [String: MimoSkillAccumulator] = [:]
        for row in rows {
            guard let sessionID = mimoString(row["sessionId"]) else { continue }
            let directory = mimoString(row["skillDirectory"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawName = mimoString(row["skillName"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let path: String
            if directory.isEmpty {
                path = rawName
            } else if URL(fileURLWithPath: directory).pathExtension.lowercased() == "md" {
                path = directory
            } else {
                path = URL(fileURLWithPath: directory).appendingPathComponent("SKILL.md").path
            }
            let fallbackName = directory.isEmpty ? "Skill" : URL(fileURLWithPath: directory).lastPathComponent
            let name = rawName.isEmpty ? fallbackName : rawName
            let key = path.isEmpty ? name : path
            var skill = skills[key] ?? MimoSkillAccumulator(name: name, path: path)
            skill.add(
                sessionID: rootSessionIDs[sessionID] ?? sessionID,
                at: mimoDate(row["timeCreated"])
            )
            skills[key] = skill
        }
        return skills.values
            .map { $0.makeUsage() }
            .sorted {
                if $0.loadCount != $1.loadCount { return $0.loadCount > $1.loadCount }
                if ($0.staticTokenEstimate ?? -1) != ($1.staticTokenEstimate ?? -1) {
                    return ($0.staticTokenEstimate ?? -1) > ($1.staticTokenEstimate ?? -1)
                }
                return $0.name < $1.name
            }
    }

    func loadTaskBoard(context: RuntimeLoadContext, messages: inout [String]) -> TaskBoard? {
        guard let database = databaseURL(context: context), let sqlite = sqliteURL() else {
            messages.append("任务看板未找到 MimoCode SQLite 数据源")
            return nil
        }

        let allSessions = loadSessions(sqlite: sqlite, database: database)
        let rootSessionIDs = makeRootSessionIDs(sessions: allSessions)
        let sessions = allSessions.filter { rootSessionIDs[$0.id] == $0.id }
        let dayStart = context.statistics.calendar.startOfDay(for: context.now)
        let activeCutoff = context.now.addingTimeInterval(-2 * 60 * 60)
        let dayStartMilliseconds = Int64(dayStart.timeIntervalSince1970 * 1_000)
        let taskColumns = tableColumns("task", sqlite: sqlite, database: database)
        let sessionColumns = tableColumns("session", sqlite: sqlite, database: database)
        let topLevelTaskPredicate = taskColumns.contains("parent_task_id")
            ? "AND t.parent_task_id IS NULL"
            : ""
        let rootSessionPredicate = sessionColumns.contains("parent_id")
            ? "AND s.parent_id IS NULL"
            : ""
        let requiredTaskColumns: Set<String> = ["id", "session_id", "status", "last_event_at"]
        let taskRows: [[String: Any]]
        if requiredTaskColumns.isSubset(of: taskColumns) {
            let summaryExpression = taskColumns.contains("summary") ? "t.summary" : "NULL"
            let taskQuery = """
            SELECT
              t.id AS taskId,
              t.session_id AS sessionId,
              t.status,
              \(summaryExpression) AS summary,
              t.last_event_at AS updatedAt,
              s.title AS sessionTitle,
              s.directory,
              COALESCE(NULLIF(p.worktree, ''), s.directory) AS projectPath
            FROM task t
            JOIN session s ON s.id = t.session_id
            LEFT JOIN project p ON p.id = s.project_id
            WHERE (
              LOWER(t.status) IN ('open', 'pending', 'in_progress', 'running', 'active', 'blocked', 'scheduled', 'cron')
              OR t.last_event_at >= \(dayStartMilliseconds)
            )
            \(topLevelTaskPredicate)
            \(rootSessionPredicate)
            ORDER BY t.last_event_at DESC;
            """
            taskRows = runSQLite(sqlite: sqlite, database: database, query: taskQuery)
        } else {
            taskRows = []
        }
        var columns: [TaskColumnKind: [TaskItem]] = [:]
        var representedSessionIDs = Set<String>()

        for row in taskRows {
            guard let taskID = mimoString(row["taskId"]),
                  let sessionID = mimoString(row["sessionId"])
            else { continue }
            let status = mimoString(row["status"]) ?? "open"
            let kind = mimoTaskKind(status)
            representedSessionIDs.insert(sessionID)
            columns[kind, default: []].append(makeTaskItem(
                taskID: taskID,
                sessionID: sessionID,
                status: status,
                summary: mimoString(row["summary"]),
                sessionTitle: mimoString(row["sessionTitle"]),
                projectPath: mimoString(row["projectPath"]) ?? mimoString(row["directory"]) ?? "",
                updatedAt: mimoDate(row["updatedAt"]),
                tokens: nil,
                kind: kind
            ))
        }

        let fallbackTokens = aggregateByRoot(
            sessionValues: loadSessionTokenTotals(sqlite: sqlite, database: database),
            rootSessionIDs: rootSessionIDs
        )
        for session in sessions where !representedSessionIDs.contains(session.id)
            && ((session.updatedAt ?? .distantPast) >= dayStart || (session.archivedAt ?? .distantPast) >= dayStart) {
            let kind: TaskColumnKind
            if session.archivedAt != nil {
                kind = .done
            } else if (session.updatedAt ?? .distantPast) >= activeCutoff {
                kind = .active
            } else {
                kind = .pending
            }
            columns[kind, default: []].append(makeTaskItem(
                session: session,
                tokens: fallbackTokens[session.id],
                kind: kind
            ))
        }

        columns[.scheduled, default: []].append(contentsOf: loadScheduledTasks(
            sessions: sessions,
            context: context,
            messages: &messages
        ))

        return TaskBoard(refreshedAt: context.now, columns: [
            makeColumn(.active, title: "进行中", items: columns[.active] ?? []),
            makeColumn(.pending, title: "待处理", items: columns[.pending] ?? []),
            makeColumn(.scheduled, title: "定时", items: columns[.scheduled] ?? []),
            makeColumn(.done, title: "完成", items: columns[.done] ?? [])
        ])
    }

    private func makeColumn(_ kind: TaskColumnKind, title: String, items: [TaskItem]) -> TaskColumn {
        let sorted = items.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
        return TaskColumn(id: kind, title: title, count: sorted.count, items: sorted)
    }

    private func loadScheduledTasks(
        sessions: [MimoSession],
        context: RuntimeLoadContext,
        messages: inout [String]
    ) -> [TaskItem] {
        var seenRoots = Set<String>()
        let roots = sessions.compactMap { session -> URL? in
            let path = session.projectPath.isEmpty ? session.directory : session.projectPath
            guard !path.isEmpty else { return nil }
            let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            guard seenRoots.insert(root.path).inserted else { return nil }
            return root
        }

        var items: [TaskItem] = []
        for root in roots {
            let file = root.appendingPathComponent(".mimocode/scheduled_tasks.json")
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            guard let data = readBoundedRegularFile(file, maximumBytes: 1 * 1_024 * 1_024),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tasks = object["tasks"] as? [[String: Any]]
            else {
                if !messages.contains("MimoCode 定时任务配置无效，已忽略") {
                    messages.append("MimoCode 定时任务配置无效，已忽略")
                }
                continue
            }

            let projectName = root.lastPathComponent.isEmpty ? "MimoCode" : root.lastPathComponent
            for task in tasks {
                guard let id = mimoString(task["id"]), !id.isEmpty,
                      let expression = mimoString(task["cron"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !expression.isEmpty,
                      task["prompt"] is String,
                      let createdAt = mimoDate(task["createdAt"]),
                      let schedule = MimoCronSchedule(expression: expression)
                else { continue }

                let recurring = mimoBool(task["recurring"]) ?? false
                let permanent = mimoBool(task["permanent"]) ?? false
                let lastFiredAt = mimoDate(task["lastFiredAt"])
                if !recurring, lastFiredAt != nil { continue }

                let kind = mimoString(task["kind"])?.lowercased() == "loop" ? "loop" : "cron"
                let compactID = id.replacingOccurrences(of: "-", with: "")
                let anchor = lastFiredAt ?? createdAt
                let computedNextRun = schedule.nextRun(
                    anchor: anchor,
                    taskID: id,
                    recurring: recurring
                )
                let isDue = computedNextRun.map { $0 <= context.now } ?? false
                let isAged = recurring
                    && !permanent
                    && context.now.timeIntervalSince(createdAt) >= 7 * 24 * 60 * 60
                let scheduleDetail: String
                if isDue, isAged {
                    scheduleDetail = schedule.summary + " · 待触发后结束"
                } else if isDue {
                    scheduleDetail = schedule.summary + " · 已到触发时间"
                } else {
                    scheduleDetail = schedule.summary
                }
                items.append(TaskItem(
                    id: "mimo-schedule:\(root.path):\(id)",
                    code: "MIMO-" + compactID.suffix(4).uppercased(),
                    title: kind == "loop" ? "MiMoCode Loop · \(projectName)" : "MiMoCode Schedule · \(projectName)",
                    detail: scheduleDetail,
                    chip: kind == "loop" ? "Loop" : "Cron",
                    updatedAt: lastFiredAt ?? createdAt,
                    tokens: nil,
                    kind: .scheduled,
                    sourceKind: .mimoTask,
                    displayState: .scheduled,
                    stateBasis: .scheduleConfig,
                    rawStatus: kind,
                    nextRunAt: isDue ? nil : computedNextRun
                ))
            }
        }
        return items
    }

    private func makeTaskItem(session: MimoSession, tokens: Int64?, kind: TaskColumnKind) -> TaskItem {
        let compactId = session.id.replacingOccurrences(of: "-", with: "")
        let displayState: TaskDisplayState
        let stateBasis: TaskStateBasis
        let chip: String
        switch kind {
        case .active:
            chip = "Active"
            displayState = .recentlyActive
            stateBasis = .activityWindow
        case .pending:
            chip = "Idle"
            displayState = .continueLater
            stateBasis = .activityWindow
        case .scheduled:
            chip = "Cron"
            displayState = .scheduled
            stateBasis = .scheduleConfig
        case .done:
            chip = "Done"
            displayState = .archived
            stateBasis = .archive
        }
        return TaskItem(
            id: session.id + kind.rawValue,
            code: "MIMO-" + compactId.suffix(4).uppercased(),
            title: session.title,
            detail: URL(fileURLWithPath: session.directory).lastPathComponent,
            chip: chip,
            updatedAt: session.updatedAt,
            tokens: tokens,
            kind: kind,
            sourceKind: .mimoSession,
            displayState: displayState,
            stateBasis: stateBasis
        )
    }

    private func makeTaskItem(
        taskID: String,
        sessionID: String,
        status: String,
        summary: String?,
        sessionTitle: String?,
        projectPath: String,
        updatedAt: Date?,
        tokens: Int64?,
        kind: TaskColumnKind
    ) -> TaskItem {
        let compactID = taskID.replacingOccurrences(of: "-", with: "")
        let trimmedSummary = summary?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = sessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayState = mimoTaskDisplayState(status, kind: kind)
        return TaskItem(
            id: sessionID + taskID + kind.rawValue,
            code: "MIMO-" + compactID.suffix(4).uppercased(),
            title: trimmedSummary.flatMap { $0.isEmpty ? nil : $0 }
                ?? trimmedTitle.flatMap { $0.isEmpty ? nil : $0 }
                ?? "Untitled",
            detail: projectPath.isEmpty ? "MimoCode" : URL(fileURLWithPath: projectPath).lastPathComponent,
            chip: mimoTaskChip(status, kind: kind),
            updatedAt: updatedAt,
            tokens: tokens,
            kind: kind,
            runtimeState: mimoTaskRuntimeState(displayState),
            sourceKind: .mimoTask,
            displayState: displayState,
            stateBasis: .explicit,
            rawStatus: status
        )
    }

    private func loadSessionTokenTotals(sqlite: URL, database: URL) -> [String: Int64] {
        if let cachedSessionTokenTotals { return cachedSessionTokenTotals }
        let importedMessagePredicate = importedMessageExclusionPredicate(
            messageIDExpression: "m.id",
            sessionExpression: "m.session_id",
            sqlite: sqlite,
            database: database
        )
        let query = """
        SELECT
          m.session_id AS sessionId,
          CAST(SUM(MAX(
            COALESCE(json_extract(m.data, '$.tokens.total'), 0),
            COALESCE(json_extract(m.data, '$.tokens.input'), 0)
              + COALESCE(json_extract(m.data, '$.tokens.output'), 0)
              + COALESCE(json_extract(m.data, '$.tokens.reasoning'), 0)
              + COALESCE(json_extract(m.data, '$.tokens.cache.read'), 0)
              + COALESCE(json_extract(m.data, '$.tokens.cache.write'), 0)
          )) AS INTEGER) AS tokens
        FROM message m
        WHERE json_valid(m.data)
          AND json_extract(m.data, '$.role') = 'assistant'
          \(importedMessagePredicate)
        GROUP BY m.session_id;
        """
        let totals: [String: Int64] = Dictionary(uniqueKeysWithValues: runSQLite(sqlite: sqlite, database: database, query: query).compactMap { row -> (String, Int64)? in
            guard let sessionID = mimoString(row["sessionId"]),
                  let tokens = mimoInt64(row["tokens"])
            else { return nil }
            return (sessionID, tokens)
        })
        cachedSessionTokenTotals = totals
        return totals
    }

    private func loadSessions(sqlite: URL, database: URL) -> [MimoSession] {
        if let cachedSessions { return cachedSessions }
        let columns = tableColumns("session", sqlite: sqlite, database: database)
        let parentExpression = columns.contains("parent_id") ? "s.parent_id" : "NULL"
        let importedOnlySessionPredicate = importedOnlySessionExclusionPredicate(
            sessionExpression: "s.id",
            sqlite: sqlite,
            database: database
        )
        let query = """
        SELECT
          s.id,
          \(parentExpression) AS parentId,
          s.project_id AS projectId,
          COALESCE(NULLIF(p.worktree, ''), s.directory) AS projectPath,
          s.title,
          s.directory,
          s.time_updated AS updatedAt,
          s.time_archived AS archivedAt
        FROM session s
        LEFT JOIN project p ON p.id = s.project_id
        WHERE 1 = 1
          \(importedOnlySessionPredicate)
        ORDER BY s.time_updated DESC;
        """
        let sessions: [MimoSession] = runSQLite(sqlite: sqlite, database: database, query: query).compactMap { object -> MimoSession? in
            guard let id = mimoString(object["id"]) else { return nil }
            let rawTitle = mimoString(object["title"])?.trimmingCharacters(in: .whitespacesAndNewlines)
            return MimoSession(
                id: id,
                parentID: mimoString(object["parentId"]),
                projectID: mimoString(object["projectId"]) ?? "",
                projectPath: mimoString(object["projectPath"]) ?? "",
                title: rawTitle.flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled",
                directory: mimoString(object["directory"]) ?? "",
                updatedAt: mimoDate(object["updatedAt"]),
                archivedAt: mimoDate(object["archivedAt"])
            )
        }
        cachedSessions = sessions
        return sessions
    }

    private func makeRootSessionIDs(sessions: [MimoSession]) -> [String: String] {
        let parents = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0.parentID) })
        let knownIDs = Set(sessions.map(\.id))
        var roots: [String: String] = [:]
        for session in sessions {
            var current = session.id
            var visited = Set<String>()
            while let parent = parents[current] ?? nil, !parent.isEmpty {
                guard knownIDs.contains(parent), visited.insert(current).inserted else { break }
                current = parent
            }
            roots[session.id] = current
        }
        return roots
    }

    private func aggregateByRoot(
        sessionValues: [String: Int64],
        rootSessionIDs: [String: String]
    ) -> [String: Int64] {
        sessionValues.reduce(into: [:]) { result, item in
            result[rootSessionIDs[item.key] ?? item.key, default: 0] += item.value
        }
    }

    private func aggregateByRoot(
        sessionValues: [String: Double],
        rootSessionIDs: [String: String]
    ) -> [String: Double] {
        sessionValues.reduce(into: [:]) { result, item in
            result[rootSessionIDs[item.key] ?? item.key, default: 0] += item.value
        }
    }

    private func aggregateDatesByRoot(
        sessionValues: [String: Date],
        rootSessionIDs: [String: String]
    ) -> [String: Date] {
        sessionValues.reduce(into: [:]) { result, item in
            let rootID = rootSessionIDs[item.key] ?? item.key
            result[rootID] = maxDate(result[rootID], item.value)
        }
    }

    private func sevenDayBuckets(
        dailyTokens: [String: Int64],
        dayStart: Date,
        calendar: Calendar,
        statistics: StatisticsContext
    ) -> [DailyTokenBucket] {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M/d"
        return (0..<7).compactMap { index in
            guard let date = calendar.date(byAdding: .day, value: index - 6, to: dayStart) else { return nil }
            let key = statistics.dayKey(for: date)
            return DailyTokenBucket(
                id: key,
                label: index == 6 ? "今天" : formatter.string(from: date),
                tokens: dailyTokens[key] ?? 0
            )
        }
    }

    private func add(
        tokens: TokenBreakdown,
        cost: MimoCostObservation?,
        model: String,
        provider: String,
        duration: TimeInterval?,
        key: String,
        to values: inout [String: MimoModelAccumulator]
    ) {
        var value = values[key] ?? MimoModelAccumulator(model: model, provider: provider)
        value.add(tokens, cost: cost, duration: duration)
        values[key] = value
    }

    private func makeModelItems(_ values: [String: MimoModelAccumulator]) -> [ModelUsageItem] {
        values.map { _, value in
            let price = modelUsageTokenPrice(for: value.model)
            let usesRecordedCost = value.costSource == .recorded
            let displayedCurrency = value.costCurrency ?? price.currency
            return ModelUsageItem(
                model: value.model,
                provider: value.provider,
                tokens: value.tokens.visibleTotalTokens,
                uncachedInputTokens: value.tokens.uncachedInputTokens,
                cachedInputTokens: value.tokens.billableCachedInputTokens,
                outputTokens: value.tokens.outputTokens,
                estimatedCostUSD: value.estimatedCost,
                inputPricePerMillion: usesRecordedCost ? 0 : price.inputPerMillion,
                cachedInputPricePerMillion: usesRecordedCost ? 0 : price.cachedInputPerMillion,
                outputPricePerMillion: usesRecordedCost ? 0 : price.outputPerMillion,
                currency: displayedCurrency,
                endToEndTokensPerSecond: value.endToEndTokensPerSecond
            )
        }
        .sorted { $0.tokens == $1.tokens ? $0.model < $1.model : $0.tokens > $1.tokens }
    }

    private func makeTrendDays(
        values: [String: (date: Date, models: [String: MimoModelAccumulator])],
        dayStart: Date,
        calendar: Calendar,
        statistics: StatisticsContext
    ) -> [ModelUsageTrendDay] {
        (0..<7).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: offset - 6, to: dayStart) else { return nil }
            let dayKey = statistics.dayKey(for: date)
            let models: [String: MimoModelAccumulator] = values[dayKey]?.models ?? [:]
            let segments: [ModelUsageTrendSegment] = models.values.map {
                ModelUsageTrendSegment(model: $0.model, provider: $0.provider, tokens: $0.tokens.visibleTotalTokens)
            }
            .filter { $0.tokens > 0 }
            .sorted { $0.tokens == $1.tokens ? $0.id < $1.id : $0.tokens > $1.tokens }
            return ModelUsageTrendDay(id: dayKey, date: date, segments: segments)
        }
    }

    private func makeUsageTrend(
        dailyUsage: [String: PricedTokenUsage],
        dayStart: Date,
        sevenDayStart: Date,
        trendStart: Date,
        monthStart: Date,
        calendar: Calendar,
        statistics: StatisticsContext,
        modelDailyUsage: [String: [String: PricedTokenUsage]] = [:],
        modelNamesByID: [String: String] = [:],
        dailyCostAvailability: [String: Bool] = [:],
        modelDailyCostAvailability: [String: [String: Bool]] = [:]
    ) -> UsageTrend {
        var buckets: [UsageDayBucket] = []
        var cursor = calendar.startOfDay(for: trendStart)
        let end = calendar.startOfDay(for: dayStart)

        while cursor <= end {
            let key = statistics.dayKey(for: cursor)
            let costAvailable = dailyCostAvailability[key] ?? true
            var usage = dailyUsage[key] ?? .zero
            if !costAvailable {
                usage.estimatedCostUSD = 0
            }
            buckets.append(UsageDayBucket(
                id: key,
                date: cursor,
                usage: usage,
                sourceQuality: .detailed,
                costAvailable: costAvailable
            ))
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
        }

        var sevenDay = PricedTokenUsage.zero
        var previousSevenDayTokens: Int64 = 0
        var month = PricedTokenUsage.zero
        var sevenDayCostAvailable = true
        var monthCostAvailable = true
        let previousSevenDayStart = calendar.date(byAdding: .day, value: -7, to: sevenDayStart) ?? sevenDayStart

        for bucket in buckets {
            if bucket.date >= sevenDayStart {
                sevenDayCostAvailable = sevenDayCostAvailable && bucket.costAvailable != false
                sevenDay.add(
                    tokens: bucket.usage.tokens,
                    costUSD: bucket.costAvailable == false ? 0 : bucket.usage.estimatedCostUSD
                )
            } else if bucket.date >= previousSevenDayStart {
                previousSevenDayTokens += bucket.tokens
            }
            if bucket.date >= monthStart {
                monthCostAvailable = monthCostAvailable && bucket.costAvailable != false
                month.add(
                    tokens: bucket.usage.tokens,
                    costUSD: bucket.costAvailable == false ? 0 : bucket.usage.estimatedCostUSD
                )
            }
        }
        if !sevenDayCostAvailable { sevenDay.estimatedCostUSD = 0 }
        if !monthCostAvailable { month.estimatedCostUSD = 0 }

        let peakDay = buckets
            .filter { $0.date >= sevenDayStart }
            .max { $0.tokens < $1.tokens }
        let changePercent: Double?
        let isNewActivity: Bool
        if previousSevenDayTokens > 0 {
            changePercent = (Double(sevenDay.tokens.visibleTotalTokens) - Double(previousSevenDayTokens))
                / Double(previousSevenDayTokens) * 100
            isNewActivity = false
        } else {
            changePercent = nil
            isNewActivity = sevenDay.tokens.visibleTotalTokens > 0
        }

        let heatmapData = makeHeatmapData(
            buckets: buckets,
            endDate: dayStart,
            weekCount: 26,
            calendar: calendar,
            statistics: statistics
        )
        let modelTrends = modelDailyUsage.compactMap { modelID, usage -> ModelUsageTrend? in
            let modelTrend = makeUsageTrend(
                dailyUsage: usage,
                dayStart: dayStart,
                sevenDayStart: sevenDayStart,
                trendStart: trendStart,
                monthStart: monthStart,
                calendar: calendar,
                statistics: statistics,
                dailyCostAvailability: modelDailyCostAvailability[modelID] ?? [:]
            )
            guard modelTrend.activeDayCount > 0 else { return nil }
            return ModelUsageTrend(
                id: modelID,
                model: modelNamesByID[modelID],
                dayBuckets: modelTrend.dayBuckets,
                summary: modelTrend.summary,
                activeDayCount: modelTrend.activeDayCount,
                sevenDayCostAvailable: modelTrend.sevenDayCostAvailable
            )
        }
        .sorted { lhs, rhs in
            let lhsRecent = lhs.summary.sevenDay.tokens.visibleTotalTokens
            let rhsRecent = rhs.summary.sevenDay.tokens.visibleTotalTokens
            if lhsRecent != rhsRecent { return lhsRecent > rhsRecent }
            let lhsTotal = lhs.dayBuckets.reduce(Int64(0)) { $0 + $1.tokens }
            let rhsTotal = rhs.dayBuckets.reduce(Int64(0)) { $0 + $1.tokens }
            if lhsTotal != rhsTotal { return lhsTotal > rhsTotal }
            return (lhs.model ?? "") < (rhs.model ?? "")
        }

        return UsageTrend(
            dayBuckets: buckets,
            heatmapWeeks: heatmapData.weeks,
            heatmapThresholds: heatmapData.thresholds,
            summary: UsageTrendSummary(
                sevenDay: sevenDay,
                dailyAverageTokens: sevenDay.tokens.visibleTotalTokens / 7,
                peakDay: peakDay?.tokens ?? 0 > 0 ? peakDay : nil,
                changePercent: changePercent,
                isNewActivity: isNewActivity
            ),
            modelTrends: modelTrends,
            month: month,
            projectedMonthCostUSD: nil,
            activeDayCount: buckets.filter { $0.tokens > 0 }.count,
            sourceQuality: .detailed,
            costAvailable: buckets.allSatisfy { $0.costAvailable != false },
            sevenDayCostAvailable: sevenDayCostAvailable,
            monthCostAvailable: monthCostAvailable
        )
    }

    private func makeHeatmapData(
        buckets: [UsageDayBucket],
        endDate: Date,
        weekCount: Int,
        calendar: Calendar,
        statistics: StatisticsContext
    ) -> (weeks: [[UsageHeatmapDay]], thresholds: [Int64]) {
        let latestDate = calendar.startOfDay(for: endDate)
        let currentWeekStart = weekStart(for: latestDate, calendar: calendar)
        let firstWeekStart = calendar.date(
            byAdding: .weekOfYear,
            value: -(weekCount - 1),
            to: currentWeekStart
        ) ?? currentWeekStart
        let bucketByDay = Dictionary(uniqueKeysWithValues: buckets.map { ($0.id, $0) })

        let weeks: [[UsageHeatmapDay]] = (0..<weekCount).map { weekIndex in
            (0..<7).compactMap { weekdayIndex in
                guard let date = calendar.date(
                    byAdding: .day,
                    value: weekIndex * 7 + weekdayIndex,
                    to: firstWeekStart
                ) else { return nil }
                let key = statistics.dayKey(for: date)
                let isFuture = date > latestDate
                return UsageHeatmapDay(
                    id: key,
                    date: date,
                    usage: isFuture ? nil : bucketByDay[key]?.usage,
                    isFuture: isFuture,
                    costAvailable: isFuture ? nil : bucketByDay[key]?.costAvailable
                )
            }
        }
        let values = weeks
            .flatMap { $0 }
            .filter { !$0.isFuture }
            .map(\.tokens)
            .filter { $0 > 0 }
            .sorted()
        return (weeks, heatmapThresholds(values))
    }

    private func heatmapThresholds(_ values: [Int64]) -> [Int64] {
        guard values.count >= 5 else {
            let maxValue = max(values.max() ?? 0, 1)
            return [maxValue / 5, maxValue * 2 / 5, maxValue * 3 / 5, maxValue * 4 / 5]
                .map { max($0, 1) }
        }
        return [
            quantile(values, fraction: 0.25),
            quantile(values, fraction: 0.50),
            quantile(values, fraction: 0.75),
            quantile(values, fraction: 0.90)
        ]
    }

    private func quantile(_ values: [Int64], fraction: Double) -> Int64 {
        guard !values.isEmpty else { return 1 }
        let index = min(values.count - 1, max(0, Int((Double(values.count - 1) * fraction).rounded())))
        return max(values[index], 1)
    }

    private func weekStart(for date: Date, calendar: Calendar) -> Date {
        let weekday = calendar.component(.weekday, from: date)
        let mondayOffset = (weekday + 5) % 7
        return calendar.date(
            byAdding: .day,
            value: -mondayOffset,
            to: calendar.startOfDay(for: date)
        ) ?? date
    }

    private func databaseURL(context: RuntimeLoadContext) -> URL? {
        if didResolveDatabase { return resolvedDatabase }
        didResolveDatabase = true
        resolvedDatabase = MimoCodeDataSourceLocator.databaseURL(context: context)
        return resolvedDatabase
    }

    private func sqliteURL() -> URL? {
        if didResolveSQLite { return resolvedSQLite }
        didResolveSQLite = true
        resolvedSQLite = MimoCodeDataSourceLocator.sqliteURL()
        return resolvedSQLite
    }

    private func tableColumns(_ table: String, sqlite: URL, database: URL) -> Set<String> {
        guard table.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { return [] }
        if let cached = cachedTableColumns[table] { return cached }
        let columns = Set(runSQLite(
            sqlite: sqlite,
            database: database,
            query: "PRAGMA table_info(\(table));"
        ).compactMap { mimoString($0["name"]) })
        cachedTableColumns[table] = columns
        return columns
    }

    private func importedMessageExclusionPredicate(
        messageIDExpression: String,
        sessionExpression: String,
        sqlite: URL,
        database: URL
    ) -> String {
        var predicates: [String] = []
        for table in ["external_import", "claude_import"] {
            let columns = tableColumns(table, sqlite: sqlite, database: database)
            guard columns.contains("session_id") else { continue }
            if columns.contains("message_ids") {
                predicates.append("""
                NOT EXISTS (
                  SELECT 1
                  FROM \(table) imported
                  WHERE imported.session_id = \(sessionExpression)
                    AND (
                      imported.message_ids IS NULL
                      OR NOT json_valid(imported.message_ids)
                      OR EXISTS (
                        SELECT 1 FROM json_each(imported.message_ids) imported_message
                        WHERE imported_message.value = \(messageIDExpression)
                      )
                    )
                )
                """)
            } else {
                predicates.append("""
                NOT EXISTS (
                  SELECT 1 FROM \(table) imported
                  WHERE imported.session_id = \(sessionExpression)
                )
                """)
            }
        }
        return predicates.map { "AND \($0)" }.joined(separator: "\n")
    }

    private func importedPartExclusionPredicate(
        partAlias: String,
        sqlite: URL,
        database: URL
    ) -> String {
        guard tableColumns("part", sqlite: sqlite, database: database).contains("message_id") else {
            return ""
        }
        return importedMessageExclusionPredicate(
            messageIDExpression: "\(partAlias).message_id",
            sessionExpression: "\(partAlias).session_id",
            sqlite: sqlite,
            database: database
        )
    }

    private func importedOnlySessionExclusionPredicate(
        sessionExpression: String,
        sqlite: URL,
        database: URL
    ) -> String {
        let importTables = ["external_import", "claude_import"].filter {
            tableColumns($0, sqlite: sqlite, database: database).contains("session_id")
        }
        guard !importTables.isEmpty else { return "" }
        let hasImport = importTables
            .map { "EXISTS (SELECT 1 FROM \($0) imported WHERE imported.session_id = \(sessionExpression))" }
            .joined(separator: " OR ")
        let nativeMessagePredicate = importedMessageExclusionPredicate(
            messageIDExpression: "native_message.id",
            sessionExpression: "native_message.session_id",
            sqlite: sqlite,
            database: database
        )
        return """
        AND (
          NOT (\(hasImport))
          OR EXISTS (
            SELECT 1 FROM message native_message
            WHERE native_message.session_id = \(sessionExpression)
              \(nativeMessagePredicate)
          )
        )
        """
    }

    private func runSQLite(sqlite: URL, database: URL, query: String) -> [[String: Any]] {
        guard let result = MimoCodeProcessRunner.run(
            executable: sqlite,
            arguments: ["-readonly", "-json", "-cmd", ".timeout 1000", database.path, query],
            maximumOutputBytes: 32 * 1_024 * 1_024,
            timeout: 5
        ) else {
            recordSQLiteFailure("MimoCode 本机数据库读取失败")
            return []
        }
        if result.timedOut {
            recordSQLiteFailure("MimoCode 本机数据库读取超时，已保留上次成功数据")
            return []
        }
        if result.outputExceededLimit {
            recordSQLiteFailure("MimoCode 本机数据量超出单次读取上限")
            return []
        }
        guard result.terminationStatus == 0 else {
            let errorText = String(data: result.errorOutput, encoding: .utf8)?.lowercased() ?? ""
            if errorText.contains("locked") || errorText.contains("busy") {
                recordSQLiteFailure("MimoCode 数据库正忙，已保留上次成功数据")
            } else if errorText.contains("no such table") || errorText.contains("no such column") {
                recordSQLiteFailure("MimoCode 数据库结构暂不兼容，部分本机数据不可用")
            } else {
                recordSQLiteFailure("MimoCode 本机数据库读取失败")
            }
            return []
        }
        guard !result.output.isEmpty else { return [] }
        guard let objects = try? JSONSerialization.jsonObject(with: result.output) as? [[String: Any]] else {
            recordSQLiteFailure("MimoCode 本机数据库返回了无法识别的数据")
            return []
        }
        return objects
    }

    private func recordSQLiteFailure(_ message: String) {
        queryFailureCount += 1
        if !sqliteDiagnostics.contains(message) {
            sqliteDiagnostics.append(message)
        }
    }

}

private struct MimoSession {
    let id: String
    let parentID: String?
    let projectID: String
    let projectPath: String
    let title: String
    let directory: String
    let updatedAt: Date?
    let archivedAt: Date?
}

private struct MimoProjectAccumulator {
    let id: String
    let name: String
    let fullPath: String
    var tokens: Int64 = 0
    var recordedCostUSD: Double = 0
    var hasRecordedCost = false
    var costComplete = true
    var sessionIDs = Set<String>()
    var lastActiveAt: Date?

    mutating func add(
        sessionID: String,
        tokens addedTokens: Int64,
        recordedCostUSD addedCost: Double?,
        lastActiveAt date: Date?
    ) {
        tokens += addedTokens
        if let addedCost {
            recordedCostUSD += max(0, addedCost)
            hasRecordedCost = true
        } else {
            costComplete = false
        }
        sessionIDs.insert(sessionID)
        lastActiveAt = maxDate(lastActiveAt, date)
    }

    func makeUsage() -> ProjectUsage {
        ProjectUsage(
            id: id,
            name: name,
            fullPath: fullPath,
            tokens: tokens,
            estimatedCostUSD: hasRecordedCost && costComplete ? recordedCostUSD : nil,
            threadCount: sessionIDs.count,
            lastActiveAt: lastActiveAt,
            sourceQuality: .detailed
        )
    }
}

private struct MimoToolAccumulator {
    let name: String
    var callCount: Int = 0
    var estimatedTokens: Int64 = 0
    var recordedCostUSD: Double = 0
    var hasRecordedCost = false
    var costComplete = true

    mutating func add(
        callCount addedCalls: Int,
        estimatedTokens addedTokens: Int64,
        recordedCostUSD addedCost: Double?
    ) {
        callCount += addedCalls
        estimatedTokens += addedTokens
        if let addedCost {
            recordedCostUSD += max(0, addedCost)
            hasRecordedCost = true
        } else {
            costComplete = false
        }
    }

    func makeUsage() -> ToolUsage {
        ToolUsage(
            id: name,
            name: name,
            category: toolCategory(for: name),
            callCount: callCount,
            estimatedTokens: estimatedTokens > 0 ? estimatedTokens : nil,
            estimatedCostUSD: hasRecordedCost && costComplete ? recordedCostUSD : nil
        )
    }
}

private struct MimoSkillAccumulator {
    let name: String
    let path: String
    var loadCount: Int = 0
    var sessionIDs = Set<String>()
    var lastLoadedAt: Date?

    mutating func add(sessionID: String, at date: Date?) {
        loadCount += 1
        sessionIDs.insert(sessionID)
        lastLoadedAt = maxDate(lastLoadedAt, date)
    }

    func makeUsage() -> SkillUsage {
        let data = path.isEmpty ? nil : readBoundedRegularFile(
            URL(fileURLWithPath: path),
            maximumBytes: 4 * 1_024 * 1_024
        )
        let text = data.map { String(data: $0, encoding: .utf8) ?? String(decoding: $0, as: UTF8.self) }
        return SkillUsage(
            id: path.isEmpty ? name : path,
            name: name,
            path: path,
            sourceLabel: "MimoCode",
            loadCount: loadCount,
            threadCount: sessionIDs.count,
            staticTokenEstimate: text.map(estimateStaticTokens),
            staticByteCount: data.map { Int64($0.count) },
            lastLoadedAt: lastLoadedAt
        )
    }
}

private struct MimoModelAccumulator {
    let model: String
    let provider: String
    var tokens = TokenBreakdown.zero
    var generatedTokens: Int64 = 0
    var durationSeconds: TimeInterval = 0
    var estimatedCost: Double?
    var costCurrency: ModelTokenCurrency?
    var costSource: MimoCostSource?
    var costIsAmbiguous = false

    mutating func add(_ value: TokenBreakdown, cost: MimoCostObservation?, duration: TimeInterval?) {
        tokens.add(value)
        if cost == nil {
            estimatedCost = nil
            costCurrency = nil
            costSource = nil
            costIsAmbiguous = true
        }
        if let cost, !costIsAmbiguous {
            if let costCurrency, let costSource,
               costCurrency != cost.currency || costSource != cost.source {
                estimatedCost = nil
                self.costCurrency = nil
                self.costSource = nil
                costIsAmbiguous = true
            } else {
                estimatedCost = (estimatedCost ?? 0) + max(0, cost.amount)
                costCurrency = cost.currency
                costSource = cost.source
            }
        }
        guard let duration, duration > 0 else { return }
        generatedTokens += max(value.outputTokens, 0)
        durationSeconds += duration
    }

    var endToEndTokensPerSecond: Double? {
        guard durationSeconds > 0, generatedTokens > 0 else { return nil }
        return Double(generatedTokens) / durationSeconds
    }
}

private struct MimoCostCoverage {
    private(set) var tokenEventCount = 0
    private(set) var recordedCostEventCount = 0

    mutating func record(hasRecordedCost: Bool) {
        tokenEventCount += 1
        if hasRecordedCost {
            recordedCostEventCount += 1
        }
    }

    // No token activity is a complete zero-cost interval, not missing data.
    var isComplete: Bool {
        tokenEventCount == recordedCostEventCount
    }
}

private enum MimoCostSource: Equatable {
    case recorded
    case reference
}

private struct MimoCostObservation {
    let amount: Double
    let currency: ModelTokenCurrency
    let source: MimoCostSource
}

private func mimoTaskKind(_ status: String) -> TaskColumnKind {
    switch status.lowercased() {
    case "in_progress", "running", "active":
        return .active
    case "scheduled", "cron":
        return .scheduled
    case "done", "completed", "abandoned", "cancelled", "canceled":
        return .done
    default:
        return .pending
    }
}

private func mimoTaskChip(_ status: String, kind: TaskColumnKind) -> String {
    let normalized = status.lowercased()
    if normalized == "abandoned" || normalized == "cancelled" || normalized == "canceled" {
        return "Stopped"
    }
    switch kind {
    case .active: return "Active"
    case .pending: return "Open"
    case .scheduled: return "Cron"
    case .done: return "Done"
    }
}

private func mimoTaskDisplayState(_ status: String, kind: TaskColumnKind) -> TaskDisplayState {
    switch status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "in_progress", "running", "active":
        return .running
    case "pending", "open", "todo":
        return .pending
    case "failed", "error":
        return .failed
    case "blocked":
        return .blocked
    case "scheduled", "cron":
        return .scheduled
    case "done", "completed", "success":
        return .completed
    case "abandoned", "cancelled", "canceled":
        return .unknown
    default:
        switch kind {
        case .active: return .running
        case .pending: return .unknown
        case .scheduled: return .scheduled
        case .done: return .unknown
        }
    }
}

private func mimoTaskRuntimeState(_ displayState: TaskDisplayState) -> TaskRuntimeState {
    switch displayState {
    case .running:
        return .running
    case .failed:
        return .failed
    case .blocked:
        return .waitingInput
    case .completed:
        return .completed
    default:
        return .recorded
    }
}

private func mimoString(_ value: Any?) -> String? {
    if value is NSNull { return nil }
    if let value = value as? String { return value }
    if let value { return String(describing: value) }
    return nil
}

private func mimoInt64(_ value: Any?) -> Int64? {
    if let value = value as? Int64 { return value }
    if let value = value as? Int { return Int64(value) }
    if let value = value as? Double { return Int64(value) }
    if let value = value as? NSNumber { return value.int64Value }
    if let value = value as? String { return Int64(value) }
    return nil
}

private func mimoDouble(_ value: Any?) -> Double? {
    if let value = value as? Double { return value.isFinite ? value : nil }
    if let value = value as? Int { return Double(value) }
    if let value = value as? Int64 { return Double(value) }
    if let value = value as? NSNumber {
        let result = value.doubleValue
        return result.isFinite ? result : nil
    }
    if let value = value as? String, let result = Double(value), result.isFinite { return result }
    return nil
}

private func mimoNonnegativeSum(_ lhs: Int64, _ rhs: Int64) -> Int64 {
    let left = max(lhs, 0)
    let right = max(rhs, 0)
    guard left <= Int64.max - right else { return Int64.max }
    return left + right
}

private func mimoTokenCount(_ value: Any?) -> Int64 {
    min(max(mimoInt64(value) ?? 0, 0), 1_000_000_000_000)
}

private func mimoBool(_ value: Any?) -> Bool? {
    if let value = value as? Bool { return value }
    if let value = value as? NSNumber { return value.boolValue }
    if let value = value as? String {
        switch value.lowercased() {
        case "true", "1": return true
        case "false", "0": return false
        default: return nil
        }
    }
    return nil
}

private func mimoDate(_ value: Any?) -> Date? {
    guard let epoch = mimoInt64(value), epoch > 0 else { return nil }
    let seconds = epoch > 10_000_000_000 ? Double(epoch) / 1_000 : Double(epoch)
    return Date(timeIntervalSince1970: seconds)
}

private func mimoModelName(_ value: String?) -> String {
    let raw = (value ?? "unknown").trimmingCharacters(in: .whitespacesAndNewlines)
    let model = raw.isEmpty ? "unknown" : raw
    return model.count <= 28 ? model : String(model.prefix(25)) + "..."
}

private func mimoProviderName(_ value: String?, model: String) -> String {
    let raw = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return raw.isEmpty ? modelProviderName(for: model) : raw
}

private func normalizedMimoInferenceEffort(_ value: String?) -> String? {
    guard let value else { return nil }
    let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return normalized.isEmpty ? nil : normalized
}

private func estimatedMimoReferenceCost(
    tokens: TokenBreakdown,
    price: ModelUsageTokenPrice
) -> Double? {
    guard price.inputPerMillion > 0 || price.cachedInputPerMillion > 0 || price.outputPerMillion > 0 else {
        return nil
    }
    let uncachedInput = Double(tokens.uncachedInputTokens) / 1_000_000 * price.inputPerMillion
    let cachedInput = Double(tokens.billableCachedInputTokens) / 1_000_000 * price.cachedInputPerMillion
    let output = Double(max(tokens.outputTokens, 0)) / 1_000_000 * price.outputPerMillion
    return uncachedInput + cachedInput + output
}

private func maxDate(_ lhs: Date?, _ rhs: Date?) -> Date? {
    switch (lhs, rhs) {
    case let (lhs?, rhs?): return max(lhs, rhs)
    case let (lhs?, nil): return lhs
    case let (nil, rhs?): return rhs
    case (nil, nil): return nil
    }
}
