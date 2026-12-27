import XCTest
@testable import BetterTeXCore

final class AgentInputTests: XCTestCase {
    private let images = [AgentImage(data: Data([0, 1, 2]), format: .png), AgentImage(data: Data([3, 4]), format: .jpeg)]

    func testCodexAndAntigravityReceiveOnlyTurnScopedFiles() throws {
        let files = try AgentImage.withFiles(images) { urls in
            XCTAssertEqual(try urls.map { try Data(contentsOf: $0) }, images.map(\.data))
            XCTAssertEqual(urls.map(\.pathExtension), ["png", "jpeg"])
            let config = AgentConfiguration(effort: "high")
            for thread in [nil, "abcdefgh-1"] {
                let args = try CodexRequest(prompt: "compare", thread: thread, configuration: config, sandbox: .readOnly)
                    .arguments(imageURLs: urls)
                XCTAssertTrue(args.contains(#"sandbox_mode="read-only""#))
                XCTAssertTrue(args.contains(#"model_reasoning_effort="high""#))
                let start = try XCTUnwrap(args.firstIndex(of: "--image"))
                let end = ["--"] + [thread].compactMap { $0 } + ["compare"]
                XCTAssertEqual(Array(args[start...]), ["--image", urls[0].path, "--image", urls[1].path] + end)
            }
            let agy = try AntigravityRequest(prompt: "compare", sandbox: .readOnly).arguments(imageURLs: urls)
            XCTAssertTrue(agy.contains("--sandbox")); XCTAssertTrue(agy.contains("plan"))
            let index = try XCTUnwrap(agy.firstIndex(of: "--add-dir"))
            XCTAssertEqual(agy[index + 1], urls[0].deletingLastPathComponent().path)
            for url in urls { XCTAssertTrue(agy.last?.contains(url.path) == true) }
            return urls
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[0].deletingLastPathComponent().path))
        var failed: URL?
        XCTAssertThrowsError(try AgentImage.withFiles(images) { urls in
            failed = urls[0]
            throw BetterTeXError.message("failure")
        })
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(failed).path))
    }

    func testClaudeReadsOneMultimodalMessageFromStdin() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appendingPathComponent("agent")
        try "#!/bin/sh\n/bin/cat > input\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let request = ClaudeRequest(prompt: "--test\n图片", session: "abcdefgh-1", configuration: .init(effort: "high"))
        let args = try request.arguments(hasImages: true)
        XCTAssertEqual(Array(args.suffix(4)), ["--resume", "abcdefgh-1", "--input-format", "stream-json"])
        XCTAssertFalse(args.contains(request.prompt))
        XCTAssertNil(try request.streamInput(images: []))
        let large = AgentImage(data: Data(repeating: 42, count: 600_000), format: .png)
        let result = try ClaudeTurn().run(request, executable: script.path, directory: folder, environment: [:], images: images + [large]) { _ in }
        XCTAssertEqual(result.status, 0)
        let input = try Data(contentsOf: folder.appendingPathComponent("input"))
        XCTAssertEqual(input.last, 10); XCTAssertEqual(input.split(separator: 10).count, 1)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: input) as? [String: Any])
        XCTAssertEqual(root["type"] as? String, "user")
        let message = try XCTUnwrap(root["message"] as? [String: Any])
        let content = try XCTUnwrap(message["content"] as? [[String: Any]])
        XCTAssertEqual(content.count, 4)
        for (block, image) in zip(content, images + [large]) {
            let source = try XCTUnwrap(block["source"] as? [String: String])
            XCTAssertEqual(source["media_type"], "image/" + image.format.rawValue)
            XCTAssertEqual(Data(base64Encoded: try XCTUnwrap(source["data"])), image.data)
        }
        XCTAssertEqual(content.last?["text"] as? String, request.prompt)
    }

    func testQuestionToolsKeepChoicesThroughToolResults() throws {
        let claude = ClaudeStream()
        let call = #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"AskUserQuestion","id":"tool","input":{"questions":[{"question":"Which?","multiSelect":true,"options":[{"label":"One","description":"First choice"},{"label":"Two"}]},{"question":"When?","options":["Now","Later"]}]}}]}}"#
        let result = #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tool","is_error":true,"content":"Unavailable in print mode"}]}}"#
        guard case .item(let a) = claude.parse(line: call).first, case .item(let b) = claude.parse(line: result).first else { return XCTFail() }
        XCTAssertEqual(a.questions, b.questions)
        XCTAssertEqual(a.questions.map(\.title), ["Which?", "When?"])
        XCTAssertTrue(a.questions[0].multiple)
        XCTAssertEqual(a.questions[0].options.first?.detail, "First choice")
        XCTAssertEqual(a.questions[1].options.map(\.label), ["Now", "Later"])
        let codex = #"{"type":"item.completed","item":{"id":"q","type":"request_user_input","questions":[{"question":"Which?","options":[{"label":"A"},{"label":"B"}]}]}}"#
        guard case .item(let question) = CodexEvent.parse(line: codex) else { return XCTFail() }
        XCTAssertEqual(question.questions.first?.options.map(\.label), ["A", "B"])
    }

    func testImageFirstClaudeSessionStaysInBoundedHistory() {
        let start = #"{"type":"user","message":{"role":"user","content":[{"type":"image","source":{"type":"base64","data":""#
        XCTAssertEqual(AgentHistory.claudeTitle(start + String(repeating: "A", count: AgentHistory.headBytes)), L10n.tr("图片"))
        XCTAssertNil(AgentHistory.claudeTitle(start))
    }

    func testChoicesInProseLeaveOrdinaryListsAndCodeAlone() {
        for text in ["Results\n1. High\n2. Low", "Example\n```tex\nWhich?\n- A\n- B\n```", "Only one?\n1. Yes"] {
            XCTAssertEqual(AgentQuestion.parts(in: text), [.text(text)])
        }
        let reply = "已读完。\n\n**请选择：**\n\n1. A — 推荐\n2. B\n\nWhen?\nA) Now\nB) Later\n\n可补充说明。"
        let parts = AgentQuestion.parts(in: reply)
        XCTAssertEqual(parts.count, 4)
        XCTAssertEqual(parts.first, .text("已读完。")); XCTAssertEqual(parts.last, .text("可补充说明。"))
        guard parts.count == 4, case .question(let a) = parts[1], case .question(let b) = parts[2] else { return XCTFail() }
        XCTAssertEqual(a.options.map(\.label), ["A", "B"]); XCTAssertEqual(a.options.first?.detail, "推荐")
        XCTAssertEqual(b.options.map(\.label), ["Now", "Later"])
    }
}
