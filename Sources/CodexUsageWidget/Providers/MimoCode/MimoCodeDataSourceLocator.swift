import Foundation
import Darwin

struct MimoCodeProcessResult {
    let output: Data
    let errorOutput: Data
    let terminationStatus: Int32
    let timedOut: Bool
    let outputExceededLimit: Bool
}

enum MimoCodeProcessRunner {
    private static let gracefulTerminationTimeout: TimeInterval = 1
    private static let forcedTerminationTimeout: TimeInterval = 1
    private static let readerDrainTimeout: TimeInterval = 1
    private static let readerCancellationTimeout: TimeInterval = 0.5

    static func run(
        executable: URL,
        arguments: [String],
        maximumOutputBytes: Int,
        maximumErrorBytes: Int = 64 * 1_024,
        timeout: TimeInterval
    ) -> MimoCodeProcessResult? {
        let process = Process()
        let output = Pipe()
        let errorOutput = Pipe()
        let collector = MimoCodeProcessOutputCollector()
        let processCompletion = DispatchGroup()

        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = errorOutput
        processCompletion.enter()
        process.terminationHandler = { _ in processCompletion.leave() }

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            processCompletion.leave()
            close(output)
            close(errorOutput)
            return nil
        }

        // The child owns duplicated write descriptors after launch. Closing the
        // parent's copies is required for readers to observe EOF at process exit.
        try? output.fileHandleForWriting.close()
        try? errorOutput.fileHandleForWriting.close()

        let readerCompletion = DispatchGroup()
        let outputReader = MimoCodeProcessPipeReader(
            handle: output.fileHandleForReading,
            stream: .output(maximumBytes: maximumOutputBytes),
            collector: collector,
            completion: readerCompletion
        )
        let errorReader = MimoCodeProcessPipeReader(
            handle: errorOutput.fileHandleForReading,
            stream: .error(maximumBytes: maximumErrorBytes),
            collector: collector,
            completion: readerCompletion
        )
        outputReader.start()
        errorReader.start()

        var timedOut = false
        var processDidExit = processCompletion.wait(
            timeout: .now() + max(timeout, 0.1)
        ) == .success
        if !processDidExit {
            timedOut = true
            if process.isRunning { process.terminate() }

            // Do not let descendants that inherited stdout/stderr keep either
            // reader alive beyond the wall timeout.
            outputReader.cancel()
            errorReader.cancel()

            processDidExit = processCompletion.wait(
                timeout: .now() + gracefulTerminationTimeout
            ) == .success
            if !processDidExit, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                processDidExit = processCompletion.wait(
                    timeout: .now() + forcedTerminationTimeout
                ) == .success
            }
        }

        if !timedOut,
           readerCompletion.wait(timeout: .now() + readerDrainTimeout) == .timedOut {
            // A normally exited process can still have descendants holding a
            // write descriptor. Preserve what was drained, then stop waiting.
            outputReader.cancel()
            errorReader.cancel()
        }
        outputReader.cancel()
        errorReader.cancel()
        guard readerCompletion.wait(timeout: .now() + readerCancellationTimeout) == .success else {
            // Never return a successful-looking result while a queued reader can
            // still mutate the collector and leave its final JSON chunk missing.
            return nil
        }

        let snapshot = collector.snapshot()
        return MimoCodeProcessResult(
            output: snapshot.output,
            errorOutput: snapshot.errorOutput,
            terminationStatus: processDidExit ? process.terminationStatus : -1,
            timedOut: timedOut,
            outputExceededLimit: snapshot.outputExceededLimit
        )
    }

    private static func close(_ pipe: Pipe) {
        try? pipe.fileHandleForWriting.close()
        try? pipe.fileHandleForReading.close()
    }
}

private final class MimoCodeProcessPipeReader: @unchecked Sendable {
    enum Stream {
        case output(maximumBytes: Int)
        case error(maximumBytes: Int)
    }

    private static let maximumBytesPerRead = 256 * 1_024

    private let fileDescriptor: Int32
    private let source: DispatchSourceRead
    private let stream: Stream
    private let collector: MimoCodeProcessOutputCollector

    init(
        handle: FileHandle,
        stream: Stream,
        collector: MimoCodeProcessOutputCollector,
        completion: DispatchGroup
    ) {
        self.fileDescriptor = handle.fileDescriptor
        self.stream = stream
        self.collector = collector

        let label: String
        switch stream {
        case .output:
            label = "com.codexu.mimocode-process.stdout"
        case .error:
            label = "com.codexu.mimocode-process.stderr"
        }
        let queue = DispatchQueue(label: label, qos: .utility)
        let source = DispatchSource.makeReadSource(
            fileDescriptor: handle.fileDescriptor,
            queue: queue
        )
        self.source = source

        completion.enter()
        source.setEventHandler { [weak self] in
            self?.readAvailableBytes()
        }
        source.setCancelHandler {
            try? handle.close()
            completion.leave()
        }
    }

    func start() {
        source.resume()
    }

    func cancel() {
        source.cancel()
    }

