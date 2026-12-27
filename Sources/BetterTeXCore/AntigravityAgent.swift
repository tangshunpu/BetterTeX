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

    func arguments(imageURLs: [URL]) throws -> [String] {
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
        var attachments: String?
        if let first = imageURLs.first {
            // agy headless input accepts text blocks only. Expose just this turn's private folder.
            arguments += ["--add-dir", first.deletingLastPathComponent().path]
            attachments = "View these attached images with the available file tool (view_file or read_file) before replying. If an image cannot be read, tell the user.\n"
                + imageURLs.map(\.path).joined(separator: "\n")
        }
        let message = [instructions, attachments, prompt].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        return arguments + ["--print=" + message]
    }

    public func arguments() throws -> [String] { try arguments(imageURLs: []) }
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
        if conversation == nil, let id = [object["conversation_id"], payload["conversation_id"]]
            .compactMap({ $0 as? String }).first(where: AgentHistory.validID) {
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
            case "ERROR", "FAILED", "CANCELLED", "CANCELED", "INTERRUPTED": status = .failed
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
            let status = payload["status"] as? String ?? "ERROR"
            guard status != "RUNNING" else { return events }
            finished = true
            // A DONE step can be just a progress note. The final event may supply the
            // rest of the answer, including on an interrupted turn.
            let last = lastResponse.flatMap { items[$0] }
            let previous = last?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let response = payload["response"] as? String ?? ""
            let final = response.trimmingCharacters(in: .whitespacesAndNewlines)
            if !final.isEmpty, final != previous || last?.status != .done {
                let same = previous.isEmpty || final.hasPrefix(previous) || previous.hasPrefix(final)
                let id = same ? last?.id ?? "result" : "result"
                let text = previous.hasPrefix(final) ? last?.text ?? response : response
                events.append(.item(CodexItem(id: id, kind: .message, text: text)))
            }
            switch status {
            case "WAITING":
                events.append(.turnWaiting)
            case "SUCCESS":
                if final.isEmpty, items.values.contains(where: { !$0.questions.isEmpty }) {
                    events.append(.turnWaiting)
                } else if final.isEmpty && (previous.isEmpty || last?.status != .done) {
                    events.append(.turnInterrupted(L10n.tr("Antigravity 没有返回完整回复。")))
                } else {
                    let usage = payload["usage"] as? [String: Any] ?? [:]
                    events.append(.turnCompleted(inputTokens: integer(usage["input_tokens"]) ?? 0, outputTokens: integer(usage["output_tokens"]) ?? 0))
                }
            default:
                let reason = errorMessage(payload["error"])
                if ["INTERRUPTED", "CANCELED", "CANCELLED"].contains(status) ||
                    (status == "ERROR" && (last != nil || !final.isEmpty || Self.isConnectionError(reason))) {
                    events.append(interruption(reason))
                } else {
                    events.append(.turnFailed(reason.isEmpty ? L10n.tr("这一轮没有完成（\(status)）。") : reason))
                }
            }
        default: break
        }
        return events
    }

    private func errorMessage(_ error: Any?) -> String {
        let text = error as? String ?? (error as? [String: Any])?["message"] as? String ?? ""
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isConnectionError(_ text: String) -> Bool {
        ["connection reset", "connection closed", "deadline exceeded", "timed out", "timeout", "eof",
         "stream closed", "unavailable", "broken pipe"].contains { text.localizedCaseInsensitiveContains($0) }
    }

    private func interruption(_ reason: String) -> CodexEvent {
        .turnInterrupted(L10n.tr("Antigravity 回复中断。") + (reason.isEmpty ? "" : "\n" + reason.prefix(400)))
    }

    func endOfStream(diagnostic: String, status: Int32) -> CodexEvent? {
        guard !finished else { return nil }
        finished = true
        if conversation != nil || !items.isEmpty {
            return interruption(diagnostic.isEmpty && status != 0 ? L10n.tr("agy 退出（\(status)）") : diagnostic)
        }
        return .turnFailed(diagnostic.isEmpty ? L10n.tr("Antigravity 未返回结果，请检查 agy 版本和登录状态。") : diagnostic)
    }

    private func tool(id: String, payload: [String: Any], previous: CodexItem?, status: CodexItem.Status) -> CodexItem? {
        let info = payload["tool_info"] as? [String: Any] ?? [:]
        let name = (payload["tool_name"] ?? info["name"]) as? String ?? ""
        let params = info["parameters"] as? [String: Any] ?? [:]
        let output = String((info["output"] as? String ?? "").prefix(32_000))
        let error = errorMessage(info["error"] ?? payload["error"])
        var item: CodexItem
        if params.isEmpty, let previous { item = previous }
        else if ["ask_question", "ask_user_question", "ask_user", "request_user_input"].contains(name) {
            item = CodexItem(id: id, kind: .toolCall, text: name, questions: AgentQuestion.parse(params))
        }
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

    public func run(_ request: AntigravityRequest, executable: String, directory: URL, environment: [String: String], images: [AgentImage] = [],
                    onEvent: @escaping (CodexEvent) -> Void) throws -> (status: Int32, stderr: String) {
        let stream = AntigravityStream()
        var diagnostic = "", needsLogin = false
        let result: CommandResult
        do {
            result = try AgentImage.withFiles(images) { urls in
                try runner.run(executable, request.arguments(imageURLs: urls), directory: directory, environment: environment,
                               timeout: 3600, lineBuffered: true, separateStandardError: true) { line in
                    guard !stream.finished else { return }
                    if line.drop(while: { $0.isWhitespace }).first == "{" { stream.parse(line: line).forEach(onEvent) }
                    else if line.localizedCaseInsensitiveContains("authentication required") || line.hasPrefix("Waiting for authentication") {
                        // Some versions wait for a browser callback even without a terminal.
                        needsLogin = true; self.cancel()
                    } else if !line.isEmpty, !needsLogin { diagnostic = String(line.prefix(400)) }
                }
            }
        } catch where needsLogin {
            throw BetterTeXError.message(L10n.tr("请先在终端运行 agy 登录 Antigravity，再重试。"))
        }
        if let event = stream.endOfStream(diagnostic: diagnostic, status: result.status) { onEvent(event) }
        return (result.status, diagnostic)
    }
}
