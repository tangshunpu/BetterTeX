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
                    input: Data? = nil, lineBuffered: Bool = false, separateStandardError: Bool = false,
                    onOutput: ((String) -> Void)? = nil) throws -> CommandResult {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: executable)
        child.arguments = arguments
        child.currentDirectoryURL = directory
        child.environment = environment
        // An anonymous file avoids the argv size limit and a full stdin pipe blocking
        // the output reader when the child emits events before reading a large request.
        let stream = input.flatMap { _ in tmpfile() }
        defer { if let stream { fclose(stream) } }
        if let input {
            guard let stream else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: fileno(stream), closeOnDealloc: false)
            try handle.write(contentsOf: input)
            try handle.seek(toOffset: 0)
            child.standardInput = handle
        } else { child.standardInput = FileHandle.nullDevice }
        let pipe = Pipe(), diagnostics = separateStandardError ? Pipe() : nil
        child.standardOutput = pipe
        child.standardError = diagnostics ?? pipe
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
        let captured: Data
        if let diagnostics {
            // A diagnostic must never split a JSON record on stdout. Drain both pipes
            // concurrently, but deliver complete lines serially to the same consumer.
            let delivery = NSLock(), reader = DispatchGroup()
            let deliver: (String) -> Void = { line in delivery.withLock { onOutput?(line) } }
            DispatchQueue.global(qos: .userInitiated).async(group: reader) {
                _ = Self.drain(diagnostics, lineBuffered: lineBuffered, onOutput: deliver)
            }
            captured = Self.drain(pipe, lineBuffered: lineBuffered, onOutput: deliver)
            reader.wait()
        } else {
            captured = Self.drain(pipe, lineBuffered: lineBuffered, onOutput: onOutput)
        }
        child.waitUntilExit()
        deadline.cancel()
        lock.lock(); process = nil; let wasCancelled = cancelled; lock.unlock()
        if wasCancelled { throw BetterTeXError.message(L10n.tr("操作已取消。")) }
        return CommandResult(status: child.terminationStatus, output: String(decoding: captured, as: UTF8.self))
    }

    private static func drain(_ pipe: Pipe, lineBuffered: Bool, onOutput: ((String) -> Void)?) -> Data {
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
        return captured
    }
}

public enum BetterTeXError: LocalizedError {
    case message(String)
    public var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

public struct Toolchain {
    public let environment: [String: String]
    public let paths: [String: String]
    public subscript(_ name: String) -> String? {
        if let path = paths[name] { return path }
        // The user can install the standalone CLI while the missing-tool prompt is open.
        guard name == "agy", let home = environment["HOME"] else { return nil }
        return Self.executable(name, in: [home + "/.local/bin"])
    }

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

    private static func executable(_ name: String, in directories: [String]) -> String? {
        directories.lazy.map { $0 + "/" + name }.first { path in
            guard FileManager.default.isExecutableFile(atPath: path) else { return false }
            // Older Antigravity IDE installs put an editor launcher named agy on PATH.
            guard name == "agy" else { return true }
            let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            return !target.hasSuffix("/Contents/Resources/app/bin/antigravity")
        }
    }

    // The desktop app and npm CLI share models_cache.json. An older CLI can reject a
    // model advertised by the newer desktop client. Compare local package metadata
    // without running either command on startup or changing the user's shell PATH.
    static func preferredCodex(onPath path: String?, applications: [URL]) -> String? {
        func packageVersion(_ file: URL, key: String, value: String) -> ReleaseVersion? {
            guard let data = try? Data(contentsOf: file),
                  let package = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  package[key] as? String == value, let version = package["version"] as? String else { return nil }
            return ReleaseVersion(version)
        }
        var selected = path
        var current: ReleaseVersion?
        if let path {
            let cli = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            // Respect custom wrappers, version managers and unrecognized distributions.
            guard cli.path.hasSuffix("/@openai/codex/bin/codex.js") else { return path }
            let manifest = cli.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("package.json")
            guard let version = packageVersion(manifest, key: "name", value: "@openai/codex") else { return path }
            current = version
        }
        for app in applications {
            guard Bundle(url: app)?.bundleIdentifier == "com.openai.codex" else { continue }
            let root = app.appendingPathComponent("Contents/Resources/codex-cli")
            let binary = root.appendingPathComponent("CodexCLI.app/Contents/MacOS/codex")
            guard let version = packageVersion(root.appendingPathComponent("codex-package.json"), key: "variant", value: "codex"),
                  current.map({ version > $0 }) ?? true,
                  FileManager.default.isExecutableFile(atPath: binary.path) else { continue }
            selected = binary.path
            current = version
        }
        return selected
    }

    static func discover(environment: [String: String]) -> Toolchain {
        var env = environment
        let home = env["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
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
            tools[name] = executable(name, in: directories)
        }
        let applications = ["/Applications", home + "/Applications"].flatMap { directory in
            ["ChatGPT.app", "Codex.app"].map { URL(fileURLWithPath: directory).appendingPathComponent($0) }
        }
        tools["codex"] = preferredCodex(onPath: tools["codex"], applications: applications)
        return Toolchain(environment: env, paths: tools)
    }
}
