import Foundation
import Darwin

enum LeadershipModelSelfTest {
    static func run() -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = date("2026-07-21T18:00:00Z")
        let day = calendar.startOfDay(for: now)

        let oneDayDimensions = LeadershipDimensionKind.allCases.map {
            LeadershipDimension(kind: $0, score: 100, confidence: 1, summaryValue: 1)
        }
        let oneDayScore = LeadershipScoreModel.finalScore(
            dimensions: oneDayDimensions,
            activeDays: 1,
            evidenceCoverage: 1
        )?.score
        let matureScore = LeadershipScoreModel.finalScore(
            dimensions: oneDayDimensions,
            activeDays: 28,
            evidenceCoverage: 1
        )?.score

        let titleCases = [
            (19, "碳基牛马"), (20, "赛博监工"),
            (34, "赛博监工"), (35, "分身队长"),
            (64, "硅基领主"), (65, "硅基统帅"),
            (79, "硅基统帅"), (80, "超级个体"),
            (92, "超级个体"), (93, "人类最强者"),
            (99, "人类最强者"), (100, "人类最强者")
        ].allSatisfy { LeadershipScoreModel.title(for: $0.0).name == $0.1 }
        let englishTitleCases = [
            (1, "Carbon Laborer"), (2, "Cyber Overseer"),
            (3, "Clone Captain"), (4, "Silicon Lord"),
            (5, "Silicon Marshal"), (6, "Super Individual"),
            (7, "Humanity's Apex")
        ].allSatisfy { item in
            let (level, name) = item
            let score = [0, 20, 35, 50, 65, 80, 93][level - 1]
            return LeadershipScoreModel.title(for: score).englishName == name
        }
        let topRankIsUnified = [93, 99, 100].allSatisfy {
            let title = LeadershipScoreModel.title(for: $0)
            return title.level == 7 && title.lowerBound == 93 && title.upperBound == 100
        }

        let workers = [
            worker("a", project: "p1", kind: .main),
            worker("b", project: "p1", kind: .subagent),
            worker("c", project: "p2", kind: .automation),
            worker("ignored", project: "p3", kind: .main)
        ]
        let intervals = [
            interval("a1", worker: workers[0], start: day.addingTimeInterval(9 * 3600), end: day.addingTimeInterval(10 * 3600)),
            interval("a2", worker: workers[0], start: day.addingTimeInterval(9.75 * 3600), end: day.addingTimeInterval(10.25 * 3600)),
            interval("b1", worker: workers[1], start: day.addingTimeInterval(9.5 * 3600), end: day.addingTimeInterval(10.5 * 3600), autonomous: true),
            interval("c1", worker: workers[2], start: day.addingTimeInterval(15 * 3600), end: day.addingTimeInterval(16 * 3600), autonomous: true),
            interval("e1", worker: workers[3], start: day.addingTimeInterval(8 * 3600), end: day.addingTimeInterval(17 * 3600), quality: .estimated)
        ]
        let dashboard = LeadershipAggregator().makeDashboard(
            workers: workers,
            intervals: intervals,
            now: now,
            calendar: calendar
        )
        let today = dashboard.todayReport
        let hoursCorrect = abs((today?.aiHours ?? 0) - 3.25) < 0.001
        let concurrencyCorrect = today?.peakConcurrency == 2
        let agentCountCorrect = today?.agentCount == 3
        let estimatedExcluded = today?.projects.contains(where: { $0.projectID == "p3" }) == false
        let autonomyPositive = (today?.dimensions.first { $0.kind == .autonomy }?.score ?? 0) > 0

        let rootOnlyDashboard = LeadershipAggregator().makeDashboard(
            workers: [workers[0]],
            intervals: [intervals[0]],
            now: now,
            calendar: calendar
        )
        let rootAutonomy = rootOnlyDashboard.todayReport?.dimensions.first { $0.kind == .autonomy }?.score
        let confidenceSeparate = today?.evidenceCoverage == 1
            && LeadershipScoreModel.finalScore(
                dimensions: oneDayDimensions,
                activeDays: 1,
                evidenceCoverage: 0.69
            ) == nil
        let mimoLeadershipReaderCorrect = mimoLeadershipReaderFixture(
            now: now,
            calendar: calendar
        )
        let mimoLegacySchemaCorrect = mimoLegacySchemaFixture(
            now: now,
            calendar: calendar
        )
        let mimoImportExclusionCorrect = mimoImportExclusionFixture(
            now: now,
            calendar: calendar
        )
        let commandRadiusHandlesMissingRank = LeadershipCommandRadiusLayout.ringCount(for: 0) == 0
            && LeadershipCommandRadiusLayout.visibleNodeCount(agentCount: 1, ringCount: 0) == 0
            && LeadershipCommandRadiusLayout.visibleNodeCount(agentCount: 12, ringCount: 3) == 12
            && LeadershipCommandRadiusLayout.visibleNodeCount(agentCount: 13, ringCount: 3) == 12

