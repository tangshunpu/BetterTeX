import XCTest
@testable import BetterTeXCore

final class AntigravityAgentTests: XCTestCase {
    private let conversation = "055a398f-db14-4c5f-abbb-1bf03f8120a7"

    func testModelDiscoveryGroupsOnlyAdvertisedEffortVariants() {
        let models = AgentConfiguration.antigravityModels(from: """
        Fetching available models...
        Model ID                  Name
        gemini-4-neon-high        Gemini 4 Neon (High)
        gemini-4-neon-low         Gemini 4 Neon (Low)
        gemini-4-neon-low         Gemini 4 Neon (Low)
        custom-model\tCustom model
        --invalid                 A flag
        """)
        XCTAssertEqual(models, [.init(id: "gemini-4-neon", name: "Gemini 4 Neon", efforts: ["low", "high"]),
                                .init(id: "custom-model", name: "Custom model", efforts: [])])
        XCTAssertTrue(AgentConfiguration.antigravityModels(from: "Error: Please sign in to view available models.").isEmpty)
    }

    func testArgumentsAndPermissionBoundaries() throws {
        let prompt = "--help\n$(echo project) 中文"
        let empty = try AntigravityRequest(prompt: prompt).arguments()
        XCTAssertEqual(empty, ["--output-format", "stream-json", "--mode", "accept-edits", "--sandbox", "--print=" + prompt])
        let request = AntigravityRequest(prompt: prompt, conversation: conversation, configuration: .init(model: "gemini-4-neon", effort: "high"),
                                         sandbox: .readOnly, instructions: "editor")
        let args = try request.arguments()
        XCTAssertTrue(args.contains("plan")); XCTAssertTrue(args.contains("--sandbox"))
        XCTAssertFalse(args.contains("--dangerously-skip-permissions"))
        let settings = try XCTUnwrap(args.firstIndex(of: "--settings"))
        let rules = try JSONDecoder().decode([String: [String: [String]]].self, from: Data(args[settings + 1].utf8))
        XCTAssertEqual(rules["permissions"]?["deny"], ["write_file(*)", "command(*)", "mcp(*)", "execute_url(*)"])
        XCTAssertEqual(Array(args.suffix(7)), ["--model", "gemini-4-neon", "--effort", "high", "--conversation", conversation, "--print=editor\n\n" + prompt])
        let full = try AntigravityRequest(prompt: prompt, sandbox: .fullAccess).arguments()
        XCTAssertTrue(full.contains("--dangerously-skip-permissions"))
        XCTAssertThrowsError(try AntigravityRequest(prompt: "  ").arguments())
        XCTAssertThrowsError(try AntigravityRequest(prompt: "x", conversation: "--continue").arguments())
        XCTAssertThrowsError(try AntigravityRequest(prompt: "x", configuration: .init(effort: "persistent")).arguments())
    }

