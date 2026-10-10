import Foundation
import Darwin

enum MimoCodeRuntimeProviderSelfTest {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let nowMilliseconds: Int64 = 1_800_000_000_000

    static func run() -> Bool {
        var failures: [String] = []

        func runCase(_ name: String, _ body: () throws -> Void) {
            do {
                try body()
            } catch {
                failures.append("\(name): \(error.localizedDescription)")
            }
        }

        guard sqliteExecutableURL() != nil else {
            print("MimoCode provider self-test failed: sqlite3 not found")
            return false
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codexu-mimocode-provider-self-test-\(UUID().uuidString)", isDirectory: true)
        let previousHomeOverride = ProcessInfo.processInfo.environment["CODEXU_HOME_OVERRIDE"]
        setenv("CODEXU_HOME_OVERRIDE", root.path, 1)
        defer {
            if let previousHomeOverride {
                setenv("CODEXU_HOME_OVERRIDE", previousHomeOverride, 1)
            } else {
                unsetenv("CODEXU_HOME_OVERRIDE")
            }
            try? FileManager.default.removeItem(at: root)
        }

        runCase("database path") {
            try testDatabasePath(root: root.appendingPathComponent("path", isDirectory: true))
        }
        runCase("bounded process runner") {
            try testBoundedProcessRunner()
        }
        runCase("usage, cost, and root sessions") {
            try testUsageCostAndRootSessions(root: root.appendingPathComponent("usage", isDirectory: true))
        }
        runCase("period cost coverage") {
            try testPeriodCostCoverage(root: root.appendingPathComponent("period-cost", isDirectory: true))
        }
        runCase("task states and hierarchy") {
            try testTaskStatesAndHierarchy(root: root.appendingPathComponent("tasks", isDirectory: true))
        }
        runCase("malformed message JSON") {
            try testMalformedMessageJSON(root: root.appendingPathComponent("bad-json", isDirectory: true))
        }
        runCase("optional schema capability") {
            try testOptionalSchemaCapability(root: root.appendingPathComponent("schema", isDirectory: true))
        }
        runCase("runtime scope collection") {
            try testRuntimeScopeCollection()
        }

        if failures.isEmpty {
            print("MimoCode provider self-test passed")
            return true
        }

        failures.forEach { print("MimoCode provider self-test failed: \($0)") }
        return false
    }

    private static func testDatabasePath(root: URL) throws {
        let missingHome = root.appendingPathComponent("missing", isDirectory: true)
        let unavailable = MimoCodeRuntimeProvider().loadSnapshot(context: context(homeDirectory: missingHome))
        try expect(unavailable.status == .unavailable, "missing canonical database should be unavailable")
        try expect(unavailable.snapshot.local == nil, "missing canonical database must not fabricate local usage")
        try expect(
            unavailable.snapshot.messages.contains { $0.contains("mimocode.db") },
            "missing canonical database should report its expected path"
        )

        let canonicalHome = root.appendingPathComponent("canonical", isDirectory: true)
        let database = canonicalDatabaseURL(homeDirectory: canonicalHome)
        try createDatabase(at: database, sql: minimalUsageFixtureSQL(sessionID: "path-root", totalTokens: 321))
        let available = MimoCodeRuntimeProvider().loadSnapshot(context: context(homeDirectory: canonicalHome))
        try expect(available.status == .localOnly, "canonical database path should be detected")
        try expect(available.snapshot.local?.lifetimeTokens == 321, "canonical database should feed local usage")

        let applicationSupportHome = root.appendingPathComponent("application-support", isDirectory: true)
        let applicationSupportDatabase = applicationSupportHome
            .appendingPathComponent("Library/Application Support/mimocode/mimocode.db", isDirectory: false)
        try createDatabase(
            at: applicationSupportDatabase,
            sql: minimalUsageFixtureSQL(sessionID: "application-support-root", totalTokens: 654)
        )
        let applicationSupport = MimoCodeRuntimeProvider().loadSnapshot(
            context: context(homeDirectory: applicationSupportHome)
        )
        try expect(applicationSupport.status == .localOnly, "Application Support database candidate should be detected")
        try expect(
            applicationSupport.snapshot.local?.lifetimeTokens == 654,
            "Application Support candidate should feed local usage"
        )

        let explicitHome = root.appendingPathComponent("explicit", isDirectory: true)
        let explicitDatabase = root.appendingPathComponent("explicit-db/mimocode.db")
        try createDatabase(
            at: explicitDatabase,
            sql: minimalUsageFixtureSQL(sessionID: "explicit-root", totalTokens: 777)
        )
        let previousOverride = ProcessInfo.processInfo.environment["CODEXU_HOME_OVERRIDE"]
        let previousDatabase = ProcessInfo.processInfo.environment["MIMOCODE_DB"]
        let previousMimoHome = ProcessInfo.processInfo.environment["MIMOCODE_HOME"]
        let previousXDGDataHome = ProcessInfo.processInfo.environment["XDG_DATA_HOME"]
        unsetenv("CODEXU_HOME_OVERRIDE")
        unsetenv("MIMOCODE_HOME")
        unsetenv("XDG_DATA_HOME")
        setenv("MIMOCODE_DB", explicitDatabase.path, 1)
        defer {
            if let previousOverride { setenv("CODEXU_HOME_OVERRIDE", previousOverride, 1) }
            else { unsetenv("CODEXU_HOME_OVERRIDE") }
            if let previousDatabase { setenv("MIMOCODE_DB", previousDatabase, 1) }
            else { unsetenv("MIMOCODE_DB") }
            if let previousMimoHome { setenv("MIMOCODE_HOME", previousMimoHome, 1) }
            else { unsetenv("MIMOCODE_HOME") }
            if let previousXDGDataHome { setenv("XDG_DATA_HOME", previousXDGDataHome, 1) }
            else { unsetenv("XDG_DATA_HOME") }
        }
        let explicit = MimoCodeRuntimeProvider().loadSnapshot(context: context(homeDirectory: explicitHome))
        try expect(explicit.snapshot.local?.lifetimeTokens == 777, "MIMOCODE_DB should take priority")

        unsetenv("MIMOCODE_DB")
        let cliHome = root.appendingPathComponent("cli", isDirectory: true)
        let cliDatabase = root.appendingPathComponent("cli-db/mimocode.db")
        try createDatabase(
            at: cliDatabase,
            sql: minimalUsageFixtureSQL(sessionID: "cli-root", totalTokens: 888)
        )
        let cli = cliHome.appendingPathComponent(".mimocode/bin/mimo")
        try FileManager.default.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
        let escapedCLIPath = cliDatabase.path.replacingOccurrences(of: "'", with: "'\\''")
        try "#!/bin/sh\nprintf '%s\\n' '\(escapedCLIPath)'\n"
            .write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        let fromCLI = MimoCodeRuntimeProvider().loadSnapshot(context: context(homeDirectory: cliHome))
        try expect(fromCLI.snapshot.local?.lifetimeTokens == 888, "mimo db path should locate a custom database")
    }

    private static func testBoundedProcessRunner() throws {
        let complete = try unwrap(
            MimoCodeProcessRunner.run(
                executable: URL(fileURLWithPath: "/usr/bin/seq"),
                arguments: ["1", "10000"],
                maximumOutputBytes: 256 * 1_024,
                timeout: 2
            ),
            "process runner should launch a bounded command"
        )
        try expect(!complete.timedOut, "finite process output should drain before timeout")
        try expect(complete.terminationStatus == 0, "finite process should exit successfully")
        try expect(!complete.outputExceededLimit, "finite fixture output should remain within its cap")
        try expect(
            String(decoding: complete.output, as: UTF8.self).hasSuffix("10000\n"),
            "process runner should retain the final stdout chunk"
        )

        let startedAt = Date()
        let timedOut = try unwrap(
            MimoCodeProcessRunner.run(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["5"],
                maximumOutputBytes: 1_024,
                timeout: 0.1
            ),
            "process runner should launch timeout fixture"
        )
        try expect(timedOut.timedOut, "long-running process should report its wall timeout")
        try expect(Date().timeIntervalSince(startedAt) < 3, "process timeout and reader shutdown must remain bounded")
    }

    private static func testUsageCostAndRootSessions(root: URL) throws {
        let skillDirectory = root.appendingPathComponent("fixture-skill", isDirectory: true)
        try FileManager.default.createDirectory(at: skillDirectory, withIntermediateDirectories: true)
        try "# Fixture Skill\n\nUse the fixture safely."
            .write(to: skillDirectory.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

        let database = canonicalDatabaseURL(homeDirectory: root)
        try createDatabase(at: database, sql: usageFixtureSQL(skillDirectory: skillDirectory.path))

        let runtime = MimoCodeRuntimeProvider().loadSnapshot(context: context(homeDirectory: root))
        let local = try unwrap(runtime.snapshot.local, "usage fixture should produce local usage")
        try expect(runtime.status == .localOnly, "valid fixture should be local-only")
        try expect(runtime.snapshot.account?.emailPresent == true, "active fixture account should expose email presence")
        let loadContext = context(homeDirectory: root)
        let provider = MimoCodeRuntimeProvider()
        let quotaSlice = provider.loadQuotaSnapshot(context: loadContext)
        try expect(!quotaSlice.snapshot.quotaReadSucceeded && quotaSlice.snapshot.local == nil
            && quotaSlice.snapshot.taskBoard == nil, "Mimo quota slice must not parse history or tasks")
        let localSlice = provider.loadLocalSnapshot(context: loadContext)
        try expect(localSlice.snapshot.local == local && localSlice.snapshot.taskBoard == nil,
            "Mimo local slice must retain every detail independently of tasks")

        let loaders = HomeLoaders(restore: { _ in nil }, quota: { scope, context in
            scope == .mimoCode ? provider.loadQuotaSnapshot(context: context) : nil
        }, tasks: { scope, context in
            scope == .mimoCode ? provider.loadTaskBoard(context: context) : nil
        }, local: { scope, context in
            scope == .mimoCode ? provider.loadLocalSnapshot(context: context) : nil
        }, leadership: { _ in .empty }, save: { _, _ in }, usesHistoryIndex: true)
        let coordinator = UsageRefreshCoordinator(loaders: loaders, foregroundDeadline: 0.5, historyDelay: 0.01)
        var latest: HomePresentation?
        coordinator.onChange = { latest = $0 }
        coordinator.start(context: loadContext)
        defer { coordinator.stop() }
        let deadline = Date().addingTimeInterval(5)
        while latest?.sectionStatus(scope: .mimoCode, kind: .local).hasDetails != true && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        try expect(latest?.snapshot.runtime(for: .mimoCode)?.snapshot.local == local,
            "indexed home must still publish Mimo token totals and all local details")
        try expect(latest?.sectionStatus(scope: .mimoCode, kind: .local).hasDetails == true,
            "Mimo trends/models/inference/projects/skills must pass the history-details gate")
        coordinator.acceptHistoryFailure(.diskFull)
        try expect(latest?.sectionStatus(scope: .mimoCode, kind: .local).historyError == nil,
            "Codex/Claude index failure must not mark Mimo's direct data as failed")
        try expect(
            local.lifetimeTokens == 3_500,
            "native root, child, and imported-session continuation events should count (got \(local.lifetimeTokens))"
        )
        try expect(local.todayTokens == 3_500, "native continuation usage should count today")
        try expect(local.threadCount == 2, "thread count should include roots with native MiMo activity only")
        try expect(
            Set(local.recentThreads.map(\.id)) == ["session-root", "session-import-claude"],
            "recent threads should exclude child and imported-only sessions while keeping native continuations"
        )

        let project = try unwrap(local.projectBoard?.allProjects.first, "fixture project should be available")
        try expect(project.tokens == 3_000, "root project tokens should include root and child usage")
        try expect(project.threadCount == 1, "project thread count should include root sessions only")

        let models = local.modelUsage.lifetime
        let mimo = try unwrap(models.first { $0.model == "mimo-v2.5" }, "Mimo model usage should be parsed")
        try expect(mimo.currency == .cny, "Mimo model cost should use CNY")
        try expect(mimo.tokens == 1_000, "Mimo model token total should be preserved")
        try expect(
            approximatelyEqual(mimo.estimatedCostUSD, 0.00425),
            "Mimo reference cost should include input, cache, output, and reasoning tokens"
        )

        let openAI = try unwrap(models.first { $0.model == "gpt-5.4" }, "OpenAI model usage should be parsed")
        try expect(openAI.currency == .usd, "OpenAI model cost should use USD")
        try expect(openAI.tokens == 2_000, "child-session model token total should be preserved")
        try expect(approximatelyEqual(openAI.estimatedCostUSD, 0.42), "recorded message cost should override reference pricing")
        try expect(
            approximatelyEqual(local.detailedUsage?.lifetime.estimatedCostUSD, 0),
            "partial upstream cost coverage must not expose a partial aggregate"
        )
        try expect(
            local.detailedUsage?.resolvedCostAvailability.lifetime == false,
            "partial lifetime cost coverage should be marked unavailable"
        )
        try expect(
            local.usageTrend?.costAvailable == false,
            "mixed recorded and reference costs should disable aggregate cost mode"
        )
        try expect(project.estimatedCostUSD == nil, "a partially covered project must not expose a partial cost")
        try expect(local.projectBoard?.allProjects.count == 2, "native continuation usage should retain its project")
        try expect(
            !local.recentThreads.contains { $0.id == "session-import-external" },
            "an imported-only session should not create a recent thread"
        )
        let taskItems = runtime.snapshot.taskBoard?.columns.flatMap(\.items) ?? []
        try expect(
            taskItems.contains { $0.title == "Imported external task" }
                && taskItems.contains { $0.title == "Imported Claude task" },
            "native task records must not be discarded solely because their session originated from an import"
        )

        let skill = try unwrap(local.skillUsages.first { $0.name == "fixture-skill" }, "Skill event should be parsed")
        try expect(
            skill.path == skillDirectory.appendingPathComponent("SKILL.md").path,
            "Skill directory should resolve to its SKILL.md"
        )
        try expect((skill.staticTokenEstimate ?? 0) > 0, "readable Skill file should receive a static token estimate")

        let inference = try unwrap(
            local.inferencePerformance?.today,
            "Mimo messages should produce inference performance with or without an explicit effort"
        )
        let inferenceGroup = try unwrap(
            inference.groups.first { $0.model == "mimo-v2.5" && $0.effort == "high" },
            "Mimo inference performance should group by model and inference effort"
        )
        try expect(inference.totalCallCount == 3, "messages without inference effort must remain visible")
        try expect(
            inference.groups.contains { $0.model == "gpt-5.4" && $0.effort == modelInferenceUnspecifiedEffort },
            "missing inference effort should use the unspecified group"
        )
        try expect(
            inference.groups.contains { $0.model == "claude-sonnet" && $0.effort == modelInferenceUnspecifiedEffort },
            "native continuation calls without inference effort should remain visible"
        )
        try expect(approximatelyEqual(inferenceGroup.p50DurationSeconds, 10), "Mimo duration should use message creation to completion")
        try expect(approximatelyEqual(inferenceGroup.effectiveOutputTokensPerSecond, 40), "Mimo throughput should use output tokens over duration")
    }

    private static func testPeriodCostCoverage(root: URL) throws {
        let database = canonicalDatabaseURL(homeDirectory: root)
        try createDatabase(at: database, sql: periodCostFixtureSQL())
        let runtime = MimoCodeRuntimeProvider().loadSnapshot(context: context(homeDirectory: root))
        let local = try unwrap(runtime.snapshot.local, "period-cost fixture should produce local usage")
        let detailed = try unwrap(local.detailedUsage, "period-cost fixture should produce detailed usage")

        try expect(detailed.today.tokens.visibleTotalTokens == 200, "today should include only the recent event")
        try expect(detailed.resolvedCostAvailability.today, "today's complete recorded cost should remain available")
        try expect(approximatelyEqual(detailed.today.estimatedCostUSD, 0.25), "today should retain its recorded cost")
        try expect(
            !detailed.resolvedCostAvailability.lifetime,
            "an ambiguous upstream zero should invalidate only the period that contains it"
        )
        try expect(
            approximatelyEqual(detailed.lifetime.estimatedCostUSD, 0),
            "incomplete lifetime cost must remain hidden instead of exposing a partial value"
        )
        try expect(
            local.usageTrend?.costAvailable == true,
            "a missing event outside the retained trend window must not disable recent trend costs"
        )
    }

    private static func testTaskStatesAndHierarchy(root: URL) throws {
        let projectRoot = root.appendingPathComponent("scheduled-project", isDirectory: true)
        try writeScheduledTasksFixture(projectRoot: projectRoot)
        let database = canonicalDatabaseURL(homeDirectory: root)
        try createDatabase(at: database, sql: taskFixtureSQL(projectRoot: projectRoot.path))
        let board = try unwrap(
            MimoCodeRuntimeProvider().loadTaskBoard(context: context(homeDirectory: root)),
            "task fixture should produce a board"
        )
        let allItems = board.columns.flatMap(\.items)
        let explicitItems = allItems.filter { $0.sourceKind == .mimoTask && $0.stateBasis == .explicit }
        let scheduledConfigItems = allItems.filter { $0.stateBasis == .scheduleConfig }
        let fallbackItems = allItems.filter { $0.sourceKind == .mimoSession }

        try expect(explicitItems.count == 7, "today's tasks and cross-day nonterminal tasks should be displayed")
        try expect(
            !explicitItems.contains { $0.rawStatus == "child_error" },
            "child tasks should not appear as top-level cards"
        )
        try expect(explicitItems.allSatisfy { $0.tokens == nil }, "explicit tasks must not inherit whole-session tokens")

        try expect(
            explicitItems.first { $0.rawStatus == "in_progress" }?.displayState == .running,
            "in-progress task should be running"
        )
        try expect(
            explicitItems.first { $0.rawStatus == "failed" }?.displayState == .failed,
            "failed task should retain its explicit failure"
        )
        try expect(
            explicitItems.first { $0.rawStatus == "blocked" }?.runtimeState == .waitingInput,
            "blocked task should map to waiting input"
        )
        try expect(
            explicitItems.first { $0.rawStatus == "scheduled" }?.kind == .scheduled,
            "scheduled task should remain visible in the scheduled column"
        )
        try expect(
            explicitItems.first { $0.rawStatus == "completed" }?.runtimeState == .completed,
            "completed task should retain its completed state"
        )
        try expect(
            explicitItems.contains { $0.title == "Cross-day open task" },
            "an open task from a previous day should remain visible"
        )
        try expect(
            explicitItems.first { $0.title == "Cross-day blocked task" }?.runtimeState == .waitingInput,
            "a blocked task from a previous day should remain visible and waiting for input"
        )
        try expect(
            !allItems.contains { $0.title == "Old completed task" },
            "a completed task from a previous day should not remain on today's board"
        )

        try expect(scheduledConfigItems.count == 2, "valid cron and loop schedules should be displayed")
        let cronItem = try unwrap(
            scheduledConfigItems.first { $0.rawStatus == "cron" },
            "valid cron schedule should enter the scheduled column"
        )
        let loopItem = try unwrap(
            scheduledConfigItems.first { $0.rawStatus == "loop" },
            "valid loop schedule should enter the scheduled column"
        )
        try expect(cronItem.kind == .scheduled, "cron schedule should use the scheduled column")
        try expect(loopItem.kind == .scheduled, "loop schedule should use the scheduled column")
        try expect(cronItem.nextRunAt != nil, "cron schedule should expose its next run")
        try expect(loopItem.nextRunAt != nil, "loop schedule should expose its next run")
        try expect(
            cronItem.nextRunAt.map { $0 >= now.addingTimeInterval(60 * 60) && $0 <= now.addingTimeInterval(90 * 60) } == true,
            "daily cron should use the official UTC base time and bounded recurring jitter"
        )
        try expect(
            loopItem.nextRunAt.map { $0 >= now.addingTimeInterval(15 * 60 - 15) && $0 <= now.addingTimeInterval(15 * 60) } == true,
            "every-N-minute cron should use the official cache-cliff lead window"
        )
        try expect(
            !allItems.contains { $0.id.contains("invalid-cron") },
            "invalid cron schedules should be ignored"
        )
        try expect(
            !allItems.contains { $0.id.contains("missing-created-at") },
            "schedules without the required createdAt anchor should be ignored"
        )
        try expect(scheduledConfigItems.allSatisfy { $0.tokens == nil }, "schedule cards should not fabricate tokens")

        let promptSentinels = ["MIMO_CRON_PROMPT_SENTINEL", "MIMO_LOOP_PROMPT_SENTINEL"]
        for item in scheduledConfigItems {
            let serializedFields = [item.id, item.code, item.title, item.detail, item.chip, item.rawStatus ?? ""]
            try expect(
                serializedFields.allSatisfy { field in
                    promptSentinels.allSatisfy { !field.contains($0) }
                },
                "schedule card fields must not expose prompt content"
            )
        }

        try expect(fallbackItems.count == 1, "session fallback should include root sessions only")
        try expect(fallbackItems.first?.title == "Fallback root", "root fallback session should remain visible")
        try expect(!allItems.contains { $0.title == "Fallback child" }, "child fallback session should be hidden")
    }

    private static func testMalformedMessageJSON(root: URL) throws {
        let database = canonicalDatabaseURL(homeDirectory: root)
        try createDatabase(at: database, sql: malformedJSONFixtureSQL())
        let runtime = MimoCodeRuntimeProvider().loadSnapshot(context: context(homeDirectory: root))

        try expect(runtime.status == .localOnly, "one malformed JSON row should not erase valid usage")
        try expect(
            runtime.snapshot.local?.lifetimeTokens == 544,
            "valid rows should survive malformed JSON and total-less rows should use token components"
        )
        try expect(
            !runtime.snapshot.messages.contains { $0.contains("未找到 MimoCode token") },
            "malformed JSON should not be misreported as no token events"
        )
    }

    private static func testOptionalSchemaCapability(root: URL) throws {
        let database = canonicalDatabaseURL(homeDirectory: root)
        try createDatabase(at: database, sql: minimalUsageFixtureSQL(sessionID: "schema-root", totalTokens: 555))
        let runtime = MimoCodeRuntimeProvider().loadSnapshot(context: context(homeDirectory: root))

        try expect(runtime.status == .localOnly, "missing optional account/part/task tables should not erase usage")
        try expect(runtime.snapshot.local?.lifetimeTokens == 555, "required message/session schema should still load")
        try expect(runtime.snapshot.local?.toolUsages.isEmpty == true, "missing part table should yield no tools")
        try expect(runtime.snapshot.local?.skillUsages.isEmpty == true, "missing part table should yield no Skills")
    }

    private static func testRuntimeScopeCollection() throws {
        let codexCounter = MimoSelfTestProviderCounter()
        let mimoCounter = MimoSelfTestProviderCounter()
        let reader = MultiRuntimeUsageReader(registry: RuntimeProviderRegistry(providers: [
            MimoSelfTestCountingProvider(scope: .codex, counter: codexCounter),
            MimoSelfTestCountingProvider(scope: .mimoCode, counter: mimoCounter)
        ]))

        _ = reader.load(scopes: [.codex])
        try expect(codexCounter.count == 1, "enabled Codex provider should be collected")
        try expect(mimoCounter.count == 0, "hidden MimoCode provider must not be collected")

        _ = reader.load(scopes: [.mimoCode])
        try expect(codexCounter.count == 1, "hidden Codex provider must not be collected")
        try expect(mimoCounter.count == 1, "enabled MimoCode provider should be collected")
    }

    private static func usageFixtureSQL(skillDirectory: String) -> String {
        let rootMessage = tokenMessageJSON(
            total: 1_000,
            input: 500,
            cached: 100,
            output: 300,
            reasoning: 100,
            model: "mimo-v2.5",
            provider: "MimoCode",
            completedAt: nowMilliseconds - 50_000,
            inferenceEffort: "high"
        )
        let childMessage = tokenMessageJSON(
            total: 2_000,
            input: 1_200,
            cached: 200,
            output: 600,
            model: "gpt-5.4",
            provider: "OpenAI",
            completedAt: nowMilliseconds - 35_000,
            recordedCost: 0.42
        )
        let importedExternalMessage = tokenMessageJSON(
            total: 4_000,
            input: 3_000,
            cached: 200,
            output: 800,
            model: "mimo-v2.5",
            provider: "MimoCode",
            completedAt: nowMilliseconds - 25_000
        )
        let importedClaudeMessage = tokenMessageJSON(
            total: 5_000,
            input: 3_800,
            cached: 200,
            output: 1_000,
            model: "claude-sonnet",
            provider: "Anthropic",
            completedAt: nowMilliseconds - 15_000,
            recordedCost: 0.75
        )
        let nativeClaudeContinuation = tokenMessageJSON(
            total: 500,
            input: 300,
            cached: 50,
            output: 150,
            model: "claude-sonnet",
            provider: "Anthropic",
            completedAt: nowMilliseconds - 8_000,
            recordedCost: 0.10
        )
        let skillPart = """
        {"type":"tool","tool":"skill","state":{"input":{"name":"fixture-skill"},"metadata":{"dir":\(jsonString(skillDirectory))}}}
        """
        return commonSchemaSQL(includeAccount: true, includePart: true, includeTask: true) + """
        INSERT INTO account(id, email, time_updated) VALUES ('account-1', 'fixture@example.com', \(nowMilliseconds));
        INSERT INTO account_state(active_account_id) VALUES ('account-1');
        INSERT INTO project(id, worktree) VALUES ('project-1', '/tmp/fixture-project');
        INSERT INTO project(id, worktree) VALUES ('project-import-external', '/tmp/imported-external-project');
        INSERT INTO project(id, worktree) VALUES ('project-import-claude', '/tmp/imported-claude-project');
        INSERT INTO session(id, project_id, parent_id, title, directory, time_updated, time_archived)
          VALUES ('session-root', 'project-1', NULL, 'Root session', '/tmp/fixture-project', \(nowMilliseconds - 30_000), NULL);
        INSERT INTO session(id, project_id, parent_id, title, directory, time_updated, time_archived)
          VALUES ('session-child', 'project-1', 'session-root', 'Child session', '/tmp/fixture-project', \(nowMilliseconds - 20_000), NULL);
        INSERT INTO session(id, project_id, parent_id, title, directory, time_updated, time_archived)
          VALUES ('session-import-external', 'project-import-external', NULL, 'Imported external', '/tmp/imported-external-project', \(nowMilliseconds - 10_000), NULL);
        INSERT INTO session(id, project_id, parent_id, title, directory, time_updated, time_archived)
          VALUES ('session-import-claude', 'project-import-claude', NULL, 'Imported Claude', '/tmp/imported-claude-project', \(nowMilliseconds - 5_000), NULL);
        INSERT INTO message(id, session_id, time_created, data)
          VALUES ('message-root', 'session-root', \(nowMilliseconds - 60_000), \(sqlString(rootMessage)));
        INSERT INTO message(id, session_id, time_created, data)
          VALUES ('message-child', 'session-child', \(nowMilliseconds - 45_000), \(sqlString(childMessage)));
        INSERT INTO message(id, session_id, time_created, data)
          VALUES ('message-import-external', 'session-import-external', \(nowMilliseconds - 30_000), \(sqlString(importedExternalMessage)));
        INSERT INTO message(id, session_id, time_created, data)
          VALUES ('message-import-claude', 'session-import-claude', \(nowMilliseconds - 20_000), \(sqlString(importedClaudeMessage)));
        INSERT INTO message(id, session_id, time_created, data)
          VALUES ('message-native-claude', 'session-import-claude', \(nowMilliseconds - 9_000), \(sqlString(nativeClaudeContinuation)));
        INSERT INTO part(id, message_id, session_id, time_created, data)
          VALUES ('part-skill', 'message-root', 'session-root', \(nowMilliseconds - 40_000), \(sqlString(skillPart)));
        CREATE TABLE external_import(session_id TEXT PRIMARY KEY, message_ids TEXT);
        CREATE TABLE claude_import(session_id TEXT PRIMARY KEY, message_ids TEXT);
        INSERT INTO external_import(session_id, message_ids)
          VALUES ('session-import-external', '["message-import-external"]');
        INSERT INTO claude_import(session_id, message_ids)
          VALUES ('session-import-claude', '["message-import-claude"]');
        INSERT INTO task(id, session_id, parent_task_id, status, summary, last_event_at)
          VALUES ('task-import-external', 'session-import-external', NULL, 'open', 'Imported external task', \(nowMilliseconds - 10_000));
        INSERT INTO task(id, session_id, parent_task_id, status, summary, last_event_at)
          VALUES ('task-import-claude', 'session-import-claude', NULL, 'blocked', 'Imported Claude task', \(nowMilliseconds - 5_000));
        """
    }

    private static func periodCostFixtureSQL() -> String {
        let historicalTimestamp = nowMilliseconds - 400 * 86_400_000
        let historicalMessage = tokenMessageJSON(
            total: 100,
            input: 70,
            cached: 0,
            output: 30,
            model: "gpt-5.4",
            provider: "OpenAI",
            completedAt: historicalTimestamp + 1_000,
            recordedCost: 0
        )
        let currentMessage = tokenMessageJSON(
            total: 200,
            input: 140,
            cached: 10,
            output: 50,
            model: "gpt-5.4",
            provider: "OpenAI",
            completedAt: nowMilliseconds - 10_000,
            recordedCost: 0.25
        )
        return commonSchemaSQL(includeAccount: false, includePart: false, includeTask: false) + """
        INSERT INTO project(id, worktree) VALUES ('project-period-cost', '/tmp/period-cost-project');
        INSERT INTO session(id, project_id, parent_id, title, directory, time_updated, time_archived)
          VALUES ('session-period-cost', 'project-period-cost', NULL, 'Period cost', '/tmp/period-cost-project', \(nowMilliseconds - 5_000), NULL);
        INSERT INTO message(id, session_id, time_created, data)
          VALUES ('message-historical', 'session-period-cost', \(historicalTimestamp), \(sqlString(historicalMessage)));
        INSERT INTO message(id, session_id, time_created, data)
          VALUES ('message-current', 'session-period-cost', \(nowMilliseconds - 20_000), \(sqlString(currentMessage)));
        """
    }

    private static func taskFixtureSQL(projectRoot: String) -> String {
        let projectRootSQL = sqlString(projectRoot)
        let sessionRows: [(String, String?, String, Int64)] = [
            ("session-running", nil, "Running", nowMilliseconds - 60_000),
            ("session-failed", nil, "Failed", nowMilliseconds - 120_000),
            ("session-blocked", nil, "Blocked", nowMilliseconds - 180_000),
            ("session-scheduled", nil, "Scheduled", nowMilliseconds - 240_000),
            ("session-completed", nil, "Completed", nowMilliseconds - 300_000),
            ("session-fallback-root", nil, "Fallback root", nowMilliseconds - 3 * 60 * 60 * 1_000),
            ("session-fallback-child", "session-fallback-root", "Fallback child", nowMilliseconds - 30_000),
            ("session-cross-day-open", nil, "Cross-day open", nowMilliseconds - 2 * 86_400_000),
            ("session-cross-day-blocked", nil, "Cross-day blocked", nowMilliseconds - 2 * 86_400_000),
            ("session-old-completed", nil, "Old completed", nowMilliseconds - 2 * 86_400_000)
        ]
        let sessions = sessionRows.map { id, parentID, title, updatedAt in
            """
            INSERT INTO session(id, project_id, parent_id, title, directory, time_updated, time_archived)
              VALUES (\(sqlString(id)), 'project-1', \(parentID.map(sqlString) ?? "NULL"), \(sqlString(title)), \(projectRootSQL), \(updatedAt), NULL);
            """
        }.joined(separator: "\n")
        let message = tokenMessageJSON(
            total: 100,
            input: 70,
            cached: 10,
            output: 20,
            model: "mimo-v2.5",
            provider: "MimoCode",
            completedAt: nowMilliseconds - 10_000
        )
        let messages = sessionRows.prefix(5).enumerated().map { index, session in
            """
            INSERT INTO message(id, session_id, time_created, data)
              VALUES ('task-message-\(index)', \(sqlString(session.0)), \(nowMilliseconds - Int64((index + 1) * 20_000)), \(sqlString(message)));
            """
        }.joined(separator: "\n")

        return commonSchemaSQL(includeAccount: false, includePart: false, includeTask: true) + """
        INSERT INTO project(id, worktree) VALUES ('project-1', \(projectRootSQL));
        \(sessions)
        \(messages)
        INSERT INTO task(id, session_id, parent_task_id, status, summary, last_event_at)
          VALUES ('task-running', 'session-running', NULL, 'in_progress', 'Running task', \(nowMilliseconds - 50_000));
        INSERT INTO task(id, session_id, parent_task_id, status, summary, last_event_at)
          VALUES ('task-child', 'session-running', 'task-running', 'child_error', 'Child task', \(nowMilliseconds - 40_000));
        INSERT INTO task(id, session_id, parent_task_id, status, summary, last_event_at)
          VALUES ('task-failed', 'session-failed', NULL, 'failed', 'Failed task', \(nowMilliseconds - 100_000));
        INSERT INTO task(id, session_id, parent_task_id, status, summary, last_event_at)
          VALUES ('task-blocked', 'session-blocked', NULL, 'blocked', 'Blocked task', \(nowMilliseconds - 150_000));
        INSERT INTO task(id, session_id, parent_task_id, status, summary, last_event_at)
          VALUES ('task-scheduled', 'session-scheduled', NULL, 'scheduled', 'Scheduled task', \(nowMilliseconds - 200_000));
        INSERT INTO task(id, session_id, parent_task_id, status, summary, last_event_at)
          VALUES ('task-completed', 'session-completed', NULL, 'completed', 'Completed task', \(nowMilliseconds - 250_000));
        INSERT INTO task(id, session_id, parent_task_id, status, summary, last_event_at)
          VALUES ('task-cross-day-open', 'session-cross-day-open', NULL, 'open', 'Cross-day open task', \(nowMilliseconds - 2 * 86_400_000));
        INSERT INTO task(id, session_id, parent_task_id, status, summary, last_event_at)
          VALUES ('task-cross-day-blocked', 'session-cross-day-blocked', NULL, 'blocked', 'Cross-day blocked task', \(nowMilliseconds - 2 * 86_400_000));
        INSERT INTO task(id, session_id, parent_task_id, status, summary, last_event_at)
          VALUES ('task-old-completed', 'session-old-completed', NULL, 'completed', 'Old completed task', \(nowMilliseconds - 2 * 86_400_000));
        """
    }

    private static func writeScheduledTasksFixture(projectRoot: URL) throws {
        let directory = projectRoot.appendingPathComponent(".mimocode", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let object: [String: Any] = [
            "tasks": [
                [
                    "id": "cron-daily",
                    "kind": "cron",
                    "cron": "0 9 * * *",
                    "prompt": "MIMO_CRON_PROMPT_SENTINEL",
                    "recurring": true,
                    "createdAt": nowMilliseconds - 86_400_000,
                    "lastFiredAt": nowMilliseconds
                ],
                [
                    "id": "loop-quarter-hour",
                    "kind": "loop",
                    "cron": "*/15 * * * *",
                    "prompt": "MIMO_LOOP_PROMPT_SENTINEL",
                    "recurring": true,
                    "createdAt": nowMilliseconds - 60_000,
                    "lastFiredAt": nowMilliseconds
                ],
                [
                    "id": "invalid-cron",
                    "kind": "cron",
                    "cron": "61 * * * *",
                    "prompt": "MIMO_INVALID_PROMPT_SENTINEL",
                    "recurring": true,
                    "createdAt": nowMilliseconds - 60_000
                ],
                [
                    "id": "missing-created-at",
                    "kind": "cron",
                    "cron": "0 10 * * *",
                    "prompt": "MIMO_MISSING_CREATED_AT_SENTINEL",
                    "recurring": true
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try data.write(to: directory.appendingPathComponent("scheduled_tasks.json"), options: .atomic)
    }

    private static func malformedJSONFixtureSQL() -> String {
        let validMessage = tokenMessageJSON(
            total: 444,
            input: 300,
            cached: 44,
            output: 100,
            model: "mimo-v2.5",
            provider: "MimoCode",
            completedAt: nowMilliseconds - 20_000
        )
        let componentOnlyMessage = """
        {"role":"assistant","tokens":{"input":50,"output":30,"reasoning":10,"cache":{"read":10}},"modelID":"mimo-v2.5","providerID":"MimoCode","time":{"completed":\(nowMilliseconds - 15_000)}}
        """
        return commonSchemaSQL(includeAccount: false, includePart: true, includeTask: true) + """
        INSERT INTO project(id, worktree) VALUES ('project-1', '/tmp/json-project');
        INSERT INTO session(id, project_id, parent_id, title, directory, time_updated, time_archived)
          VALUES ('json-root', 'project-1', NULL, 'JSON root', '/tmp/json-project', \(nowMilliseconds - 10_000), NULL);
        INSERT INTO message(id, session_id, time_created, data)
          VALUES ('message-valid', 'json-root', \(nowMilliseconds - 30_000), \(sqlString(validMessage)));
        INSERT INTO message(id, session_id, time_created, data)
          VALUES ('message-invalid', 'json-root', \(nowMilliseconds - 25_000), '{bad-json');
        INSERT INTO message(id, session_id, time_created, data)
          VALUES ('message-components', 'json-root', \(nowMilliseconds - 18_000), \(sqlString(componentOnlyMessage)));
        """
    }

    private static func minimalUsageFixtureSQL(sessionID: String, totalTokens: Int64) -> String {
        let message = tokenMessageJSON(
            total: totalTokens,
            input: totalTokens - 100,
            cached: 0,
            output: 100,
            model: "mimo-v2.5",
            provider: "MimoCode",
            completedAt: nowMilliseconds - 20_000
        )
        return commonSchemaSQL(includeAccount: false, includePart: false, includeTask: false) + """
        INSERT INTO project(id, worktree) VALUES ('project-1', '/tmp/minimal-project');
        INSERT INTO session(id, project_id, parent_id, title, directory, time_updated, time_archived)
          VALUES (\(sqlString(sessionID)), 'project-1', NULL, 'Minimal root', '/tmp/minimal-project', \(nowMilliseconds - 10_000), NULL);
        INSERT INTO message(id, session_id, time_created, data)
          VALUES ('message-1', \(sqlString(sessionID)), \(nowMilliseconds - 30_000), \(sqlString(message)));
        """
    }

    private static func commonSchemaSQL(
        includeAccount: Bool,
        includePart: Bool,
        includeTask: Bool
    ) -> String {
        var statements = """
        PRAGMA busy_timeout = 1000;
        CREATE TABLE project(id TEXT PRIMARY KEY, worktree TEXT NOT NULL);
        CREATE TABLE session(
          id TEXT PRIMARY KEY,
          project_id TEXT NOT NULL,
          parent_id TEXT,
          title TEXT NOT NULL,
          directory TEXT NOT NULL,
          time_updated INTEGER NOT NULL,
          time_archived INTEGER
        );
        CREATE TABLE message(
          id TEXT PRIMARY KEY,
          session_id TEXT NOT NULL,
          time_created INTEGER NOT NULL,
          data TEXT NOT NULL
        );
        """
        if includeAccount {
            statements += """
            CREATE TABLE account(id TEXT PRIMARY KEY, email TEXT, time_updated INTEGER NOT NULL);
            CREATE TABLE account_state(active_account_id TEXT);
            """
        }
        if includePart {
            statements += """
            CREATE TABLE part(
              id TEXT PRIMARY KEY,
              message_id TEXT NOT NULL,
              session_id TEXT NOT NULL,
              time_created INTEGER NOT NULL,
              data TEXT NOT NULL
            );
            """
        }
        if includeTask {
            statements += """
            CREATE TABLE task(
              id TEXT NOT NULL,
              session_id TEXT NOT NULL,
              parent_task_id TEXT,
              status TEXT NOT NULL,
              summary TEXT NOT NULL,
              last_event_at INTEGER NOT NULL,
              PRIMARY KEY(session_id, id)
            );
            """
        }
        return statements
    }

    private static func tokenMessageJSON(
        total: Int64,
        input: Int64,
        cached: Int64,
        output: Int64,
        reasoning: Int64 = 0,
        model: String,
        provider: String,
        completedAt: Int64,
        recordedCost: Double? = nil,
        inferenceEffort: String? = nil
    ) -> String {
        let costField = recordedCost.map { ",\"cost\":\($0)" } ?? ""
        let effortField = inferenceEffort.map { ",\"variant\":\(jsonString($0))" } ?? ""
        return """
        {"role":"assistant","tokens":{"total":\(total),"input":\(input),"output":\(output),"reasoning":\(reasoning),"cache":{"read":\(cached)}},"modelID":\(jsonString(model)),"providerID":\(jsonString(provider)),"time":{"completed":\(completedAt)}\(costField)\(effortField)}
        """
    }

    private static func context(homeDirectory: URL) -> RuntimeLoadContext {
        let preference = StatisticsTimeZonePreference(selection: .utc, fixedIdentifier: "UTC")
        return RuntimeLoadContext(
            now: now,
            homeDirectory: homeDirectory,
            cacheDirectory: homeDirectory.appendingPathComponent("cache", isDirectory: true),
            statistics: StatisticsContext(
                preference: preference,
                now: now,
                systemTimeZone: TimeZone(secondsFromGMT: 0)!
            )
        )
    }

    private static func canonicalDatabaseURL(homeDirectory: URL) -> URL {
        homeDirectory.appendingPathComponent(".local/share/mimocode/mimocode.db", isDirectory: false)
    }

    private static func createDatabase(at url: URL, sql: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let sqlite = sqliteExecutableURL() else {
            throw SelfTestFailure("sqlite3 not found")
        }

        let process = Process()
        process.executableURL = sqlite
        process.arguments = [url.path, sql]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw SelfTestFailure("fixture SQLite failed (\(process.terminationStatus))")
        }
    }

    private static func sqliteExecutableURL() -> URL? {
        ["/usr/bin/sqlite3", "/opt/homebrew/bin/sqlite3"]
            .map(URL.init(fileURLWithPath:))
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private static func sqlString(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "''"))'"
    }

    private static func jsonString(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let encoded = String(data: data, encoding: .utf8)
        else { return "\"\"" }
        return String(encoded.dropFirst().dropLast())
    }

    private static func approximatelyEqual(_ value: Double?, _ expected: Double) -> Bool {
        guard let value else { return false }
        return abs(value - expected) < 0.000_000_1
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw SelfTestFailure(message) }
    }

    private static func unwrap<Value>(_ value: Value?, _ message: String) throws -> Value {
        guard let value else { throw SelfTestFailure(message) }
        return value
    }
}

private struct SelfTestFailure: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

private final class MimoSelfTestProviderCounter {
    var count = 0
}

private struct MimoSelfTestCountingProvider: RuntimeUsageProvider {
    let scope: RuntimeScope
    let counter: MimoSelfTestProviderCounter

    func loadSnapshot(context: RuntimeLoadContext) -> RuntimeUsageSnapshot {
        counter.count += 1
        return RuntimeUsageSnapshot(
            scope: scope,
            snapshot: UsageSnapshot(
                refreshedAt: context.now,
                account: nil,
                limitId: scope.runtimeId,
                limitName: scope.displayName,
                quotaReadSucceeded: false,
                fiveHourQuota: nil,
                sevenDayQuota: nil,
                monthlyQuota: nil,
                credits: nil,
                cloudLifetimeTokens: nil,
                local: nil,
                taskBoard: nil,
                messages: []
            ),
            status: .unavailable,
            quotaSourceLabel: "self-test",
            usageSourceLabel: "self-test"
        )
    }

    func loadTaskBoard(context: RuntimeLoadContext) -> TaskBoard? { nil }
}
