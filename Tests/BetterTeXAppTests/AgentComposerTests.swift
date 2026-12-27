import AppKit
import XCTest
import BetterTeXCore
@testable import BetterTeX

@MainActor final class AgentComposerTests: XCTestCase {
    private func views<T: NSView>(_ type: T.Type, in parent: NSView) -> [T] {
        parent.subviews.flatMap { view in [view as? T].compactMap { $0 } + views(type, in: view) }
    }

    private func screenshot(_ panel: TerminalPanel, name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["BETTERTEX_COMPOSER_PREVIEWS"] else { return }
        let bitmap = try XCTUnwrap(panel.bitmapImageRepForCachingDisplay(in: panel.bounds))
        panel.cacheDisplay(in: panel.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: folder).appendingPathComponent("BetterTeX-agent-\(name).png"))
    }

    private func imageData() throws -> Data {
        let image = NSImage(size: NSSize(width: 160, height: 100), flipped: false) { rect in
            NSColor.white.setFill(); rect.fill()
            ("f(x) = x²" as NSString).draw(at: NSPoint(x: 22, y: 34), withAttributes: [
                .font: NSFont.systemFont(ofSize: 28), .foregroundColor: NSColor.black
            ])
            return true
        }
        let rep = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<150 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting for the composer")
    }

    func testEmptyComposerReceivesClicksOnPlaceholderAndBlankSpace() throws {
        _ = NSApplication.shared
        let panel = TerminalPanel(frame: NSRect(x: 0, y: 0, width: 404, height: 630))
        let window = NSWindow(contentRect: panel.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = panel
        defer { panel.stopAll(); window.close() }
        panel.contextFile = "paper.tex"
        // AppKit drops mouse events for unordered windows. Keep this test behind the user's work.
        window.alphaValue = 0
        window.orderBack(nil)
        let parent = try XCTUnwrap(panel.superview)
        func click(_ point: NSPoint) throws {
            func event(_ kind: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: parent.convert(point, to: nil),
                                                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                                                clickCount: 1, pressure: 1))
            }
            // NSTextView tracks the mouse through mouse-up inside mouseDown.
            let down = try event(.leftMouseDown), up = try event(.leftMouseUp)
            NSApp.postEvent(up, atStart: true)
            window.sendEvent(down)
            if NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: false) === up {
                _ = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true)
                window.sendEvent(up)
            }
        }
        func checkInput() throws {
            panel.layoutSubtreeIfNeeded()
            let input = try XCTUnwrap(views(ComposerTextView.self, in: panel).first)
            let scroll = try XCTUnwrap(input.enclosingScrollView)
            XCTAssertTrue(input.string.isEmpty)
            let frame = scroll.convert(scroll.bounds, to: parent)
            for point in [NSPoint(x: frame.minX + 10, y: frame.midY),
                          NSPoint(x: frame.maxX - 18, y: frame.midY),
                          NSPoint(x: frame.minX - 5, y: frame.midY),
                          NSPoint(x: frame.midX, y: frame.maxY + 3),
                          NSPoint(x: frame.midX, y: frame.minY - 3)] {
                let hit = try XCTUnwrap(panel.hitTest(point))
                if frame.contains(point) { XCTAssertTrue(hit === input, "\(panel.active) hit \(type(of: hit))") }
                window.makeFirstResponder(nil)
                try click(point)
                XCTAssertTrue(window.firstResponder === input, "\(panel.active) click at \(point) hit \(type(of: hit))")
                let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                        context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
                window.sendEvent(key)
                XCTAssertEqual(input.string, "a")
                input.string = ""; input.didChangeText()
            }
            // A draft should keep native text hit testing, including repositioning the caret.
            input.string = "abc"; input.didChangeText()
            input.setSelectedRange(NSRange(location: 3, length: 0))
            try click(NSPoint(x: frame.minX + 1, y: frame.midY))
            XCTAssertEqual(input.selectedRange(), NSRange(location: 0, length: 0))
            try click(NSPoint(x: frame.maxX - 18, y: frame.midY))
            XCTAssertEqual(input.selectedRange(), NSRange(location: 3, length: 0))
            input.string = ""; input.didChangeText()
            let card = try XCTUnwrap(views(ComposerCard.self, in: panel).first)
            for button in views(ActionButton.self, in: card) where !button.isHiddenOrHasHiddenAncestor {
                let area = button.convert(button.bounds, to: parent)
                XCTAssertTrue(panel.hitTest(NSPoint(x: area.midX, y: area.midY))?.isDescendant(of: button) == true)
            }
        }
        try checkInput()
        panel.select("Antigravity")
        try checkInput()
        panel.newSession()
        try checkInput()
        window.setContentSize(NSSize(width: 260, height: 520))
        panel.select("Claude")
        try checkInput()
        panel.setFolded(true, horizontal: false)
        panel.setFolded(false, horizontal: false)
        panel.select("Codex")
        try checkInput()
    }

    func testParallelAgentTabsKeepTheirOwnTurnsDraftsAndHistory() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = root.appendingPathComponent("codex")
        try #"""
        #!/bin/bash
        case "$*" in
          *润色摘要*) id=first-thread; reply='摘要已润色。' ;;
          *检查引用*) id=second-thread; reply='引用编号均正确。' ;;
          *) exit 1 ;;
        esac
        printf '{"type":"thread.started","thread_id":"%s"}\n' "$id"
        echo '{"type":"turn.started"}'
        for i in {1..400}; do
          if [ -f "$id.finish" ]; then break; fi
          /bin/sleep 0.03
        done
        printf '{"type":"item.completed","item":{"type":"agent_message","id":"response","text":"%s"}}\n' "$reply"
        echo '{"type":"turn.completed","usage":{"input_tokens":100,"output_tokens":12}}'
        """#.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let panel = TerminalPanel(frame: NSRect(x: 0, y: 0, width: 380, height: 630))
        let window = NSWindow(contentRect: panel.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = panel
        defer { panel.stopAll(); window.close() }
        panel.onError = { XCTFail($0) }
        panel.configure(project: root, tools: Toolchain(environment: ["CODEX_HOME": root.path], paths: ["codex": cli.path]))
        func composer() throws -> ComposerTextView { try XCTUnwrap(views(ComposerTextView.self, in: panel).first) }
        let bar = try XCTUnwrap(views(AgentSessionBar.self, in: panel).first)
        XCTAssertTrue(bar.isHidden)
        let first = panel.chat, original = try composer()
        original.string = "润色摘要"; original.onSubmit?()
        try await waitUntil { first.thread == "first-thread" }
        let pin = try XCTUnwrap(AgentSourceContext(file: "intro.tex", source: "Hello", range: NSRange(location: 0, length: 5)))
        panel.attach(pin)
        original.string = "保留公式"; original.didChangeText()
        original.onImages?([.bitmap(try imageData())])
        let new = try XCTUnwrap(views(ActionButton.self, in: panel.header).first { $0.toolTip == L10n.tr("新建会话") })
        new.performClick(nil)
        let second = panel.chat, other = try composer()
        XCTAssertFalse(bar.isHidden)
        XCTAssertNil(window.attachedSheet)
        XCTAssertFalse(first === second)
        XCTAssertTrue(first.running)
        XCTAssertTrue(other.string.isEmpty)
        XCTAssertNil(panel.attachedContext)
        other.string = "检查引用"; other.onSubmit?()
        try await waitUntil { second.thread == "second-thread" }
        XCTAssertTrue(first.running && second.running)
        panel.layoutSubtreeIfNeeded()
        XCTAssertTrue(views(AgentImageStrip.self, in: panel).isEmpty)
        try screenshot(panel, name: "sessions-running")
        try Data().write(to: root.appendingPathComponent("first-thread.finish"))
        try await waitUntil { !first.running }
        XCTAssertTrue(second.running && panel.hasRunningSessions)
        XCTAssertTrue(panel.chat === second)
        XCTAssertTrue(views(LinkTextView.self, in: second).isEmpty)
        panel.layoutSubtreeIfNeeded()
        try screenshot(panel, name: "sessions-unread")
        let tabs = views(RowButton.self, in: bar)
        XCTAssertEqual(tabs.count, 2)
        XCTAssertTrue(try XCTUnwrap(tabs.first).toolTip?.contains(L10n.tr("有新消息")) == true)
        XCTAssertTrue(try XCTUnwrap(tabs.first).accessibilityPerformPress())
        XCTAssertTrue(panel.chat === first)
        XCTAssertEqual(try composer().string, "保留公式")
        XCTAssertEqual(panel.attachedContext, pin)
        try await waitUntil { !self.views(AgentImageStrip.self, in: panel).isEmpty }
        XCTAssertTrue(views(LinkTextView.self, in: first).contains { $0.string == "摘要已润色。" })
        XCTAssertTrue(second.running)
        panel.layoutSubtreeIfNeeded()
        try screenshot(panel, name: "sessions")
        func cycle(_ flags: NSEvent.ModifierFlags) throws {
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                                    windowNumber: window.windowNumber, context: nil, characters: "\t",
                                                    charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
            XCTAssertTrue(window.performKeyEquivalent(with: key))
        }
        try cycle(.control)
        XCTAssertTrue(panel.chat === second)
        try cycle([.control, .shift])
        XCTAssertTrue(panel.chat === first)
        panel.newSession(resume: AgentSession(provider: .codex, id: "second-thread", title: "历史", date: .now))
        XCTAssertTrue(panel.chat === second)
        XCTAssertTrue(second.running)
        XCTAssertEqual(views(RowButton.self, in: bar).count, 2)
        panel.newSession(resume: AgentSession(provider: .claude, id: "third-thread", title: "优化论文结构", date: .now))
        XCTAssertEqual(panel.active, "Claude")
        XCTAssertEqual(panel.claudeChat.thread, "third-thread")
        XCTAssertTrue(second.running)
        window.setContentSize(NSSize(width: 240, height: 630))
        panel.layoutSubtreeIfNeeded()
        try screenshot(panel, name: "sessions-narrow")
        let menu = bar.sessionMenu()
        XCTAssertEqual(menu.items.prefix(3).map(\.title).map { String($0.prefix(4)) }, ["润色摘要", "检查引用", "优化论文"])
        let item = menu.items[1]
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        XCTAssertTrue(panel.chat === second)
        XCTAssertEqual(panel.active, "Agent")
        try Data().write(to: root.appendingPathComponent("second-thread.finish"))
        try await waitUntil { !second.running }
        XCTAssertTrue(views(LinkTextView.self, in: second).contains { $0.string == "引用编号均正确。" })
        XCTAssertFalse(panel.hasRunningSessions)
        panel.select("Claude")
        let close = try XCTUnwrap(bar.sessionMenu().items.last)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(close.action), to: close.target, from: close))
        XCTAssertEqual(panel.active, "Agent")
        XCTAssertEqual(views(RowButton.self, in: bar).count, 2)
        panel.stopAll()
        XCTAssertTrue(bar.isHidden && panel.chat.isEmpty)
        XCTAssertTrue(try composer().string.isEmpty)
        XCTAssertNil(first.thread); XCTAssertNil(second.thread)
    }

    func testAntigravityStoppingOneTabLeavesOtherWorkRunning() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = root.appendingPathComponent("agy")
        try #"""
        #!/bin/sh
        [ "$1" = "--output-format" ] || exit 0
        case "$*" in
          *first*) id=first-thread ;;
          *second*) id=second-thread ;;
          *) exit 1 ;;
        esac
        printf '{"event":"init","conversation_id":"%s","init":{}}\n' "$id"
        exec /bin/sleep 15
        """#.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let key = "agent.Antigravity.effort", defaults = UserDefaults.standard
        let old = defaults.string(forKey: key)
        defer { defaults.set(old, forKey: key) }
        defaults.set("low", forKey: key)
        let panel = TerminalPanel(frame: NSRect(x: 0, y: 0, width: 370, height: 580))
        let window = NSWindow(contentRect: panel.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = panel
        defer { panel.stopAll(); window.close() }
        panel.configure(project: root, tools: Toolchain(environment: [:], paths: ["agy": cli.path]))
        panel.select("Antigravity")
        func start(_ text: String) throws -> AgentChatView {
            let input = try XCTUnwrap(views(ComposerTextView.self, in: panel).first)
            input.string = text; input.onSubmit?()
            return panel.antigravityChat
        }
        let first = try start("first")
        panel.newSession()
        let high = try XCTUnwrap(panel.effortMenu().items.first { $0.representedObject as? String == "high" })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(high.action), to: high.target, from: high))
        let second = try start("second")
        try await waitUntil { first.thread == "first-thread" && second.thread == "second-thread" }
        let bar = try XCTUnwrap(views(AgentSessionBar.self, in: panel).first)
        panel.layoutSubtreeIfNeeded()
        let close = try XCTUnwrap(views(ActionButton.self, in: bar).first)
        close.performClick(nil)
        let sheet = try XCTUnwrap(window.attachedSheet)
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        try await waitUntil { window.attachedSheet == nil }
        XCTAssertTrue(first.running && second.running)
        panel.stopActive()
        XCTAssertTrue(first.running && !second.running)
        XCTAssertTrue(panel.hasRunningSessions)
        panel.setFolded(true, horizontal: false)
        XCTAssertTrue(first.running)
        panel.setFolded(false, horizontal: false)
        XCTAssertTrue(try XCTUnwrap(views(RowButton.self, in: bar).first).accessibilityPerformPress())
        XCTAssertTrue(panel.antigravityChat === first)
        XCTAssertEqual(panel.effortMenu().items.first { $0.state == .on }?.representedObject as? String, "low")
        panel.select("Output")
        panel.stopAll()
        XCTAssertFalse(first.running || panel.hasRunningSessions)
        XCTAssertTrue(first.isEmpty && second.isEmpty)
    }

    /// Explicitly opt in. This sends one short model request, from an empty temporary workspace.
    func testLiveAntigravityReplyInComposer() async throws {
        guard ProcessInfo.processInfo.environment["BETTERTEX_AGY_LIVE"] == "1" else {
            throw XCTSkip("Set BETTERTEX_AGY_LIVE=1 to send a short Antigravity test message.")
        }
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = Toolchain.discover()
        _ = try XCTUnwrap(tools["agy"])
        let panel = TerminalPanel(frame: NSRect(x: 0, y: 0, width: 380, height: 550))
        let window = NSWindow(contentRect: panel.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = panel
        defer { panel.stopAll(); window.close() }
        panel.onError = { XCTFail($0) }
        panel.configure(project: root, tools: tools)
        panel.select("Antigravity")
        let composer = try XCTUnwrap(views(ComposerTextView.self, in: panel).first)
        composer.string = "Reply only with OK. Do not read files, edit files or use any tools."
        composer.onSubmit?()
        let chat = panel.antigravityChat
        XCTAssertTrue(chat.running)
        for _ in 0..<900 {
            if !chat.running { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        panel.layoutSubtreeIfNeeded()
        try screenshot(panel, name: "agy-live")
        XCTAssertFalse(chat.running)
        XCTAssertNotNil(chat.thread)
        let reply = try XCTUnwrap(views(LinkTextView.self, in: chat).last)
        XCTAssertTrue(reply.string.contains("OK"))
        XCTAssertFalse(reply.isHiddenOrHasHiddenAncestor)
        XCTAssertGreaterThan(reply.visibleRect.height, 0)
    }

    func testAntigravityDisconnectKeepsPartialAndContinuesReadOnlyInOriginalThread() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = root.appendingPathComponent("agy")
        try #"""
        #!/bin/sh
        [ "$1" = "--output-format" ] || exit 0
        echo '{"event":"init","conversation_id":"abcdefgh-1","init":{}}'
        case "$*" in
          *"--conversation abcdefgh-1"*)
            printf '%s\n' "$@" > resumed
            echo '{"event":"result","result":{"status":"SUCCESS","response":"第二步，检查图表引用。"}}'
            ;;
          *)
            echo '{"event":"step_update","step_update":{"step_type":"agent_response","step_index":1,"state":"ACTIVE","text_delta":"第一步，检查摘要。"}}'
            echo 'connection reset by peer' >&2
            exit 1
            ;;
        esac
        """#.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let panel = TerminalPanel(frame: NSRect(x: 0, y: 0, width: 380, height: 580))
        let window = NSWindow(contentRect: panel.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = panel
        defer { panel.stopAll(); window.close() }
        panel.onError = { XCTFail($0) }
        panel.configure(project: root, tools: Toolchain(environment: [:], paths: ["agy": cli.path]))
        panel.select("Antigravity")
        let chat = panel.antigravityChat
        let composer = try XCTUnwrap(views(ComposerTextView.self, in: panel).first)
        let original = "论文提交前应该怎么检查？"
        composer.string = original
        composer.onSubmit?()
        try await waitUntil { !chat.running }
        panel.layoutSubtreeIfNeeded()
        func continueButton() -> ActionButton? {
            views(ActionButton.self, in: chat).first { $0.attributedTitle.string == L10n.tr("继续回复") }
        }
        func visibleAnswers() -> [String] {
            views(LinkTextView.self, in: chat).filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.string)
        }
        XCTAssertEqual(chat.thread, "abcdefgh-1")
        XCTAssertTrue(visibleAnswers().contains("第一步，检查摘要。"))
        let button = try XCTUnwrap(continueButton())
        XCTAssertGreaterThan(button.visibleRect.height, 0)
        try screenshot(panel, name: "agy-interrupted")
        let resumed = root.appendingPathComponent("resumed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: resumed.path))
        composer.string = "下一条草稿"; composer.didChangeText()
        composer.onImages?([.bitmap(try imageData())])
        try await waitUntil { !self.views(AgentImageStrip.self, in: panel).isEmpty }
        button.performClick(nil)
        try await waitUntil { !chat.running }
        panel.layoutSubtreeIfNeeded()
        let args = try String(contentsOf: resumed, encoding: .utf8)
        XCTAssertTrue(args.contains("--mode\nplan\n--sandbox\n--settings\n"))
        XCTAssertTrue(args.contains("--conversation\nabcdefgh-1\n"))
        XCTAssertFalse(args.contains(original))
        XCTAssertFalse(args.contains("下一条草稿"))
        XCTAssertFalse(args.contains("--add-dir"))
        XCTAssertEqual(composer.string, "下一条草稿")
        XCTAssertEqual(views(AgentImageStrip.self, in: panel).count, 1)
        XCTAssertNil(continueButton())
        XCTAssertTrue(visibleAnswers().contains("第一步，检查摘要。"))
        XCTAssertTrue(visibleAnswers().contains("第二步，检查图表引用。"))
        button.performClick(nil)
        XCTAssertFalse(chat.running)
        try screenshot(panel, name: "agy-recovered")
    }

    func testPastePreviewRemoveAndUnavailableProviderPreservesImages() async throws {
        _ = NSApplication.shared
        let panel = TerminalPanel(frame: NSRect(x: 0, y: 0, width: 380, height: 690))
        let window = NSWindow(contentRect: panel.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = panel
        defer { panel.stopAll(); window.close() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        panel.configure(project: root, tools: Toolchain(environment: [:], paths: [:]))
        let composer = try XCTUnwrap(views(ComposerTextView.self, in: panel).first)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let png = try imageData()
        pasteboard.setData(png, forType: .png)
        XCTAssertTrue(composer.readSelection(from: pasteboard))
        try await waitUntil { !self.views(AgentImageStrip.self, in: panel).isEmpty }
        let file = root.appendingPathComponent("example image.png")
        try png.write(to: file)
        pasteboard.clearContents()
        pasteboard.writeObjects([file as NSURL])
        XCTAssertTrue(composer.readSelection(from: pasteboard))
        func removeButtons() -> [NSButton] {
            views(AgentImageStrip.self, in: panel).flatMap { views(NSButton.self, in: $0) }
                .filter { $0.toolTip != nil }
        }
        try await waitUntil { removeButtons().count == 2 }
        XCTAssertTrue(composer.string.isEmpty)
        panel.select("Claude")
        XCTAssertTrue(views(AgentImageStrip.self, in: panel).isEmpty)
        panel.select("Codex")
        XCTAssertEqual(removeButtons().count, 2)
        try XCTUnwrap(removeButtons().first).performClick(nil)
        XCTAssertEqual(removeButtons().count, 1)
        var error: String?
        panel.onError = { error = $0 }
        composer.onSubmit?()
        XCTAssertNotNil(error)
        XCTAssertEqual(removeButtons().count, 1)
        try XCTUnwrap(removeButtons().first).performClick(nil)
        XCTAssertTrue(views(AgentImageStrip.self, in: panel).isEmpty)
        pasteboard.clearContents(); pasteboard.setString("ordinary text", forType: .string)
        XCTAssertTrue(composer.readSelection(from: pasteboard))
        XCTAssertEqual(composer.string, "ordinary text")
    }

    func testImageOnlyTurnEffortAndClickableOptions() async throws {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let modelKey = "agent.Codex.model", effortKey = "agent.Codex.effort"
        let model = defaults.string(forKey: modelKey), effort = defaults.string(forKey: effortKey)
        defer { defaults.set(model, forKey: modelKey); defaults.set(effort, forKey: effortKey) }
        defaults.set("gpt-6.3-astra", forKey: modelKey); defaults.removeObject(forKey: effortKey)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("agent")
        try #"""
        #!/bin/sh
        printf '%s\n' "$@" > args
        while [ "$#" -gt 0 ]; do
          if [ "$1" = "--image" ]; then /bin/cp "$2" received; fi
          shift
        done
        /bin/cat <<'JSON'
        {"type":"thread.started","thread_id":"abcdefgh-1"}
        {"type":"turn.started"}
        {"type":"item.completed","item":{"type":"agent_message","id":"reply","text":"图片中是二次函数 $f(x)=x^2$。\n\n你希望如何插入公式？\n1. **行间公式** — 单独成行，方便在正文中引用。\n2. 行内公式 — 保留在当前段落中。\n3. 原图 — 将图片作为插图。"}}
        {"type":"turn.completed","usage":{"input_tokens":86,"output_tokens":46}}
        JSON
        """#.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let panel = TerminalPanel(frame: NSRect(x: 0, y: 0, width: 380, height: 750))
        let window = NSWindow(contentRect: panel.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = panel
        defer { panel.stopAll(); window.close() }
        let tools = Toolchain(environment: ["CODEX_HOME": root.path], paths: ["codex": executable.path])
        let cache = root.appendingPathComponent("models_cache.json")
        try #"{"models":[{"slug":"gpt-6.3-astra","display_name":"GPT-6.3-Astra","supported_reasoning_levels":["low","high"],"input_modalities":["text"]}]}"#
            .write(to: cache, atomically: true, encoding: .utf8)
        panel.configure(project: root, tools: tools)
        panel.contextFile = "main.tex"
        let composer = try XCTUnwrap(views(ComposerTextView.self, in: panel).first)
        let menu = panel.effortMenu()
        XCTAssertEqual(menu.items.compactMap { $0.representedObject as? String }, ["", "low", "high"])
        let high = try XCTUnwrap(menu.items.first { $0.representedObject as? String == "high" })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(high.action), to: high.target, from: high))
        XCTAssertEqual(defaults.string(forKey: effortKey), "high")
        composer.onImages?([.bitmap(try imageData())])
        try await waitUntil { !self.views(AgentImageStrip.self, in: panel).isEmpty }
        panel.layoutSubtreeIfNeeded()
        try screenshot(panel, name: "draft")
        var error: String?
        panel.onError = { error = $0 }
        composer.onSubmit?()
        XCTAssertEqual(error, L10n.tr("当前模型不支持图片。请切换模型或移除图片。"))
        XCTAssertTrue(panel.chat.isEmpty)
        try FileManager.default.removeItem(at: cache)
        composer.onSubmit?()
        try await waitUntil { !panel.chat.running }
        panel.layoutSubtreeIfNeeded()
        XCTAssertEqual(views(AgentImageStrip.self, in: panel.chat).count, 1)
        XCTAssertEqual(views(AgentImageStrip.self, in: panel).count, 1)
        let args = try String(contentsOf: root.appendingPathComponent("args"), encoding: .utf8).components(separatedBy: "\n")
        XCTAssertTrue(args.contains(#"model_reasoning_effort="high""#))
        let file = args[try XCTUnwrap(args.firstIndex(of: "--image")) + 1]
        XCTAssertFalse(FileManager.default.fileExists(atPath: file))
        XCTAssertNotNil(NSImage(contentsOf: root.appendingPathComponent("received")))
        let choices = views(RowButton.self, in: panel.chat).filter { !$0.isHiddenOrHasHiddenAncestor }
        XCTAssertEqual(choices.count, 3)
        XCTAssertLessThan(try XCTUnwrap(choices.first).bounds.height, 75)
        XCTAssertTrue(try XCTUnwrap(choices.first).accessibilityPerformPress())
        XCTAssertEqual(composer.string, "行间公式")
        XCTAssertFalse(panel.chat.running)
        panel.layoutSubtreeIfNeeded()
        try screenshot(panel, name: "question")
        XCTAssertTrue(try XCTUnwrap(choices.dropFirst().first).accessibilityPerformPress())
        XCTAssertEqual(composer.string, "行内公式")
        window.setContentSize(NSSize(width: 240, height: 750))
        panel.layoutSubtreeIfNeeded()
        try screenshot(panel, name: "narrow")
        for button in views(ActionButton.self, in: panel).filter({ $0.style == .send || $0.toolTip?.contains(L10n.tr("选择思考强度")) == true }) {
            XCTAssertGreaterThan(button.frame.width, 18)
            XCTAssertLessThanOrEqual(button.convert(button.bounds, to: panel).maxX, panel.bounds.maxX)
        }
    }

    func testClaudeQuestionsStayOutsideFoldedToolsAndMultiSelectPreservesDraft() async throws {
        _ = NSApplication.shared
        let panel = TerminalPanel(frame: NSRect(x: 0, y: 0, width: 340, height: 680))
        let window = NSWindow(contentRect: panel.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = panel
        defer { panel.stopAll(); window.close() }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try #"""
        #!/bin/sh
        /bin/cat <<'JSON'
        {"type":"system","subtype":"init","session_id":"abcdefgh-1"}
        {"type":"assistant","message":{"content":[{"type":"tool_use","id":"r","name":"Read","input":{"file_path":"paper.tex"}},{"type":"tool_use","id":"q","name":"AskUserQuestion","input":{"questions":[{"question":"需要检查哪些部分？","multiSelect":true,"options":[{"label":"摘要","description":"检查字数和结构"},{"label":"结论","description":"核对是否回应研究问题"}]}]}}]}}
        {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"q","is_error":true,"content":"Unavailable"}]}}
        {"type":"assistant","message":{"content":[{"type":"text","text":"请告诉我需要检查的章节。"}]}}
        {"type":"result","subtype":"success"}
        JSON
        """#.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        panel.select("Claude")
        let chat = panel.claudeChat
        XCTAssertTrue(chat.send(prompt: "检查论文", display: "检查论文", executable: file.path,
                                directory: file.deletingLastPathComponent(), environment: [:], configuration: .init(), sandbox: .readOnly))
        try await waitUntil { !chat.running }
        panel.layoutSubtreeIfNeeded()
        let choices = views(RowButton.self, in: chat).filter { !$0.isHiddenOrHasHiddenAncestor && $0.toolTip == L10n.tr("填入输入框，可编辑后发送") }
        XCTAssertEqual(choices.count, 2)
        let composer = try XCTUnwrap(views(ComposerTextView.self, in: panel).first)
        composer.string = "保留原文。"
        for choice in choices { XCTAssertTrue(choice.accessibilityPerformPress()) }
        XCTAssertEqual(composer.string, "保留原文。\n摘要\n结论")
        panel.layoutSubtreeIfNeeded()
        try screenshot(panel, name: "multiselect")
        for choice in choices { XCTAssertTrue(choice.accessibilityPerformPress()) }
        XCTAssertEqual(composer.string, "保留原文。")
        XCTAssertFalse(chat.running)
    }
}
