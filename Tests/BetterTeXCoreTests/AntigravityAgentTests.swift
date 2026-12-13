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
        XCTAssertEqual(try run("echo 'unsupported mode' >&2"), [.turnFailed("unsupported mode")])
        XCTAssertThrowsError(try run("echo 'Authentication required. Please visit the URL to log in:' >&2\nexec /bin/sleep 3")) {
            XCTAssertTrue($0.localizedDescription.contains("agy"))
        }
    }
}
