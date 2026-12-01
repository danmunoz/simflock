import Foundation
import Synchronization

/// An executable built by this package, found next to the test bundle.
enum BuiltProduct {
    /// Any built product but `simflock`, which tests start only through `SimflockLauncher`.
    static func url(named name: String) -> URL {
        precondition(name != "simflock", "start simflock through SimflockLauncher")
        return locate(name)
    }

    static func locate(_ name: String) -> URL {
        // `swift test` loads the tests from an .xctest bundle next to the built products.
        if let bundle = Bundle.allBundles.first(where: { $0.bundlePath.hasSuffix(".xctest") }) {
            let candidate = bundle.bundleURL.deletingLastPathComponent().appending(path: name)
            if FileManager.default.isExecutableFile(atPath: candidate.path(percentEncoded: false)) {
                return candidate
            }
        }
        // Swift Testing runs the bundle through a helper whose arguments name it: the products
        // are beside it, also under `swift test --scratch-path`.
        for argument in ProcessInfo.processInfo.arguments {
            guard let range = argument.range(of: ".xctest") else { continue }
            let bundle = URL(filePath: String(argument[..<range.upperBound]))
            let candidate = bundle.deletingLastPathComponent().appending(path: name)
            if FileManager.default.isExecutableFile(atPath: candidate.path(percentEncoded: false)) {
                return candidate
            }
        }
        let packageRoot = URL(filePath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return packageRoot.appending(path: ".build/debug/\(name)")
    }
}

/// A fresh `SIMFLOCK_HOME` for one test, removed when the test ends.
final class TemporaryHome {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appending(path: "simflock-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    var environment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["SIMFLOCK_HOME"] = url.path(percentEncoded: false)
        return environment
    }
}

/// `simflock-testhelper` running in the background, so a test can signal it while it runs.
/// Killed when dropped, so a failing test leaves no process behind.
final class BackgroundHelper: @unchecked Sendable {
    static let binary = BuiltProduct.url(named: "simflock-testhelper")

    let process = Process()
    private let output = OutputBuffer()
    private let stdout = Pipe()
    private let stderr = Pipe()

    init(_ arguments: [String], home: TemporaryHome) throws {
        process.executableURL = Self.binary
        process.arguments = arguments
        process.environment = home.environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        stdout.fileHandleForReading.readabilityHandler = { [output] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                output.data.withLock { $0.append(chunk) }
            }
        }
        try process.run()
    }

    deinit {
        stop()
    }

    var pid: Int32 { process.processIdentifier }
    var stdoutText: String { String(decoding: output.data.withLock { $0 }, as: UTF8.self) }

    /// Waits for the first stdout line, for up to `timeout` seconds.
    func firstLine(timeout: Double = 15) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let text = stdoutText
            if let end = text.firstIndex(of: "\n") { return String(text[..<end]) }
            if !process.isRunning, stdoutText.isEmpty { return nil }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return nil
    }

    /// Waits for the process to exit, for up to `timeout` seconds; false when it still runs.
    func waitForExit(timeout: Double) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        return !process.isRunning
    }

    func signal(_ signal: Int32) {
        if process.isRunning { kill(pid, signal) }
    }

    /// Resumes a stopped process and kills it.
    func stop() {
        guard process.isRunning else { return }
        kill(pid, SIGCONT)
        kill(pid, SIGKILL)
        process.waitUntilExit()
    }
}

private final class OutputBuffer: Sendable {
    let data = Mutex(Data())
}

/// Parses `HELD pid=<pid> child=<pid>`.
struct HeldLine {
    let pid: Int32
    let child: Int32

    init?(_ line: String?) {
        guard let line, line.hasPrefix("HELD ") else { return nil }
        var values: [String: Int32] = [:]
        for part in line.dropFirst(5).split(separator: " ") {
            let pair = part.split(separator: "=")
            if pair.count == 2, let value = Int32(pair[1]) { values[String(pair[0])] = value }
        }
        guard let pid = values["pid"], let child = values["child"] else { return nil }
        self.pid = pid
        self.child = child
    }
}

func processIsAlive(_ pid: Int32) -> Bool {
    pid > 0 && kill(pid, 0) == 0
}