        let checks: [(String, Bool)] = [
            ("one-day score exists", oneDayScore != nil),
            ("one-day maturity cap", (oneDayScore ?? .max) <= 33),
            ("mature score", matureScore == 100),
            ("Chinese titles", titleCases),
            ("English titles", englishTitleCases),
            ("unified top rank", topRankIsUnified),
            ("hours", hoursCorrect),
            ("concurrency", concurrencyCorrect),
            ("agent count", agentCountCorrect),
            ("estimated intervals excluded", estimatedExcluded),
            ("autonomy positive", autonomyPositive),
            ("root autonomy", rootAutonomy == 0),
            ("confidence separate", confidenceSeparate),
            ("MimoCode reader", mimoLeadershipReaderCorrect),
            ("MimoCode legacy schema", mimoLegacySchemaCorrect),
            ("MimoCode import exclusion", mimoImportExclusionCorrect),
            ("command radius missing rank", commandRadiusHandlesMissingRank)
        ]
        let failedChecks = checks.filter { !$0.1 }.map(\.0)
        let passed = failedChecks.isEmpty
        if !failedChecks.isEmpty {
            print("leadership model self-test failures: \(failedChecks.joined(separator: ", "))")
        }
        print(passed ? "leadership model self-test passed" : "leadership model self-test failed")
        return passed
    }

    private static func mimoLeadershipReaderFixture(
        now: Date,
        calendar: Calendar
    ) -> Bool {
        guard let sqlitePath = ["/usr/bin/sqlite3", "/opt/homebrew/bin/sqlite3"]
            .first(where: FileManager.default.isExecutableFile(atPath:))
        else { return false }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codexu-mimo-leadership-\(UUID().uuidString)", isDirectory: true)
        let database = root.appendingPathComponent(".local/share/mimocode/mimocode.db")
        let cache = root.appendingPathComponent("cache", isDirectory: true)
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

        do {
            try FileManager.default.createDirectory(
                at: database.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            return false
        }

        let day = calendar.startOfDay(for: now)
        let mainStart = milliseconds(day.addingTimeInterval(10 * 3600))
        let mainEnd = milliseconds(day.addingTimeInterval(10.5 * 3600))
        let subagentStart = milliseconds(day.addingTimeInterval(10.25 * 3600))
        let subagentEnd = milliseconds(day.addingTimeInterval(10.75 * 3600))
        let sql = """
        CREATE TABLE project (id TEXT PRIMARY KEY, worktree TEXT);
        CREATE TABLE session (id TEXT PRIMARY KEY, project_id TEXT NOT NULL, directory TEXT NOT NULL);
        CREATE TABLE actor_registry (
          session_id TEXT NOT NULL,
          actor_id TEXT NOT NULL,
          mode TEXT NOT NULL,
          parent_actor_id TEXT,
          background INTEGER NOT NULL,
          time_created INTEGER NOT NULL,
          time_completed INTEGER,
          PRIMARY KEY (session_id, actor_id)
        );
        CREATE TABLE message (
          id TEXT PRIMARY KEY,
          session_id TEXT NOT NULL,
          agent_id TEXT NOT NULL DEFAULT 'main',
          time_created INTEGER NOT NULL,
          time_updated INTEGER NOT NULL,
          data TEXT NOT NULL
        );
        INSERT INTO project VALUES ('project-1', '/tmp/fixture-project');
        INSERT INTO session VALUES ('session-1', 'project-1', '/tmp/fixture-project');
        INSERT INTO actor_registry VALUES (
          'session-1', 'main', 'main', NULL, 0, \(mainStart), \(mainEnd)
        );
        INSERT INTO actor_registry VALUES (
          'session-1', 'worker-1', 'subagent', 'main', 1, \(subagentStart), \(subagentEnd)
        );
        INSERT INTO message VALUES (
          'message-main', 'session-1', 'main', \(mainStart), \(mainEnd),
          '{"role":"assistant","time":{"completed":\(mainEnd)}}'
        );
        INSERT INTO message VALUES (
          'message-subagent', 'session-1', 'worker-1', \(subagentStart), \(subagentEnd),
          '{"role":"assistant","time":{"completed":\(subagentEnd)}}'
        );
        """
        guard executeSQLite(sqlitePath: sqlitePath, databasePath: database.path, sql: sql) else {
            return false
        }

        let preference = StatisticsTimeZonePreference(selection: .utc, fixedIdentifier: "UTC")
        let context = RuntimeLoadContext(
            now: now,
            homeDirectory: root,
            cacheDirectory: cache,
            statistics: StatisticsContext(
                preference: preference,
                now: now,
                systemTimeZone: TimeZone(secondsFromGMT: 0)!
            )
        )
        let reader = LeadershipDataReader()
        let report = reader.load(
            context: context,
            runtimeScopes: [.mimoCode]
        ).todayReport
        let codexOnlyReport = reader.load(
            context: context,
            runtimeScopes: [.codex]
        ).todayReport
        let noRuntimeReport = reader.load(
            context: context,
            runtimeScopes: []
        ).todayReport
        let result = report?.agentCount == 2
            && report?.peakConcurrency == 2
            && abs((report?.aiHours ?? 0) - 1) < 0.001
            && abs((report?.autonomousHours ?? 0) - 0.5) < 0.001
            && report?.projectCount == 1
            && report?.projects.first?.projectName == "fixture-project"
            && (codexOnlyReport?.agentCount ?? 0) == 0
            && abs(codexOnlyReport?.aiHours ?? 0) < 0.001
            && (codexOnlyReport?.projectCount ?? 0) == 0
            && (noRuntimeReport?.agentCount ?? 0) == 0
            && abs(noRuntimeReport?.aiHours ?? 0) < 0.001
            && (noRuntimeReport?.projectCount ?? 0) == 0
        if !result {
            print(
                "MimoCode reader fixture values: "
                    + "agents=\(report?.agentCount ?? -1), "
                    + "peak=\(report?.peakConcurrency ?? -1), "
                    + "hours=\(report?.aiHours ?? -1), "
                    + "autonomous=\(report?.autonomousHours ?? -1), "
                    + "projects=\(report?.projectCount ?? -1), "
                    + "project=\(report?.projects.first?.projectName ?? "nil"), "
                    + "codexAgents=\(codexOnlyReport?.agentCount ?? -1), "
                    + "codexHours=\(codexOnlyReport?.aiHours ?? -1), "
                    + "emptyAgents=\(noRuntimeReport?.agentCount ?? -1), "
                    + "emptyHours=\(noRuntimeReport?.aiHours ?? -1)"
            )
        }
        return result
    }

    private static func mimoLegacySchemaFixture(
        now: Date,
        calendar: Calendar
    ) -> Bool {
        guard let sqlitePath = ["/usr/bin/sqlite3", "/opt/homebrew/bin/sqlite3"]
            .first(where: FileManager.default.isExecutableFile(atPath:))
        else { return false }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codexu-mimo-leadership-legacy-\(UUID().uuidString)", isDirectory: true)
        let database = root.appendingPathComponent(".local/share/mimocode/mimocode.db")
        let cache = root.appendingPathComponent("cache", isDirectory: true)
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

        do {
            try FileManager.default.createDirectory(
                at: database.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            return false
        }

        let day = calendar.startOfDay(for: now)
        let startedAt = milliseconds(day.addingTimeInterval(8 * 3600))
        let completedAt = milliseconds(day.addingTimeInterval(8.5 * 3600))
        let sql = """
        CREATE TABLE project (id TEXT PRIMARY KEY, worktree TEXT);
        CREATE TABLE session (id TEXT PRIMARY KEY, project_id TEXT NOT NULL, directory TEXT NOT NULL);
        CREATE TABLE message (
          id TEXT PRIMARY KEY,
          session_id TEXT NOT NULL,
          time_created INTEGER NOT NULL,
          time_updated INTEGER NOT NULL,
          data TEXT NOT NULL
        );
        INSERT INTO project VALUES ('legacy-project', '/tmp/legacy-fixture-project');
        INSERT INTO session VALUES ('legacy-session', 'legacy-project', '/tmp/legacy-fixture-project');
        INSERT INTO message VALUES (
          'legacy-message', 'legacy-session', \(startedAt), \(completedAt),
          '{"role":"assistant","time":{"completed":\(completedAt)}}'
        );
        """
        guard executeSQLite(sqlitePath: sqlitePath, databasePath: database.path, sql: sql) else {
            return false
        }

        let context = mimoContext(
            root: root,
            cache: cache,
            now: now
        )
        let report = LeadershipDataReader().load(
            context: context,
            runtimeScopes: [.mimoCode]
        ).todayReport
        return report?.agentCount == 1
            && abs((report?.aiHours ?? 0) - 0.5) < 0.001
            && report?.evidenceCoverage == 1
            && report?.projectCount == 1
            && report?.projects.first?.projectName == "legacy-fixture-project"
    }

    private static func mimoImportExclusionFixture(
        now: Date,
        calendar: Calendar
    ) -> Bool {
        guard let sqlitePath = ["/usr/bin/sqlite3", "/opt/homebrew/bin/sqlite3"]
            .first(where: FileManager.default.isExecutableFile(atPath:))
        else { return false }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codexu-mimo-leadership-import-\(UUID().uuidString)", isDirectory: true)
        let database = root.appendingPathComponent(".local/share/mimocode/mimocode.db")
        let cache = root.appendingPathComponent("cache", isDirectory: true)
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

        do {
            try FileManager.default.createDirectory(
                at: database.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            return false
        }

        let day = calendar.startOfDay(for: now)
        let externalStart = milliseconds(day.addingTimeInterval(9 * 3600))
        let externalEnd = milliseconds(day.addingTimeInterval(9.25 * 3600))
        let claudeStart = milliseconds(day.addingTimeInterval(9.5 * 3600))
        let claudeEnd = milliseconds(day.addingTimeInterval(9.75 * 3600))
        let nativeStart = milliseconds(day.addingTimeInterval(10 * 3600))
        let nativeEnd = milliseconds(day.addingTimeInterval(10.5 * 3600))
        let sql = """
        CREATE TABLE project (id TEXT PRIMARY KEY, worktree TEXT);
        CREATE TABLE session (id TEXT PRIMARY KEY, project_id TEXT NOT NULL, directory TEXT NOT NULL);
        CREATE TABLE message (
          id TEXT PRIMARY KEY,
          session_id TEXT NOT NULL,
          agent_id TEXT NOT NULL DEFAULT 'main',
          time_created INTEGER NOT NULL,
          time_updated INTEGER NOT NULL,
          data TEXT NOT NULL
        );
        CREATE TABLE external_import (session_id TEXT NOT NULL, message_ids TEXT);
        CREATE TABLE claude_import (session_id TEXT NOT NULL, message_ids TEXT);
        INSERT INTO project VALUES ('import-project', '/tmp/import-fixture-project');
        INSERT INTO session VALUES ('mixed-session', 'import-project', '/tmp/import-fixture-project');
        INSERT INTO external_import VALUES ('mixed-session', '["external-message"]');
        INSERT INTO claude_import VALUES ('mixed-session', '["claude-message"]');
        INSERT INTO message VALUES (
          'external-message', 'mixed-session', 'main', \(externalStart), \(externalEnd),
          '{"role":"assistant","time":{"completed":\(externalEnd)}}'
        );
        INSERT INTO message VALUES (
          'claude-message', 'mixed-session', 'main', \(claudeStart), \(claudeEnd),
          '{"role":"assistant","time":{"completed":\(claudeEnd)}}'
        );
        INSERT INTO message VALUES (
          'native-message', 'mixed-session', 'main', \(nativeStart), \(nativeEnd),
          '{"role":"assistant","time":{"completed":\(nativeEnd)}}'
        );
        """
        guard executeSQLite(sqlitePath: sqlitePath, databasePath: database.path, sql: sql) else {
            return false
        }

        let context = mimoContext(
            root: root,
            cache: cache,
            now: now
        )
        let report = LeadershipDataReader().load(
            context: context,
            runtimeScopes: [.mimoCode]
        ).todayReport
        return report?.agentCount == 1
            && abs((report?.aiHours ?? 0) - 0.5) < 0.001
            && report?.projectCount == 1
            && report?.projects.first?.projectName == "import-fixture-project"
    }

    private static func mimoContext(
        root: URL,
        cache: URL,
        now: Date
    ) -> RuntimeLoadContext {
        let preference = StatisticsTimeZonePreference(selection: .utc, fixedIdentifier: "UTC")
        return RuntimeLoadContext(
            now: now,
            homeDirectory: root,
            cacheDirectory: cache,
            statistics: StatisticsContext(
                preference: preference,
                now: now,
                systemTimeZone: TimeZone(secondsFromGMT: 0)!
            )
        )
    }

    private static func executeSQLite(
        sqlitePath: String,
        databasePath: String,
        sql: String
    ) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sqlitePath)
        process.arguments = ["-batch", databasePath, sql]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    private static func worker(
        _ id: String,
        project: String,
        kind: LeadershipWorkerKind
    ) -> LeadershipWorker {
        LeadershipWorker(
            id: id,
            runtime: .codex,
            kind: kind,
            projectID: project,
            projectName: project,
            parentID: kind == .subagent ? "a" : nil
        )
    }

    private static func interval(
        _ id: String,
        worker: LeadershipWorker,
        start: Date,
        end: Date,
        quality: LeadershipEvidenceQuality = .fact,
        autonomous: Bool = false
    ) -> LeadershipInterval {
        LeadershipInterval(
            id: id,
            workerID: worker.id,
            runtime: worker.runtime,
            workerKind: worker.kind,
            projectID: worker.projectID,
            startAt: start,
            endAt: end,
            quality: quality,
            isAutonomous: autonomous
        )
    }

    private static func date(_ value: String) -> Date {
        ISO8601DateFormatter().date(from: value)!
    }
}
