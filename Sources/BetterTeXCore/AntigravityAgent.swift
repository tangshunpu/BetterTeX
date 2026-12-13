import Foundation

/// One headless turn of Google's agy CLI. All settings apply to this invocation only.
public struct AntigravityRequest {
    public let prompt: String
    public let conversation: String?
    public let configuration: AgentConfiguration
    public let sandbox: CodexSandbox
    public let instructions: String?

    public init(prompt: String, conversation: String? = nil, configuration: AgentConfiguration = .init(),
                sandbox: CodexSandbox = .workspaceWrite, instructions: String? = nil) {
        self.prompt = prompt; self.conversation = conversation; self.configuration = configuration
        self.sandbox = sandbox; self.instructions = instructions
    }

    public static func detail(for sandbox: CodexSandbox) -> String {
        switch sandbox {
        case .readOnly: return L10n.tr("计划模式，禁止写入文件、执行命令和调用 MCP 工具")
        case .workspaceWrite: return L10n.tr("自动接受项目内的文件修改，命令使用 Antigravity 终端沙盒")
        case .fullAccess: return L10n.tr("跳过所有权限确认，可运行任意命令")
        }
    }

    public func arguments() throws -> [String] {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BetterTeXError.message(L10n.tr("请输入要发给 Antigravity 的内容。"))
        }
        var arguments = ["--output-format", "stream-json"]
        switch sandbox {
        case .readOnly:
            // Plan mode alone is a prompt prefix. Enforce restrictions for proofreading as well.
            arguments += ["--mode", "plan", "--sandbox", "--settings",
                          #"{"permissions":{"deny":["write_file(*)","command(*)","mcp(*)","execute_url(*)"]}}"#]
        case .workspaceWrite: arguments += ["--mode", "accept-edits", "--sandbox"]
        case .fullAccess: arguments += ["--dangerously-skip-permissions"]
        }
        arguments += try configuration.arguments(for: .antigravity)
        if let conversation {
            guard AgentHistory.validID(conversation) else { throw BetterTeXError.message(L10n.tr("会话 ID 无效，无法继续。")) }
            arguments += ["--conversation", conversation]
        }
        // agy has no system-prompt flag. Keep editor instructions out of the displayed user bubble.
        let message = [instructions, prompt].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        return arguments + ["--print=" + message]
    }
}

/// Decodes agy's NDJSON events into the shared conversation timeline. Step indices are per turn.
public final class AntigravityStream {
    private var items: [Int: CodexItem] = [:]
    private var lastResponse: Int?
    private var conversation: String?
    private(set) var finished = false
    public init() {}

    public func parse(line: String) -> [CodexEvent] {
        guard !finished, let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let event = object["event"] as? String else { return [] }
        let payload = object[event] as? [String: Any] ?? [:]
        var events: [CodexEvent] = []
        if conversation == nil, let id = (object["conversation_id"] ?? payload["conversation_id"]) as? String, !id.isEmpty {
            conversation = id; events.append(.threadStarted(id))
        }
        switch event {
        case "init": events.append(.turnStarted)
        case "step_update":
            guard let index = integer(payload["step_index"]) else { break }
            let status: CodexItem.Status
            switch payload["state"] as? String {
            case "ACTIVE": status = .running
            case "DONE": status = .done
            case "ERROR", "FAILED", "CANCELLED": status = .failed
            default: return events
            }
            let id = "step-\(index)"
            switch payload["step_type"] as? String {
            case "agent_response":
                var item = items[index] ?? CodexItem(id: id, kind: .message, text: "")
                item.text += payload["text_delta"] as? String ?? ""
                guard !item.text.isEmpty else { break }
                item.status = status; items[index] = item; lastResponse = index
                events.append(.item(item))
            case "tool":
                if let item = tool(id: id, payload: payload, previous: items[index], status: status) {
                    items[index] = item; events.append(.item(item))
                }
            default: break
            }
        case "result":
            finished = true
            guard payload["status"] as? String == "SUCCESS" else {
                let reason = payload["error"] as? String ?? ""
                let status = payload["status"] as? String ?? "ERROR"
                events.append(.turnFailed(reason.isEmpty ? L10n.tr("这一轮没有完成（\(status)）。") : reason))
                return events
            }
            // The result repeats the answer. Fall back to it only if the last step was incomplete.
            if let response = payload["response"] as? String, !response.isEmpty {
                let last = lastResponse.flatMap { items[$0] }
                if last == nil || last?.status == .running {
                    events.append(.item(CodexItem(id: last?.id ?? "result", kind: .message, text: response)))
                }
            }
            let usage = payload["usage"] as? [String: Any] ?? [:]
            events.append(.turnCompleted(inputTokens: integer(usage["input_tokens"]) ?? 0, outputTokens: integer(usage["output_tokens"]) ?? 0))
        default: break
        }
        return events
    }

