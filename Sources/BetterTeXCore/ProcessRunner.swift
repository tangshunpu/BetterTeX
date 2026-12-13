import Foundation
import Darwin

public struct CommandResult {
    public let status: Int32
    public let output: String
    public var succeeded: Bool { status == 0 }
}

/// Runs argv directly (never via a shell), drains output continuously and bounds retained logs.
public final class ProcessRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    public init() {}

    public func cancel() {
        lock.lock(); cancelled = true; let running = process; lock.unlock()
        if let running, running.isRunning {
            running.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if running.isRunning { kill(running.processIdentifier, SIGKILL) } }
        }
    }

    public func reset() { lock.lock(); cancelled = false; lock.unlock() }

    public func run(_ executable: String, _ arguments: [String] = [], directory: URL? = nil,
                    environment: [String: String]? = nil, timeout: TimeInterval = 120,
                    lineBuffered: Bool = false, onOutput: ((String) -> Void)? = nil) throws -> CommandResult {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: executable)
        child.arguments = arguments
        child.currentDirectoryURL = directory
        child.environment = environment
        child.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        child.standardOutput = pipe
        child.standardError = pipe
        lock.lock()
        if cancelled { lock.unlock(); throw BetterTeXError.message(L10n.tr("操作已取消。")) }
        process = child
        // Hold the lock through launch so cancel cannot miss a not-yet-running process.
        do { try child.run(); lock.unlock() }
        catch { process = nil; lock.unlock(); throw error }
        let deadline = DispatchWorkItem {
            if child.isRunning { child.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        var captured = Data(), pending = Data()
        while true {
            let chunk = pipe.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            captured.append(chunk)
            if captured.count > 512_000 { captured.removeFirst(captured.count - 512_000) }
            if lineBuffered {
                // Split before decoding so a pipe read in the middle of a UTF-8 scalar is harmless.
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 10) {
                    onOutput?(String(decoding: pending[..<newline], as: UTF8.self))
                    pending.removeSubrange(...newline)
                }
            } else { onOutput?(String(decoding: chunk, as: UTF8.self)) }
        }
        if !pending.isEmpty { onOutput?(String(decoding: pending, as: UTF8.self)) }
        child.waitUntilExit()
        deadline.cancel()
        lock.lock(); process = nil; let wasCancelled = cancelled; lock.unlock()
        if wasCancelled { throw BetterTeXError.message(L10n.tr("操作已取消。")) }
        return CommandResult(status: child.terminationStatus, output: String(decoding: captured, as: UTF8.self))
    }
}

public enum BetterTeXError: LocalizedError {
    case message(String)
    public var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

public struct Toolchain {
    public let environment: [String: String]
    public let paths: [String: String]
    public subscript(_ name: String) -> String? { paths[name] }

    public init(environment: [String: String], paths: [String: String]) {
        self.environment = environment; self.paths = paths
    }

    // Finder-launched apps do not inherit shell exports. Read only the path and proxy
    // settings needed by local tools, without importing unrelated shell credentials.
    private static let loginEnvironmentKeys = ["PATH", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "all_proxy", "no_proxy"]
    static func loginEnvironment(shell: String, inheriting environment: [String: String]) -> [String: String]? {
        let exports = loginEnvironmentKeys.map { key in
            "if [ \"${\(key)+x}\" = x ]; then printf '\(key)=%s\\0' \"$\(key)\"; fi"
        }.joined(separator: "\n")
        // NUL-delimited framing tolerates startup messages, spaces, '=' and newlines.
        let command = "printf '\\0BETTERTEX_ENV_BEGIN\\0'\n" + exports + "\nprintf 'BETTERTEX_ENV_END\\0'"
        guard let result = try? ProcessRunner().run(shell, ["-ilc", command], environment: environment, timeout: 6), result.succeeded,
              let start = result.output.range(of: "\0BETTERTEX_ENV_BEGIN\0"),
              let end = result.output.range(of: "\0BETTERTEX_ENV_END\0", range: start.upperBound..<result.output.endIndex) else { return nil }
        var values: [String: String] = [:]
        for entry in result.output[start.upperBound..<end.lowerBound].split(separator: "\0") {
            guard let equal = entry.firstIndex(of: "=") else { continue }
            let key = String(entry[..<equal])
            if loginEnvironmentKeys.contains(key) { values[key] = String(entry[entry.index(after: equal)...]) }
        }
        return values
    }

    public static func discover() -> Toolchain {
        discover(environment: ProcessInfo.processInfo.environment)
    }

    static func discover(environment: [String: String]) -> Toolchain {
        var env = environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let shell = env["SHELL"] ?? "/bin/zsh"
        let login = loginEnvironment(shell: shell, inheriting: env)
        if let login {
            for key in loginEnvironmentKeys where key != "PATH" { env[key] = login[key] }
        }
        let candidates = [login?["PATH"] ?? "", env["PATH"] ?? "", "/Library/TeX/texbin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/usr/sbin:/sbin", "\(home)/.local/bin:\(home)/.cargo/bin:\(home)/.npm-global/bin"]
        var directories = candidates.joined(separator: ":").split(separator: ":").map(String.init)
        for base in ["\(home)/Library/TinyTeX/bin", "\(home)/.TinyTeX/bin"] {
            if let items = try? FileManager.default.contentsOfDirectory(atPath: base) {
                directories.append(contentsOf: items.map { base + "/" + $0 })
            }
        }
        var seen = Set<String>(); directories = directories.filter { seen.insert($0).inserted }
        env["PATH"] = directories.joined(separator: ":")
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        var tools: [String: String] = [:]
        for name in ["latexmk", "pdflatex", "xelatex", "lualatex", "bibtex", "biber", "synctex", "git"] + AgentProvider.allCases.map(\.executableName) {
            tools[name] = directories.map { $0 + "/" + name }.first { FileManager.default.isExecutableFile(atPath: $0) }
        }
        return Toolchain(environment: env, paths: tools)
    }
}