    private func readAvailableBytes() {
        let estimatedBytes = source.data
        let readCount: Int
        if estimatedBytes == 0 {
            readCount = 1
        } else {
            readCount = min(Int(clamping: estimatedBytes), Self.maximumBytesPerRead)
        }

        var data = Data(count: readCount)
        let bytesRead = data.withUnsafeMutableBytes { buffer -> Int in
            guard let address = buffer.baseAddress else { return 0 }
            return Darwin.read(fileDescriptor, address, readCount)
        }

        if bytesRead > 0 {
            data.removeSubrange(bytesRead..<data.count)
            switch stream {
            case let .output(maximumBytes):
                collector.appendOutput(data, maximumBytes: maximumBytes)
            case let .error(maximumBytes):
                collector.appendError(data, maximumBytes: maximumBytes)
            }
        } else if bytesRead == 0 {
            source.cancel()
        } else if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK {
            source.cancel()
        }
    }
}

private final class MimoCodeProcessOutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var output = Data()
    private var errorOutput = Data()
    private var outputExceededLimit = false

    func appendOutput(_ data: Data, maximumBytes: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard data.count <= maximumBytes,
              output.count <= maximumBytes - data.count else {
            outputExceededLimit = true
            return
        }
        output.append(data)
    }

    func appendError(_ data: Data, maximumBytes: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard data.count <= maximumBytes,
              errorOutput.count <= maximumBytes - data.count else { return }
        errorOutput.append(data)
    }

    func snapshot() -> (output: Data, errorOutput: Data, outputExceededLimit: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (output, errorOutput, outputExceededLimit)
    }
}

enum MimoCodeDataSourceLocator {
    private static let cache = MimoCodeDataSourcePathCache()

    static func databaseURL(context: RuntimeLoadContext) -> URL? {
        let environment = ProcessInfo.processInfo.environment
        let hasHomeOverride = environment["CODEXU_HOME_OVERRIDE"] != nil
        let cacheKey = [
            context.homeDirectory.path,
            environment["MIMOCODE_DB"] ?? "",
            environment["MIMOCODE_HOME"] ?? "",
            environment["XDG_DATA_HOME"] ?? "",
            hasHomeOverride ? "override" : "live"
        ].joined(separator: "\u{0}")
        if let cached = cache.value(for: cacheKey), isRegularFile(cached) {
            return cached
        }
        var candidates: [URL] = []

        if !hasHomeOverride, let explicit = environment["MIMOCODE_DB"], !explicit.isEmpty {
            candidates.append(URL(fileURLWithPath: explicit))
        }
        if !hasHomeOverride, let mimoHome = environment["MIMOCODE_HOME"], !mimoHome.isEmpty {
            candidates.append(
                URL(fileURLWithPath: mimoHome, isDirectory: true)
                    .appendingPathComponent("data/mimocode.db")
            )
        }
        if !hasHomeOverride, let commandPath = databasePathFromCLI(context: context) {
            candidates.append(commandPath)
        }
        if !hasHomeOverride, let xdgDataHome = environment["XDG_DATA_HOME"], !xdgDataHome.isEmpty {
            candidates.append(
                URL(fileURLWithPath: xdgDataHome, isDirectory: true)
                    .appendingPathComponent("mimocode/mimocode.db")
            )
        }

        candidates.append(contentsOf: [
            context.homeDirectory.appendingPathComponent(".local/share/mimocode/mimocode.db"),
            context.homeDirectory.appendingPathComponent("Library/Application Support/mimocode/mimocode.db")
        ])

        var seen = Set<String>()
        for candidate in candidates {
            let standardized = candidate.standardizedFileURL
            guard seen.insert(standardized.path).inserted else { continue }
            let resolved = standardized.resolvingSymlinksInPath()
            guard isRegularFile(resolved) else { continue }
            cache.store(resolved, for: cacheKey)
            return resolved
        }
        return nil
    }

    static func sqliteURL() -> URL? {
        var paths = ["/usr/bin/sqlite3", "/opt/homebrew/bin/sqlite3", "/usr/local/bin/sqlite3"]
        paths.append(contentsOf: (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map { URL(fileURLWithPath: String($0), isDirectory: true).appendingPathComponent("sqlite3").path })
        return paths.lazy
            .map(URL.init(fileURLWithPath:))
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private static func databasePathFromCLI(context: RuntimeLoadContext) -> URL? {
        guard let executable = executableURL(context: context) else { return nil }
        guard let result = MimoCodeProcessRunner.run(
            executable: executable,
            arguments: ["db", "path"],
            maximumOutputBytes: 16 * 1_024,
            timeout: 2
        ), !result.timedOut,
           !result.outputExceededLimit,
           result.terminationStatus == 0,
              let raw = String(data: result.output, encoding: .utf8)
        else { return nil }
        let path = raw
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .last { !$0.isEmpty }
        guard let path, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path)
    }

    private static func executableURL(context: RuntimeLoadContext) -> URL? {
        var paths = [
            context.homeDirectory.appendingPathComponent(".mimocode/bin/mimo").path,
            "/opt/homebrew/bin/mimo",
            "/usr/local/bin/mimo"
        ]
        paths.append(contentsOf: (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map { URL(fileURLWithPath: String($0), isDirectory: true).appendingPathComponent("mimo").path })
        return paths.lazy
            .map(URL.init(fileURLWithPath:))
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attributes[.type] as? FileAttributeType
        else { return false }
        return type == .typeRegular
    }

}

private final class MimoCodeDataSourcePathCache: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: URL] = [:]

    func value(for key: String) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        return values[key]
    }

    func store(_ value: URL, for key: String) {
        lock.lock()
        defer { lock.unlock() }
        if values.count >= 16, values[key] == nil {
            values.removeValue(forKey: values.keys.sorted().first ?? "")
        }
        values[key] = value
    }
}