    private func tool(id: String, payload: [String: Any], previous: CodexItem?, status: CodexItem.Status) -> CodexItem? {
        let info = payload["tool_info"] as? [String: Any] ?? [:]
        let name = (payload["tool_name"] ?? info["name"]) as? String ?? ""
        let params = info["parameters"] as? [String: Any] ?? [:]
        let output = String((info["output"] as? String ?? "").prefix(32_000))
        let error = (info["error"] ?? payload["error"]) as? String ?? ""
        var item: CodexItem
        if params.isEmpty, let previous { item = previous }
        else if name == "run_command", let command = params["CommandLine"] as? String {
            item = CodexItem(id: id, kind: .command, text: command)
        } else if ["write_to_file", "replace_file_content", "multi_replace_file_content"].contains(name),
                  let path = params["TargetFile"] as? String, !path.isEmpty {
            let write = name == "write_to_file"
            let changes = params["ReplacementChunks"] as? [[String: Any]] ?? [params]
            var lines: [String] = []
            for change in changes {
                if !write, let old = change["TargetContent"] as? String, !old.isEmpty {
                    lines += old.components(separatedBy: "\n").map { "-" + $0 }
                }
                if let new = change[write ? "CodeContent" : "ReplacementContent"] as? String, !new.isEmpty {
                    lines += new.components(separatedBy: "\n").map { "+" + $0 }
                }
            }
            item = CodexItem(id: id, kind: .fileChange, text: L10n.tr("1 个文件"),
                             detail: write ? L10n.tr("写入  \(path)") : L10n.tr("修改  \(path)"), diff: ClaudeStream.clip(lines))
        } else {
            guard !name.isEmpty else { return nil }
            let hint = ["AbsolutePath", "DirectoryPath", "SearchDirectory", "Query", "TargetFile"].compactMap { params[$0] as? String }.first
            item = CodexItem(id: id, kind: .toolCall, text: name + (hint.map { " · " + $0 } ?? ""))
        }
        item.status = error.isEmpty && info["is_error"] as? Bool != true ? status : .failed
        if item.kind == .fileChange {
            if item.status == .failed { item.detail += "\n" + (error.isEmpty ? output : error); item.diff = "" }
        } else { item.detail = error.isEmpty ? output : error }
        return item
    }
}

public final class AntigravityTurn {
    private let runner = ProcessRunner()
    public init() {}
    public func cancel() { runner.cancel() }

    public func run(_ request: AntigravityRequest, executable: String, directory: URL, environment: [String: String],
                    onEvent: @escaping (CodexEvent) -> Void) throws -> (status: Int32, stderr: String) {
        let stream = AntigravityStream()
        var diagnostic = "", needsLogin = false
        let result: CommandResult
        do {
            result = try runner.run(executable, try request.arguments(), directory: directory, environment: environment,
                                    timeout: 3600, lineBuffered: true) { line in
                if line.hasPrefix("{") { stream.parse(line: line).forEach(onEvent) }
                else if line.localizedCaseInsensitiveContains("authentication required") || line.hasPrefix("Waiting for authentication") {
                    // Some versions wait for a browser callback even without a terminal.
                    needsLogin = true; self.cancel()
                } else if !line.isEmpty, !needsLogin { diagnostic = String(line.prefix(400)) }
            }
        } catch where needsLogin {
            throw BetterTeXError.message(L10n.tr("请先在终端运行 agy 登录 Antigravity，再重试。"))
        }
        if !stream.finished {
            onEvent(.turnFailed(diagnostic.isEmpty ? L10n.tr("Antigravity 未返回结果，请检查 agy 版本和登录状态。") : diagnostic))
        }
        return (result.status, diagnostic)
    }
}
