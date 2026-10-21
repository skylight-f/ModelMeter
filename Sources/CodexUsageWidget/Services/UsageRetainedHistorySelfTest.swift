import Foundation

enum UsageRetainedHistorySelfTest {
    static func run() -> Bool {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var phase = "setup"
        do {
            func check(_ value: Bool) throws { if !value { throw UsageIndexError.databaseFailure } }
            let store = try UsageIndexStore(directory: directory)
            let now = ISO8601DateFormatter().date(from: "2026-09-19T18:00:00Z")!
            let statistics = StatisticsContext(preference: .init(selection: .utc, fixedIdentifier: "UTC"), now: now)
            let fixture = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("tests/fixtures/history-index/codex-counters.jsonl")
            let parsed = try UsageStreamParser.readCodex(url: fixture, targetEnd: UInt64(Data(contentsOf: fixture).count), checkpoint: CodexIndexCheckpoint())
            func delta(_ index: Int, at date: Date) -> SessionUsageDelta {
                let value = parsed.deltas[index]
                return SessionUsageDelta(date: date, tokens: value.tokens, model: "gpt-5.6", modelProvider: nil,
                    serviceTier: nil, eventIdentity: value.eventIdentity)
            }
            let context = try store.ensureProjectionContext(root: "retained", statistics: statistics, now: now)
            let oldContext = "previous-price-context"
            try store.execute("INSERT INTO projection_context SELECT ?,root_id,timezone_id,formula_version,1,created_at_ms FROM projection_context WHERE id=?",
                [.text(oldContext), .text(context)])
            let scan = try store.beginDiscovery(root: "retained", runtime: "codex", now: now)
            for source in ["history", "fork", "live"] {
                try store.registerSource(id: source, root: "retained", runtime: "codex", logicalID: source, locator: "/fixture/" + source, now: now)
                try store.recordMetadata(source: source, metadata: UsageSourceMetadata(model: "gpt-5.6", project: "fixture",
                    parentLogicalID: source == "fork" ? "history" : nil), now: now)
                let cp = try store.beginGeneration(source: source, identity: source, targetEnd: 1, initialState: "{}", now: now)
                let value = source == "live" ? delta(1, at: now.addingTimeInterval(-3600)) : delta(0, at: now.addingTimeInterval(-10 * 86400))
                let ready = try store.append(source: source, expected: cp, offset: 1, state: "{}",
                    facts: [UsageIndexFact(logicalKey: "0001", occurredAt: value.date, payload: .token(value))], now: now)
                try store.activate(source: source, expected: ready, verifiedIdentity: source, now: now)
                try store.observeSource(source: source, identity: source, targetEnd: 1, status: "readable", now: now)
                try store.execute("UPDATE source SET discovered_epoch=? WHERE id=?", [.integer(scan), .text(source)])
            }
            try store.finishDiscovery(scan: scan, complete: true, now: now)
            let cut = try store.scalar("SELECT max(id) FROM revision")!
            let token = try store.comparePrefix(child: "fork", parent: "history", kind: "token", revision: cut, cursor: UsagePrefixCursor())
            let inference = try store.comparePrefix(child: "fork", parent: "history", kind: "inference", revision: cut, cursor: UsagePrefixCursor())
            try store.recordDependency(child: "fork", expectedChild: store.checkpoint(source: "fork")!,
                childMetadataRevision: store.metadata(source: "fork", revision: cut)!.revision,
                parent: "history", expectedParent: store.checkpoint(source: "history")!,
                parentMetadataRevision: store.metadata(source: "history", revision: cut)!.revision,
                parentLogicalID: "history", tokenResult: token, inferenceResult: inference, now: now)
            let verifiedCut = try store.scalar("SELECT max(id) FROM revision")!
            for source in ["history", "fork", "live"] {
                var projection = try store.beginUsageProjection(context: oldContext, source: source, revision: verifiedCut, now: now)!
                while !projection.finished { projection = try store.stepUsageProjection(projection, statistics: statistics, now: now) }
            }
            let factsBefore = try store.scalar("SELECT count(*) FROM fact")!
            // A failed parser upgrade left a newer staged generation; it must not
            // hide the last activated history or turn a fork's inherited tokens into new usage.
            let staging = try store.beginGeneration(source: "history", identity: "restored", targetEnd: 2, initialState: "{}", now: now)
            try store.execute("UPDATE source_generation SET parser_version=4 WHERE valid_from IS NOT NULL")
            for source in ["history", "fork"] {
                try store.observeSource(source: source, identity: "", targetEnd: 0, status: "missing", now: now)
            }
            let materializer = try UsageIndexMaterializer(store: store, root: "retained", statistics: statistics)
            try materializer.enqueue("live")
            materializer.invalidateArchive()
            func awaitArchive(tokens: Int64, today: Int64, retained: Int) throws {
                for _ in 0..<4000 {
                    _ = try materializer.step()
                    if let value = try store.archivePresentation(context: context, statistics: statistics), value.complete,
                       value.local.lifetimeTokens == tokens, value.local.todayTokens == today,
                       value.retainedHistorySources == retained { return }
                    Thread.sleep(forTimeInterval: 0.002)
                }
                if let actual = try store.archivePresentation(context: context, statistics: statistics) {
                    print("history retention expected \(tokens)/\(today)/\(retained), actual \(actual.local.lifetimeTokens)/\(actual.local.todayTokens)/\(actual.retainedHistorySources), covered=\(actual.complete)")
                }
                throw UsageIndexError.cancelled
            }
            phase = "missing originals and price migration"
            try awaitArchive(tokens: 145, today: 45, retained: 2)
            try check(store.scalar("SELECT count(*) FROM fact") == factsBefore)
            try check(store.scalar("SELECT count(*) FROM source_generation WHERE source_id='history'") == 2)
            phase = "unterminated replacement retains the verified generation"
            try store.observeSource(source: "history", identity: "restored", targetEnd: 2, status: "incomplete", now: now)
            materializer.invalidateArchive()
            try awaitArchive(tokens: 145, today: 45, retained: 2)
            phase = "readable fork of a missing parent with abandoned staging"
            try store.registerSource(id: "new-fork", root: "retained", runtime: "codex", logicalID: "new-fork", locator: "/fixture/new-fork", now: now)
            try store.recordMetadata(source: "new-fork", metadata: UsageSourceMetadata(model: "gpt-5.6", project: "fixture", parentLogicalID: "history"), now: now)
            let forkStart = try store.beginGeneration(source: "new-fork", identity: "new-fork", targetEnd: 2, initialState: "{}", now: now)
            let inherited = delta(0, at: now.addingTimeInterval(-10 * 86400))
            let forkDelta = delta(2, at: now.addingTimeInterval(-120))
            let forkReady = try store.append(source: "new-fork", expected: forkStart, offset: 2, state: "{}",
                facts: [UsageIndexFact(logicalKey: "0001", occurredAt: inherited.date, payload: .token(inherited)),
                        UsageIndexFact(logicalKey: "0002", occurredAt: forkDelta.date, payload: .token(forkDelta))], now: now)
            try store.activate(source: "new-fork", expected: forkReady, verifiedIdentity: "new-fork", now: now)
            try store.observeSource(source: "new-fork", identity: "new-fork", targetEnd: 2, status: "readable", now: now)
            try materializer.enqueue("new-fork")
            try awaitArchive(tokens: 160, today: 60, retained: 2)
            phase = "live append while history is retained"
            let cp = try store.checkpoint(source: "live")!
            let extended = try store.observeAppend(source: "live", expected: cp, targetEnd: 2, verifiedIdentity: "live", now: now)
            let added = delta(2, at: now.addingTimeInterval(-60))
            _ = try store.append(source: "live", expected: extended, offset: 2, state: "{}",
                facts: [UsageIndexFact(logicalKey: "0002", occurredAt: added.date, payload: .token(added))], now: now)
            try store.observeSource(source: "live", identity: "live", targetEnd: 2, status: "readable", now: now)
            try materializer.enqueue("live")
            try awaitArchive(tokens: 175, today: 75, retained: 2)
            phase = "restored original replaces retained history"
            let old = delta(0, at: now.addingTimeInterval(-10 * 86400))
            let restored = try store.append(source: "history", expected: staging, offset: 2, state: "{}",
                facts: [UsageIndexFact(logicalKey: "0001", occurredAt: old.date, payload: .token(old)),
                        UsageIndexFact(logicalKey: "0002", occurredAt: old.date, payload: .token(delta(3, at: old.date)))], now: now)
            try store.activate(source: "history", expected: restored, verifiedIdentity: "restored", now: now)
            try store.observeSource(source: "history", identity: "restored", targetEnd: 2, status: "readable", now: now)
            try materializer.enqueue("history")
            try awaitArchive(tokens: 190, today: 75, retained: 1)
            phase = "missing-file retry budget"
            try store.enqueueSource("history", priority: 1, now: now)
            let job = try store.claimJob(now: now)!
            try store.finishJob(job, more: false, retryAt: now.addingTimeInterval(60), now: now)
            try store.enqueueDiscoveredSource("history", priority: 1, now: now.addingTimeInterval(30))
            try check(store.claimJob(now: now.addingTimeInterval(30)) == nil)
            try store.enqueueDiscoveredSource("history", priority: 1, now: now.addingTimeInterval(61))
            try check(store.claimJob(now: now.addingTimeInterval(61)) != nil)
            print("history retention: missing originals, staged upgrade, price migration, fork dedup, live append, source recovery and retry budget passed")
            return true
        } catch {
            print("history retention failed at \(phase): \(error)")
            return false
        }
    }
}