    func testStreamUpdatesReplaceTheSameItemAndDoNotRepeatTheAnswer() throws {
        let stream = AntigravityStream()
        XCTAssertEqual(stream.parse(line: #"{"event":"init","conversation_id":"\#(conversation)","init":{"cwd":"/p"}}"#),
                       [.threadStarted(conversation), .turnStarted])
        XCTAssertTrue(stream.parse(line: #"{"event":"step_update","step_update":{"step_type":"user_input","step_index":0,"state":"DONE"}}"#).isEmpty)
        XCTAssertEqual(stream.parse(line: #"{"event":"step_update","step_update":{"step_type":"tool","step_index":2,"state":"ACTIVE","tool_name":"run_command","tool_info":{"parameters":{"CommandLine":"pwd"}}}}"#),
                       [.item(.init(id: "step-2", kind: .command, text: "pwd", status: .running))])
        XCTAssertEqual(stream.parse(line: #"{"event":"step_update","step_update":{"step_type":"tool","step_index":2,"state":"DONE","tool_info":{"output":"/p"}}}"#),
                       [.item(.init(id: "step-2", kind: .command, text: "pwd", detail: "/p"))])
        let edit = stream.parse(line: #"{"event":"step_update","step_update":{"step_type":"tool","step_index":3,"state":"DONE","tool_name":"replace_file_content","tool_info":{"parameters":{"TargetFile":"a.tex","TargetContent":"old","ReplacementContent":"new"}}}}"#)
        guard case .item(let file) = edit.first else { return XCTFail("Expected a file card") }
        XCTAssertEqual(file.kind, .fileChange); XCTAssertEqual(file.diff, "-old\n+new")
        XCTAssertTrue(file.detail.hasSuffix("  a.tex"))
        XCTAssertEqual(stream.parse(line: #"{"event":"step_update","step_update":{"step_type":"agent_response","step_index":4,"state":"ACTIVE","text_delta":"你"}}"#),
                       [.item(.init(id: "step-4", kind: .message, text: "你", status: .running))])
        XCTAssertEqual(stream.parse(line: #"{"event":"step_update","step_update":{"step_type":"agent_response","step_index":4,"state":"DONE","text_delta":"好"}}"#),
                       [.item(.init(id: "step-4", kind: .message, text: "你好"))])
        XCTAssertEqual(stream.parse(line: #"{"event":"result","result":{"status":"SUCCESS","response":"你好","usage":{"input_tokens":12,"output_tokens":3}}}"#),
                       [.turnCompleted(inputTokens: 12, outputTokens: 3)])
    }

    func testFinalOnlyAndErrorEvents() {
        XCTAssertEqual(AntigravityStream().parse(line: #"{"event":"result","result":{"conversation_id":"\#(conversation)","status":"SUCCESS","response":"done"}}"#),
                       [.threadStarted(conversation), .item(.init(id: "result", kind: .message, text: "done")), .turnCompleted(inputTokens: 0, outputTokens: 0)])
        XCTAssertEqual(AntigravityStream().parse(line: #"{"event":"result","result":{"conversation_id":"","status":"ERROR","error":"invalid model"}}"#),
                       [.turnFailed("invalid model")])
    }

    func testResultRepairsTruncatedDoneAndPreservesLongerText() {
        let completed = CodexEvent.turnCompleted(inputTokens: 0, outputTokens: 0)
        func finish(_ final: String) -> [CodexEvent] {
            let stream = AntigravityStream()
            _ = stream.parse(line: #"{"event":"step_update","step_update":{"step_type":"agent_response","step_index":1,"state":"DONE","text_delta":"第一段"}}"#)
            XCTAssertEqual(stream.parse(line: #"{"event":"result","result":{"status":"RUNNING"}}"#), [])
            let events = stream.parse(line: #"{"event":"result","result":{"status":"SUCCESS","response":"\#(final)"}}"#)
            XCTAssertNil(stream.endOfStream(diagnostic: "", status: 0))
            return events
        }
        XCTAssertEqual(finish("第一段和第二段"), [.item(.init(id: "step-1", kind: .message, text: "第一段和第二段")), completed])
        XCTAssertEqual(finish("最终结论"), [.item(.init(id: "result", kind: .message, text: "最终结论")), completed])
        XCTAssertEqual(finish("第一段 "), [completed])
        XCTAssertEqual(finish("第一"), [.item(.init(id: "step-1", kind: .message, text: "第一段")), completed])
    }

    func testInterruptionsPreserveLastTextAndNeverReportAnEmptySuccess() {
        let stream = AntigravityStream()
        _ = stream.parse(line: #"{"event":"step_update","step_update":{"step_type":"agent_response","step_index":1,"state":"ACTIVE","text_delta":"前半"}}"#)
        let events = stream.parse(line: #"{"event":"result","result":{"status":"INTERRUPTED","response":"前半段","error":{"message":"connection reset"}}}"#)
        XCTAssertEqual(events.first, .item(.init(id: "step-1", kind: .message, text: "前半段")))
        guard case .turnInterrupted(let reason) = events.last else { return XCTFail("Expected interrupted reply") }
        XCTAssertTrue(reason.contains("connection reset"))
        for payload in [#"{"status":"SUCCESS","response":"  \n"}"#, #"{"status":"ERROR","error":"unexpected EOF"}"#,
                        #"{"status":"CANCELED"}"#] {
            let events = AntigravityStream().parse(line: #"{"event":"result","result":\#(payload)}"#)
            guard case .turnInterrupted = events.last else { return XCTFail("Missing interruption for \(payload)") }
        }
    }

    func testWaitingForAnAnswerIsNotAnInterruption() {
        let stream = AntigravityStream()
        let question = stream.parse(line: #"{"event":"step_update","step_update":{"step_type":"tool","step_index":2,"state":"DONE","tool_name":"ask_question","tool_info":{"parameters":{"question":"哪一章？","options":["摘要","引言"]}}}}"#)
        guard case .item(let item) = question.first else { return XCTFail("Missing question") }
        XCTAssertEqual(item.questions.first?.options.map(\.label), ["摘要", "引言"])
        XCTAssertEqual(stream.parse(line: #"{"event":"result","result":{"status":"WAITING"}}"#), [.turnWaiting])
    }

    func testProjectHistoryOnlyResumesTheMatchingWorkspace() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let cache = home.appendingPathComponent(".gemini/antigravity-cli/cache/last_conversations.json")
        try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(["/papers/A": conversation, "/papers/B": "--continue"]).write(to: cache)
        let sessions = AgentHistory.sessions(for: .antigravity, project: URL(fileURLWithPath: "/papers/A"), home: home)
        XCTAssertEqual(try AgentHistory.resumeArguments(for: XCTUnwrap(sessions.first)), ["--conversation", conversation])
        for path in ["/papers", "/papers/B", "/papers/A/sub"] {
            XCTAssertTrue(AgentHistory.sessions(for: .antigravity, project: URL(fileURLWithPath: path), home: home).isEmpty)
        }
    }

    func testTurnHandlesSplitUnicodeAndMissingResult() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = root.appendingPathComponent("agy")
        func run(_ body: String) throws -> [CodexEvent] {
            try ("#!/bin/sh\n" + body).write(to: cli, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
            var events: [CodexEvent] = []
            _ = try AntigravityTurn().run(.init(prompt: "x"), executable: cli.path, directory: root, environment: [:]) { events.append($0) }
            return events
        }
        let result = try run(#"""
        printf '{"event":"result","result":{"status":"SUCCESS","response":"\344'
        /bin/sleep 0.05
        printf '\275\240"}}'
        """#)
        XCTAssertEqual(result, [.item(.init(id: "result", kind: .message, text: "你")), .turnCompleted(inputTokens: 0, outputTokens: 0)])
        // A warning can arrive in the middle of an NDJSON write, even in the middle of a character.
        let interleaved = try run(#"""
        printf '{"event":"result","result":{"status":"SUCCESS","response":"\344'
        echo 'background warning' >&2
        printf '\275\240"}}\n'
        """#)
        XCTAssertEqual(interleaved, result)
        let long = try run(#"""
        printf '{"event":"result","result":{"status":"SUCCESS","response":"'
        /usr/bin/awk 'BEGIN { for (i=0; i<100000; ++i) printf "摘要" }'
        /usr/bin/awk 'BEGIN { for (i=0; i<1000; ++i) printf "%200s\n","warning" }' >&2
        printf '完成"}}\n'
        """#)
        guard case .item(let answer) = long.first else { return XCTFail("Lost a long reply") }
        XCTAssertEqual(answer.text.utf8.count, 600_006)
        XCTAssertTrue(answer.text.hasSuffix("摘要完成"))
        XCTAssertEqual(try run("echo 'unsupported mode' >&2"), [.turnFailed("unsupported mode")])
        let truncated = try run(#"""
        echo '  {"event":"init","conversation_id":"\#(conversation)","init":{}}'
        printf '{"event":"result","result":{"status":"SUCCESS","response":"truncated'
        """#)
        XCTAssertEqual(truncated, [.threadStarted(conversation), .turnStarted, .turnInterrupted(L10n.tr("Antigravity 回复中断。"))])
        XCTAssertThrowsError(try run("echo 'Authentication required. Please visit the URL to log in:' >&2\nexec /bin/sleep 3")) {
            XCTAssertTrue($0.localizedDescription.contains("agy"))
        }
    }
}
