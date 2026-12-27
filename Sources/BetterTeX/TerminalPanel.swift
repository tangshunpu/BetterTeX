import AppKit
import SwiftTerm
import BetterTeXCore

final class AdaptiveTerminal: LocalProcessTerminalView {
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateColors() }
    func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            nativeBackgroundColor = Theme.base.usingColorSpace(.deviceRGB) ?? .textBackgroundColor
            nativeForegroundColor = Theme.text.usingColorSpace(.deviceRGB) ?? .textColor
            caretColor = Theme.accent
        }
    }
}

/// The real product icons, read at run time from the apps installed on this
/// Mac (nothing is bundled). Without the app, callers fall back to a generic symbol.
enum AgentLogo {
    private static let bundles = ["Agent": ["com.openai.codex", "com.openai.chat"], "Codex": ["com.openai.codex", "com.openai.chat"],
                                  "Claude": ["com.anthropic.claudefordesktop"], "Antigravity": ["com.google.antigravity", "com.google.antigravity-ide"]]
    private static var cache: [String: NSImage?] = [:]
    static func image(for tab: String, side: CGFloat) -> NSImage? {
        if cache[tab] == nil {
            let app = (bundles[tab] ?? []).lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
            cache[tab] = .some(app.map { NSWorkspace.shared.icon(forFile: $0.path) })
        }
        guard let icon = cache[tab] ?? nil, let copy = icon.copy() as? NSImage else { return nil }
        copy.size = NSSize(width: side, height: side); return copy
    }
}

/// Decoration only. The text view underneath handles clicks, cursor changes and drops.
private final class ComposerPlaceholder: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The multi-line prompt field: Return sends, Shift-Return inserts a line break.
final class ComposerTextView: NSTextView {
    private let draftUndo = UndoManager()
    override var undoManager: UndoManager? { draftUndo }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        super.mouseDown(with: event)
    }
    var onSubmit: (() -> Void)?
    var onImages: (([ComposerImage.Source]) -> Void)?
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        ComposerImage.Source.pasteTypes + super.readablePasteboardTypes
    }
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        ComposerImage.Source.pasteTypes + super.acceptableDragTypes
    }
    private func attachImages(from pasteboard: NSPasteboard) -> Bool {
        guard isEditable, let onImages else { return false }
        let sources = ComposerImage.Source.read(pasteboard)
        guard !sources.isEmpty else { return false }
        onImages(sources); return true
    }
    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if ComposerImage.Source.pasteTypes.contains(type), attachImages(from: pasteboard) { return true }
        return super.readSelection(from: pasteboard, type: type)
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        attachImages(from: sender.draggingPasteboard) || super.performDragOperation(sender)
    }
    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isReturn, !hasMarkedText(), event.modifierFlags.intersection([.shift, .option]).isEmpty { onSubmit?(); return }
        super.keyDown(with: event)
    }
}

private extension AgentProvider {
    var tabName: String { self == .codex ? "Agent" : rawValue }
}

final class TerminalPanel: Surface, LocalProcessTerminalViewDelegate, NSTextViewDelegate {
    let header = PanelHeader("agent", title: "Agent")
    private static let tabs: [(name: String, symbol: String, title: String)] = [
        ("Agent", "bubble.left.and.text.bubble.right", "Codex"), ("Claude", "sparkle", "Claude"),
        ("Antigravity", "triangle", "Antigravity"), ("Shell", "terminal", "Shell"), ("Output", "text.alignleft", L10n.tr("输出"))
    ]
    private let tabNames = tabs.map(\.name)
    private let switcher = SegmentedTabs(tabs.map(\.title), compactIcons: tabs.map { tab in
        AgentLogo.image(for: tab.name, side: 18) ?? Theme.symbol(tab.symbol, size: 13, weight: .medium, description: tab.title)
    })
    private var conversations: [AgentConversation] = []
    private var selected: [AgentProvider: AgentConversation] = [:]
    private var nextNumber: [AgentProvider: Int] = [:]
    private let sessionBar = AgentSessionBar(frame: .zero)
    private var sessionBarHeight: NSLayoutConstraint!
    private var current: AgentConversation { conversation(for: selectedProvider) }
    var chat: AgentChatView { conversation(for: .codex).view }
    var claudeChat: AgentChatView { conversation(for: .claude).view }
    var antigravityChat: AgentChatView { conversation(for: .antigravity).view }
    private var chats: [AgentChatView] { conversations.map(\.view) }
    var hasRunningSessions: Bool { !terminals.isEmpty || chats.contains(where: \.running) }
    /// The agent most likely behind a file change seen now: one still working, else one whose
    /// turn ended moments ago (the file watcher reports a little late).
    func editingAgent(now: Date = Date()) -> AgentProvider? {
        if let busy = chats.first(where: \.running) { return busy.provider }
        return chats.filter { $0.stoppedAt.map { now.timeIntervalSince($0) < 4 } ?? false }
            .max { ($0.stoppedAt ?? .distantPast) < ($1.stoppedAt ?? .distantPast) }?.provider
    }
    /// The conversation behind the active tab, if it is an agent tab.
    private var activeChat: AgentChatView? { selectedProvider.tabName == active ? current.view : nil }
    private func idleHint(_ provider: AgentProvider) -> String { L10n.tr("↩ 发送给 \(provider.rawValue) · ⇧↩ 换行 · 使用本机 \(provider.executableName) 登录") }
    var onOpenFile: ((URL) -> Void)?
    /// A source line or PDF page an agent reply links to.
    var onOpenLocation: ((AgentLocation) -> Void)?
    private var sandboxButton: ActionButton!
    private var sandbox: CodexSandbox { current.sandbox }
    let content = Surface()
    let logView = NSTextView()
    let logScroll = NSScrollView()
    let hint = Theme.label(L10n.tr("↩ 发送 · ⇧↩ 换行 · 使用本机登录"), size: 11, color: Theme.muted)
    private var composer: ComposerTextView { current.composer }
    private let placeholder = ComposerPlaceholder(labelWithString: L10n.tr("输入消息，或粘贴、拖入图片…"))
    private let cardStack = NSStackView()
    private var imageStrip: AgentImageStrip?
    private let imageQueue = DispatchQueue(label: "dev.bettertex.composer-images", qos: .userInitiated)
    private var attachButton: ActionButton!
    private var composerHeight: NSLayoutConstraint!
    private let composerScroll = NSScrollView()
    private var composerCard: NSView!
    private var composerTools: NSView!
    private var compactAttach: ActionButton!
    private var effortButton: ActionButton!
    private var compactEffort = false
    private var includeContext: Bool { get { current.includeContext } set { current.includeContext = newValue } }
    private let contextChip = Chip(fill: Theme.fill, radius: -1)
    private let contextLabel = NSTextField(labelWithString: "")
    let usageView = AgentUsageView(frame: .zero)
    // Account quota is read per provider by a short-lived local CLI connection.
    private var quotaSnapshots: [AgentProvider: AgentQuotaSnapshot] = [:]
    private var quotaClients: [AgentProvider: AgentQuotaClient] = [:]
    private var lastQuotaAttempts: [AgentProvider: Date] = [:]
    private var quotaFailures: Set<AgentProvider> = []
    private var quotaTimer: Timer?
    var terminals: [String: AdaptiveTerminal] = [:]
    var active = "Agent"
    var project: URL?
    var tools: Toolchain? { didSet { MathRenderer.shared.tools = tools } }
    var onError: ((String) -> Void)?
    var onDiagnostic: ((String, Int) -> Void)?
    var currentContext: (() -> AgentSourceContext?)?
    private(set) var attachedContext: AgentSourceContext? { get { current.attachment } set { current.attachment = newValue } }
    /// Project-relative path of the file being edited, mentioned in prompts sent from the composer.
    var contextFile: String? { didSet { updateContextChip() } }
    /// Lines covered by the editor selection; when set, the selected source is sent with the prompt.
    var contextLines: ClosedRange<Int>? { didSet { if contextLines != oldValue { updateContextChip() } } }
    private var selectedProvider: AgentProvider = .codex
    private var agyModels: [AgentModel] = []
    private var agyModelReader: ProcessRunner?
    private var agyNeedsLogin = false
    private var modelButton: ActionButton!
    private var history: [AgentSession] = []
    private var historyButton: ActionButton!
    let empty = NSStackView()
    private let emptyTile = Chip(fill: nil, radius: 16)
    private let emptyIcon = NSImageView()
    private let emptyTitle = Theme.label("", size: 20, weight: .bold)
    private let emptyDescription = NSTextField(wrappingLabelWithString: "")
    /// Folded, the panel is a slim rail of tab buttons; sessions keep running behind it.
    var onFold: ((Bool) -> Void)?
    private let rail = Surface()
    private let railStack = NSStackView()
    private var railButtons: [String: ActionButton] = [:]
    private var railConstraints: [NSLayoutConstraint] = []
    static let railThickness: CGFloat = 40
    private var hero: NSView!
    private var suggestions: NSView!
    override init(frame: NSRect) {
        super.init(frame: frame); fill = Theme.base; content.fill = Theme.base
        sessionBar.onSelect = { [weak self] in self?.activate($0) }
        sessionBar.onClose = { [weak self] in self?.requestClose($0) }
        sessionBar.onRename = { [weak self] in self?.rename($0) }
        switcher.onSelect = { [weak self] index in guard let self else { return }; self.select(self.tabNames[index]) }
        switcher.setContentHuggingPriority(.init(1), for: .horizontal)
        header.setLeading(switcher)
        let new = ActionButton("", symbol: "square.and.pencil", style: .accentIcon) { [weak self] in self?.newSession() }; new.toolTip = L10n.tr("新建会话")
        let fold = ActionButton("", symbol: "chevron.right.2") { [weak self] in self?.onFold?(true) }; fold.toolTip = L10n.tr("折叠 Agent 面板  ⌘J")
        historyButton = ActionButton("", symbol: "clock.arrow.circlepath") { [weak self] in self?.showHistory() }; historyButton.toolTip = L10n.tr("会话历史")
        // One tight group keeps room for the tab titles in a narrow panel.
        let controls = NSStackView(views: [historyButton, new, fold]); controls.spacing = 0; controls.alignment = .centerY
        controls.setContentCompressionResistancePriority(.required, for: .horizontal)
        header.addControl(controls)
        header.menuActions = [
            (L10n.tr("重命名会话…"), "pencil", { [weak self] in guard let self, self.activeChat != nil else { return }; self.rename(self.current) }),
            (L10n.tr("关闭会话"), "xmark", { [weak self] in
                guard let self else { return }
                if self.activeChat != nil { self.requestClose(self.current) } else { self.stopActive() }
            })
        ]

        // Composer: context chip, growing text field, then pickers and send in one card.
        contextChip.size(nil, 22); contextChip.pinRow(contextLabel, leading: 8, trailing: 8)
        contextChip.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(toggleContext)))
        contextChip.setAccessibilityElement(true); contextChip.setAccessibilityRole(.checkBox)
        // While a CLI session is on screen it has its own prompt, so the card shrinks to this row.
        compactAttach = ActionButton(L10n.tr("加入 CLI 输入"), symbol: "plus", style: .tinted) { [weak self] in self?.attachContext() }
        compactAttach.toolTip = L10n.tr("把当前文件 / 选区加入 CLI 的输入行"); compactAttach.isHidden = true
        contextLabel.lineBreakMode = .byTruncatingMiddle
        contextLabel.maximumNumberOfLines = 1
        contextLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sandboxButton = ActionButton("", symbol: "chevron.down", style: .plain) { [weak self] in self?.showSandboxMenu() }
        sandboxButton.toolTip = L10n.tr("Agent 可以做什么"); sandboxButton.setTitle(sandbox.title)
        sandboxButton.setContentCompressionResistancePriority(.init(600), for: .horizontal)
        sandboxButton.setContentHuggingPriority(.required, for: .horizontal)
        let contextRow = NSStackView(views: [contextChip, NSView(), sandboxButton, compactAttach]); contextRow.spacing = 6; contextRow.alignment = .centerY
        usageView.onRefresh = { [weak self] in self?.refreshUsage(force: true) }
        composerScroll.drawsBackground = false; composerScroll.borderType = .noBorder
        composerScroll.hasVerticalScroller = true; composerScroll.autohidesScrollers = true; composerScroll.documentView = composer
        composerHeight = composerScroll.heightAnchor.constraint(equalToConstant: 22); composerHeight.isActive = true
        attachButton = ActionButton("", symbol: "plus") { [weak self] in self?.showAttachmentMenu() }
        attachButton.toolTip = L10n.tr("添加图片或源码上下文"); attachButton.setAccessibilityLabel(attachButton.toolTip)
        modelButton = ActionButton("", symbol: "chevron.down", style: .plain) { [weak self] in self?.showModelMenu() }; modelButton.toolTip = L10n.tr("选择模型")
        effortButton = ActionButton("", symbol: "chevron.down", style: .plain) { [weak self] in self?.showEffortMenu() }
        // When the pane is narrow the model name gives way first, so every picker keeps a readable label.
        for button in [modelButton!, effortButton!] { button.cell?.lineBreakMode = .byTruncatingTail }
        modelButton.setContentCompressionResistancePriority(.init(150), for: .horizontal); effortButton.setContentCompressionResistancePriority(.init(400), for: .horizontal)
        // Pickers hug their labels; spare width goes to the gap before the send button.
        for button in [modelButton!, effortButton!] { button.setContentHuggingPriority(.required, for: .horizontal) }
        let send = ActionButton("", symbol: "arrow.up", style: .send) { [weak self] in self?.sendPrompt() }; send.toolTip = L10n.tr("发送  ↩")
        let toolSpacer = NSView(); toolSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let toolRow = NSStackView(views: [attachButton, modelButton, effortButton, toolSpacer, send]); toolRow.spacing = 4; toolRow.alignment = .centerY
        cardStack.orientation = .vertical; cardStack.spacing = 8; cardStack.alignment = .leading
        for row in [contextRow, composerScroll, toolRow] {
            cardStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true
        }
        let field = ComposerCard(fill: Theme.card, radius: 16, border: Theme.adaptive(0x3C3C43, 0xFFFFFF, lightAlpha: 0.18, darkAlpha: 0.12))
        field.onImages = { [weak self] in self?.addImages($0) }; field.registerForDraggedTypes(ComposerImage.Source.pasteTypes)
        composerCard = field; composerTools = toolRow
        cardStack.translatesAutoresizingMaskIntoConstraints = false; field.addSubview(cardStack)
        NSLayoutConstraint.activate([cardStack.leadingAnchor.constraint(equalTo: field.leadingAnchor, constant: 12), cardStack.trailingAnchor.constraint(equalTo: field.trailingAnchor, constant: -10), cardStack.topAnchor.constraint(equalTo: field.topAnchor, constant: 12), cardStack.bottomAnchor.constraint(equalTo: field.bottomAnchor, constant: -10)])
        // The placeholder sits over the text view but outside the scroll view, which would otherwise tile it.
        placeholder.font = composer.font; placeholder.textColor = Theme.muted
        placeholder.translatesAutoresizingMaskIntoConstraints = false; placeholder.lineBreakMode = .byTruncatingTail; field.addSubview(placeholder)
        NSLayoutConstraint.activate([placeholder.leadingAnchor.constraint(equalTo: composerScroll.leadingAnchor), placeholder.topAnchor.constraint(equalTo: composerScroll.topAnchor, constant: 2), placeholder.trailingAnchor.constraint(lessThanOrEqualTo: composerScroll.trailingAnchor)])
        field.onFocus = { [weak self] in self?.focusComposer() }
        hint.alignment = .center; hint.lineBreakMode = .byTruncatingTail
        hint.setContentCompressionResistancePriority(.init(100), for: .horizontal)
        // Usage sits on its own slim line above the card, so the card's first row belongs to the context chip.
        let footer = NSStackView(views: [usageView, field, hint]); footer.orientation = .vertical; footer.spacing = 8; footer.alignment = .leading
        footer.setCustomSpacing(4, after: usageView)
        for row in [usageView, field, hint] { row.widthAnchor.constraint(equalTo: footer.widthAnchor).isActive = true }

        for view in [header, sessionBar, content, footer] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        sessionBarHeight = sessionBar.heightAnchor.constraint(equalToConstant: 0)
        sessionBar.isHidden = true
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor), header.leadingAnchor.constraint(equalTo: leadingAnchor), header.trailingAnchor.constraint(equalTo: trailingAnchor), header.heightAnchor.constraint(equalToConstant: 46),
            sessionBar.topAnchor.constraint(equalTo: header.bottomAnchor), sessionBar.leadingAnchor.constraint(equalTo: leadingAnchor), sessionBar.trailingAnchor.constraint(equalTo: trailingAnchor), sessionBarHeight,
            content.topAnchor.constraint(equalTo: sessionBar.bottomAnchor), content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor), content.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -8),
            footer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), footer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12), footer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10)
        ])
        buildRail()
        logView.isEditable = false; logView.isSelectable = true; logView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        logView.textContainerInset = NSSize(width: 12, height: 10); logView.autoresizingMask = [.width]
        logView.isVerticallyResizable = true; logView.textContainer?.widthTracksTextView = true
        // Builds append to a long log; laying out only what is visible keeps scrolling to the end cheap.
        logView.layoutManager?.allowsNonContiguousLayout = true
        logScroll.hasVerticalScroller = true; logScroll.autohidesScrollers = true; logScroll.documentView = logView; logScroll.drawsBackground = false
        let gesture = NSClickGestureRecognizer(target: self, action: #selector(logClicked(_:))); gesture.numberOfClicksRequired = 2; logView.addGestureRecognizer(gesture)
        buildEmptyState()
        showEmpty(); updateColors(); updateModelButton(); updateContextChip()
    }
    required init?(coder: NSCoder) { fatalError() }
    // MARK: Open conversations
    private func conversation(for provider: AgentProvider) -> AgentConversation {
        if let existing = selected[provider] { return existing }
        let session = createConversation(provider)
        selected[provider] = session
        return session
    }

    private func createConversation(_ provider: AgentProvider) -> AgentConversation {
        let number = (nextNumber[provider] ?? 0) + 1
        nextNumber[provider] = number
        let session = AgentConversation(provider: provider, number: number)
        if let previous = selected[provider] {
            session.configuration = previous.configuration
            session.sandbox = previous.sandbox
            session.includeContext = previous.includeContext
        }
        conversations.append(session)
        let view = session.view, composer = session.composer
        composer.isRichText = false; composer.drawsBackground = false; composer.font = .systemFont(ofSize: 13.5); composer.textColor = Theme.text
        composer.insertionPointColor = Theme.accent; composer.textContainerInset = NSSize(width: 0, height: 2); composer.textContainer?.lineFragmentPadding = 0
        composer.isVerticallyResizable = true; composer.isHorizontallyResizable = false; composer.autoresizingMask = [.width]
        composer.textContainer?.widthTracksTextView = true; composer.minSize = NSSize(width: 0, height: 22); composer.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        composer.isAutomaticQuoteSubstitutionEnabled = false; composer.isAutomaticDashSubstitutionEnabled = false; composer.allowsUndo = true
        composer.setAccessibilityLabel(L10n.tr("给 Agent 的消息"))
        composer.delegate = self
        composer.onSubmit = { [weak self, weak view] in
            guard let self, let view, self.activeChat === view else { return }
            self.sendPrompt()
        }
        composer.onImages = { [weak self, weak view] images in
            guard let self, let view, self.activeChat === view else { return }
            self.addImages(images)
        }
        if let tools { view.configureUsage(environment: tools.environment) }
        let name = view.provider.rawValue
        view.onOpenFile = { [weak self] in self?.onOpenFile?($0) }
        view.onOpenLocation = { [weak self] in self?.onOpenLocation?($0) }
        view.onAnswer = { [weak self, weak view] question, answer in
            guard let self, self.activeChat === view else { return [] }
            return self.insertAnswer(question, answer: answer)
        }
        view.projectRoot = { [weak self] in self?.project }
        view.onLog = { [weak self] in self?.append("\n\(name)\n" + $0 + "\n") }
        view.onUsageChange = { [weak self] in self?.updateUsage() }
        view.onChange = { [weak self, weak session] in
            guard let self, let session else { return }
            let chat = session.view
            let visible = self.activeChat === chat && self.rail.isHidden
            if session.wasRunning && !chat.running && !visible { session.unread = true }
            session.wasRunning = chat.running
            self.updateSessions(); self.updateRail()
            guard self.activeChat === chat else { return }
            self.showChatOrEmpty()
            self.hint.stringValue = chat.running ? L10n.tr("\(name) 正在工作 · 可在对话里点停止") : self.idleHint(provider)
            self.updateUsage()
            if !chat.running { self.refreshUsage() }
        }
        view.onContinueReply = { [weak self, weak view] in
            guard let self, let view, self.activeChat === view else { return }
            // Keep pending text, images and editor context in the composer. Never replay a write request.
            let prompt = L10n.tr("上次回复中断了。请接着回答，不要重复执行操作或修改文件。如有未完成的任务，请说明进度和剩余步骤。")
            self.sendAgent(prompt: prompt, display: L10n.tr("继续回复") + " · " + CodexSandbox.readOnly.title, sandbox: .readOnly)
        }
        return session
    }

    /// Blank landing pages don't fill the switcher just because the user checked a provider.
    private var openSessions: [AgentConversation] {
        let visible = activeChat
        return conversations.filter { $0.keepOpen || !$0.view.isEmpty || $0.hasDraft || $0.view === visible }
    }
    private func updateSessions() {
        let sessions = openSessions
        let visible = sessions.count > 1 && rail.isHidden
        sessionBar.isHidden = !visible
        sessionBarHeight.constant = visible ? 36 : 0
        sessionBar.update(visible ? sessions : [], selected: activeChat == nil ? nil : current)
    }
    private func activate(_ session: AgentConversation) {
        guard conversations.contains(where: { $0 === session }) else { return }
        session.keepOpen = true
        selected[session.provider] = session
        select(session.provider.tabName)
        focusComposer()
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .shift, .option])
        if event.keyCode == 48, modifiers == .control || modifiers == [.control, .shift],
           activeChat != nil, rail.isHidden, !composer.hasMarkedText(),
           let focus = window?.firstResponder as? NSView, focus.isDescendant(of: self) {
            let sessions = openSessions
            if sessions.count > 1, let index = sessions.firstIndex(where: { $0 === current }) {
                let offset = modifiers.contains(.shift) ? -1 : 1
                activate(sessions[(index + offset + sessions.count) % sessions.count])
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    /// A grouped inset list: rows on a card, separated by inset hairlines.
    private func card(_ rows: [NSView], separatorInset: CGFloat) -> NSView {
        let card = Chip(fill: Theme.card, radius: 12); card.layer?.masksToBounds = true
        let stack = NSStackView(); stack.orientation = .vertical; stack.spacing = 0; stack.alignment = .leading
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let holder = NSView(); let rule = Chip(fill: Theme.hairline, radius: 0); rule.translatesAutoresizingMaskIntoConstraints = false; holder.addSubview(rule)
                NSLayoutConstraint.activate([holder.heightAnchor.constraint(equalToConstant: 1), rule.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: separatorInset), rule.trailingAnchor.constraint(equalTo: holder.trailingAnchor), rule.topAnchor.constraint(equalTo: holder.topAnchor), rule.bottomAnchor.constraint(equalTo: holder.bottomAnchor)])
                stack.addArrangedSubview(holder); holder.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            stack.addArrangedSubview(row); row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        card.pin(stack); return card
    }
    private func buildEmptyState() {
        emptyTile.size(56, 56)
        emptyIcon.translatesAutoresizingMaskIntoConstraints = false; emptyTile.addSubview(emptyIcon)
        NSLayoutConstraint.activate([emptyIcon.centerXAnchor.constraint(equalTo: emptyTile.centerXAnchor), emptyIcon.centerYAnchor.constraint(equalTo: emptyTile.centerYAnchor)])
        emptyDescription.font = .systemFont(ofSize: 13); emptyDescription.textColor = Theme.muted; emptyDescription.alignment = .center
        emptyDescription.widthAnchor.constraint(lessThanOrEqualToConstant: 260).isActive = true
        let heroStack = NSStackView(views: [emptyTile, emptyTitle, emptyDescription]); heroStack.orientation = .vertical; heroStack.spacing = 8; heroStack.alignment = .centerX
        heroStack.setCustomSpacing(14, after: emptyTile); hero = heroStack
        let prompts = [L10n.tr("润色摘要，让它更简洁"), L10n.tr("检查公式与引用编号"), L10n.tr("修复编译警告")].map { prompt -> NSView in
            let row = RowButton(height: 44) { [weak self] in
                guard let self else { return }
                self.setComposer(prompt); self.window?.makeFirstResponder(self.composer)
            }
            row.setAccessibilityLabel(prompt)
            let chevron = NSImageView(image: Theme.symbol("chevron.right", size: 10, weight: .bold)!); chevron.contentTintColor = Theme.faint
            let label = Theme.label(prompt, size: 13); label.lineBreakMode = .byTruncatingTail; label.setContentHuggingPriority(.init(1), for: .horizontal)
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let content = NSStackView(views: [label, chevron]); content.spacing = 10; content.alignment = .centerY
            row.pinRow(content, leading: 12, trailing: 12); return row
        }
        let caption = Theme.label(L10n.tr("试试这样问"), size: 12, color: Theme.muted)
        let captionHolder = NSView(); captionHolder.pinRow(caption, leading: 12, trailing: 12); captionHolder.heightAnchor.constraint(equalToConstant: 18).isActive = true
        let suggestionStack = NSStackView(views: [captionHolder, card(prompts, separatorInset: 12)]); suggestionStack.orientation = .vertical; suggestionStack.spacing = 6; suggestionStack.alignment = .leading
        for view in suggestionStack.arrangedSubviews { view.widthAnchor.constraint(equalTo: suggestionStack.widthAnchor).isActive = true }
        suggestions = suggestionStack
        empty.orientation = .vertical; empty.spacing = 22; empty.alignment = .centerX
        for view in [heroStack, suggestionStack] { empty.addArrangedSubview(view) }
        suggestionStack.widthAnchor.constraint(equalTo: empty.widthAnchor).isActive = true
    }
    override func layout() {
        // Keep the launch card visible when the pane is docked short.
        super.layout()
        if compactEffort != (bounds.width < 320) {
            compactEffort = bounds.width < 320
            updateEffortTitle()
        }
        // Keep the composer as wide as its scroll view so long lines wrap instead of running off the edge.
        let width = composerScroll.contentSize.width
        if width > 0, abs(composer.frame.width - width) > 0.5 {
            composer.setFrameSize(NSSize(width: width, height: composer.frame.height)); textDidChange(Notification(name: NSText.didChangeNotification))
        }
        let height = content.bounds.height
        // Prompt suggestions belong to the agent start pages and need room.
        let hideSuggestions = activeChat == nil || height < 360
        if suggestions?.isHidden != hideSuggestions { suggestions?.isHidden = hideSuggestions }
        if hero?.isHidden != (height < 200) { hero?.isHidden = height < 200 }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateColors(); updateContextChip() }
    func updateColors() { logView.backgroundColor = Theme.base; logView.textColor = Theme.muted }
    private func updateContextChip() {
        let file = attachedContext?.file ?? contextFile
        let lines = attachedContext == nil ? contextLines : attachedContext?.lines
        contextChip.isHidden = file == nil
        let name = (file as NSString?)?.lastPathComponent ?? ""
        let off: [NSAttributedString.Key: Any] = includeContext ? [:] : [.strikethroughStyle: NSUnderlineStyle.single.rawValue]
        let text = NSMutableAttributedString(string: "@", attributes: [.foregroundColor: includeContext ? Theme.accent : Theme.muted, .font: NSFont.systemFont(ofSize: 12, weight: .semibold)])
        text.append(NSAttributedString(string: name, attributes: [.foregroundColor: includeContext ? Theme.text : Theme.muted, .font: NSFont.systemFont(ofSize: 12)].merging(off) { $1 }))
        if let lines {
            let range = lines.lowerBound == lines.upperBound ? ":\(lines.lowerBound)" : ":\(lines.lowerBound)-\(lines.upperBound)"
            text.append(NSAttributedString(string: range, attributes: [.foregroundColor: Theme.muted, .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)].merging(off) { $1 }))
        }
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingMiddle
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        contextLabel.attributedStringValue = text
        let what = lines == nil ? L10n.tr("当前文件") : L10n.tr("所选的 \(lines!.count) 行源码")
        contextChip.toolTip = includeContext ? L10n.tr("发送时附带\(what) · 点按以取消") : L10n.tr("发送时不附带上下文 · 点按以附带\(what)")
        if let attachedContext { contextChip.toolTip = L10n.tr("已固定上下文：\(attachedContext.reference) · 点按以取消") }
        contextChip.setAccessibilityLabel(L10n.tr("附带上下文 \(name)")); contextChip.setAccessibilityValue(includeContext)
    }
    @objc private func toggleContext() { includeContext.toggle(); attachedContext = nil; updateContextChip() }
    private func focusComposer() { window?.makeFirstResponder(composer) }
    private func setComposer(_ text: String) {
        activeChat?.clearChoices(); current.answer = nil
        composer.string = text; textDidChange(Notification(name: NSText.didChangeNotification))
    }
    /// A choice prepares an editable reply. Never send on a click or discard an unrelated draft.
    private func insertAnswer(_ question: AgentQuestion, answer: String) -> [String] {
        let draft = composer.string as NSString
        var range = NSRange(location: draft.length, length: 0)
        var separator = draft.length == 0 || draft.hasSuffix("\n") ? "" : "\n"
        var choices = [answer]
        if let previous = current.answer, previous.question == question, NSMaxRange(previous.range) == draft.length,
           draft.substring(with: previous.range) == previous.separator + previous.choices.joined(separator: "\n") {
            range = previous.range; separator = previous.separator
            if question.multiple {
                choices = previous.choices
                if let index = choices.firstIndex(of: answer) { choices.remove(at: index) }
                else { choices.append(answer) }
            }
        }
        let value = choices.isEmpty ? "" : separator + choices.joined(separator: "\n")
        focusComposer()
        composer.insertText(value, replacementRange: range)
        current.answer = choices.isEmpty ? nil : (question, NSRange(location: range.location, length: value.utf16.count), separator, choices)
        composer.scrollRangeToVisible(composer.selectedRange())
        return choices
    }
    private func showAttachmentMenu() {
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem(L10n.tr("添加图片…"), symbol: "photo") { [weak self] in self?.pickImages() })
        menu.addItem(ClosureMenuItem(L10n.tr("加入 Agent 上下文"), symbol: "doc.text", enabled: currentContext?() != nil) { [weak self] in self?.attachContext() })
        popUp(menu, from: attachButton)
    }
    private func pickImages() {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ComposerImage.Source.formats
        panel.allowsMultipleSelection = true; panel.canChooseDirectories = false
        panel.beginSheetModal(for: window) { [weak self] result in
            if result == .OK { self?.addImages(panel.urls.map(ComposerImage.Source.file)) }
        }
    }
    private func addImages(_ sources: [ComposerImage.Source]) {
        guard let provider = activeChat?.provider, !sources.isEmpty else { return }
        let session = current
        let count = session.images.count + session.pendingImages
        guard count + sources.count <= 8 else { onError?(L10n.tr("每条消息最多添加 8 张图片。")); return }
        session.pendingImages += sources.count
        hint.stringValue = L10n.tr("正在载入图片…"); focusComposer()
        imageQueue.async { [weak self, weak session] in
            let images = sources.compactMap { source in autoreleasepool { source.load() } }
            DispatchQueue.main.async {
                guard let self, let session, self.conversations.contains(where: { $0 === session }) else { return }
                session.pendingImages -= sources.count
                session.images.append(contentsOf: images)
                if self.activeChat === session.view {
                    self.updateImageStrip()
                    if session.pendingImages == 0 {
                        self.hint.stringValue = self.activeChat?.running == true ?
                            L10n.tr("\(provider.rawValue) 正在工作 · 可在对话里点停止") : self.idleHint(provider)
                    }
                }
                if images.count != sources.count { self.onError?(L10n.tr("部分图片无法读取，请换用 PNG 或 JPEG 文件。")) }
            }
        }
    }
    private func updateImageStrip() {
        if let imageStrip {
            cardStack.removeArrangedSubview(imageStrip); imageStrip.removeFromSuperview()
            self.imageStrip = nil
        }
        guard activeChat != nil, !current.images.isEmpty else { return }
        let session = current
        let strip = AgentImageStrip(previews: session.images.map(\.preview)) { [weak self, weak session] index in
            guard let self, let session, session === self.current, session.images.indices.contains(index) else { return }
            session.images.remove(at: index); self.updateImageStrip()
        }
        cardStack.insertArrangedSubview(strip, at: 1)
        strip.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true
        imageStrip = strip
    }
    private func buildRail() {
        rail.fill = Theme.base; rail.isHidden = true; rail.translatesAutoresizingMaskIntoConstraints = false; addSubview(rail)
        NSLayoutConstraint.activate([rail.topAnchor.constraint(equalTo: topAnchor), rail.bottomAnchor.constraint(equalTo: bottomAnchor), rail.leadingAnchor.constraint(equalTo: leadingAnchor), rail.trailingAnchor.constraint(equalTo: trailingAnchor)])
        let expand = ActionButton("", symbol: "chevron.left.2") { [weak self] in self?.onFold?(false) }; expand.toolTip = L10n.tr("展开 Agent 面板  ⌘J")
        railStack.addArrangedSubview(expand); railStack.setCustomSpacing(10, after: expand)
        for (name, symbol, label) in Self.tabs {
            let title = name == "Output" ? L10n.tr("编译与 Git 输出") : label
            let button = ActionButton("", symbol: symbol) { [weak self] in self?.onFold?(false); self?.select(name) }
            if let logo = AgentLogo.image(for: name, side: 20) { button.image = logo }
            button.toolTip = L10n.tr("展开并打开 \(title)"); button.setAccessibilityLabel(title); railButtons[name] = button; railStack.addArrangedSubview(button)
        }
        railStack.spacing = 4; railStack.translatesAutoresizingMaskIntoConstraints = false; rail.addSubview(railStack)
    }
    /// Shows the rail instead of the panel. `horizontal` lays the buttons in a row (bottom dock).
    func setFolded(_ folded: Bool, horizontal: Bool) {
        rail.isHidden = !folded
        for view in subviews where view !== rail { view.isHidden = folded }
        if !folded, activeChat != nil { current.unread = false }
        updateSessions()
        if !folded { updateComposerMode(); if let terminal = terminals[active] { window?.makeFirstResponder(terminal) }; return }
        NSLayoutConstraint.deactivate(railConstraints)
        railStack.orientation = horizontal ? .horizontal : .vertical
        railConstraints = horizontal ? [railStack.leadingAnchor.constraint(equalTo: rail.leadingAnchor, constant: 8), railStack.centerYAnchor.constraint(equalTo: rail.centerYAnchor)]
                                     : [railStack.topAnchor.constraint(equalTo: rail.topAnchor, constant: 8), railStack.centerXAnchor.constraint(equalTo: rail.centerXAnchor)]
        NSLayoutConstraint.activate(railConstraints); updateRail()
    }
    /// Tabs with a live session are tinted so a folded panel still shows what is running.
    private func updateRail() {
        for (name, button) in railButtons {
            let running = chats.contains { $0.provider.tabName == name && !$0.isEmpty } || terminals[name] != nil
            button.contentTintColor = running ? Theme.accent : Theme.muted
            // Logos keep their own colours, so idle ones are dimmed instead of tinted.
            if AgentLogo.image(for: name, side: 20) != nil { button.alphaValue = running ? 1 : 0.5 }
        }
    }
    /// The full composer starts sessions. Once an agent CLI is showing, its own prompt takes over
    /// and only the context row remains; the shell and the build output need neither.
    private func updateComposerMode() {
        let agentRunning = AgentProvider(rawValue: active) != nil && terminals[active] != nil
        let hidden = active == "Shell" || active == "Output"
        composerCard.isHidden = hidden || !rail.isHidden; updateRail()
        usageView.isHidden = composerCard.isHidden || activeChat == nil || activeChat?.provider == .antigravity
        sandboxButton.isHidden = activeChat == nil
        composerScroll.isHidden = agentRunning; composerTools.isHidden = agentRunning; compactAttach.isHidden = !agentRunning
        placeholder.isHidden = agentRunning || !composer.string.isEmpty
    }
    func textDidChange(_ notification: Notification) {
        if notification.object as? NSTextView === composer {
            activeChat?.clearChoices(); current.answer = nil
        }
        placeholder.isHidden = composerScroll.isHidden || !composer.string.isEmpty
        guard let layout = composer.layoutManager, let container = composer.textContainer else { return }
        layout.ensureLayout(for: container)
        composerHeight.constant = min(max(22, layout.usedRect(for: container).height + 4), 112)
    }
    func configure(project: URL, tools: Toolchain) {
        cancelQuotaReads(); quotaSnapshots.removeAll(); lastQuotaAttempts.removeAll()
        self.project = project; self.tools = tools
        chats.forEach { $0.configureUsage(environment: tools.environment) }
        clearAgyModels()
        if activeChat?.provider == .antigravity { loadAgyModels(); showChatOrEmpty() }
        updateModelButton()
        quotaTimer?.invalidate()
        quotaTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self else { return }; self.updateUsage()
            if self.window?.isVisible == true, self.rail.isHidden, self.activeChat != nil { self.refreshUsage() }
        }
        refreshUsage()
    }
    private func cancelQuotaReads() { quotaClients.values.forEach { $0.cancel() }; quotaClients.removeAll(); quotaFailures.removeAll() }
    private func updateUsage() {
        guard let chat = activeChat else { return }
        let provider = chat.provider, polled = quotaSnapshots[provider]
        var quota = [polled, chat.quota].compactMap { $0 }.max { $0.observedAt < $1.observedAt }
        // Claude's stream often reports only a status; keep the polled windows unless it carries a number or a refusal.
        if provider == .claude, let event = chat.quota, quota == event, let polled,
           event.windows.allSatisfy({ $0.usedPercent == nil }), event.status != "rejected", event.status != "credits_required" { quota = polled }
        usageView.update(provider: provider, context: chat.contextUsage, quota: quota,
                         refreshing: quotaClients[provider] != nil, failed: quotaFailures.contains(provider))
    }
    private func refreshUsage(force: Bool = false) {
        activeChat?.refreshContextUsage(force: force)
        guard let provider = activeChat?.provider, quotaClients[provider] == nil,
              force || Date().timeIntervalSince(lastQuotaAttempts[provider] ?? .distantPast) >= 60,
              force || window?.isVisible == true,
              let project, let tools, let executable = tools[provider.executableName] else { updateUsage(); return }
        let read: () throws -> AgentQuotaSnapshot?, client: AgentQuotaClient
        switch provider {
        case .codex: let codex = CodexQuotaClient(); client = codex; read = { try codex.read(executable: executable, environment: tools.environment, directory: project) }
        case .claude: let claude = ClaudeQuotaClient(); client = claude; read = { try claude.read(executable: executable, environment: tools.environment, directory: project) }
        case .antigravity: updateUsage(); return
        }
        quotaClients[provider] = client; lastQuotaAttempts[provider] = Date(); quotaFailures.remove(provider); updateUsage()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Result { try read() }
            DispatchQueue.main.async {
                guard let self, self.quotaClients[provider] === client else { return }
                self.quotaClients[provider] = nil
                switch result {
                case .success(let snapshot): self.quotaSnapshots[provider] = snapshot
                case .failure: self.quotaFailures.insert(provider)
                }
                self.updateUsage()
            }
        }
    }
    deinit { quotaTimer?.invalidate(); quotaClients.values.forEach { $0.cancel() }; agyModelReader?.cancel() }
    /// The conversation tab shows the start page until the first message.
    private func showChatOrEmpty() {
        guard let view = activeChat else { return }
        if view.isEmpty { showEmpty() }
        else if view.superview !== content { content.subviews.forEach { $0.removeFromSuperview() }; content.pin(view) }
    }
    private func showSandboxMenu() {
        let menu = NSMenu()
        for mode in CodexSandbox.allCases {
            let item = ClosureMenuItem(mode.title, checked: mode == sandbox) { [weak self] in
                guard let self else { return }
                self.current.sandbox = mode; UserDefaults.standard.set(mode.rawValue, forKey: self.current.sandboxKey); self.sandboxButton.setTitle(mode.title)
            }
            let detail: String
            switch selectedProvider {
            case .codex: detail = mode.detail
            case .claude: detail = ClaudeRequest.detail(for: mode)
            case .antigravity: detail = AntigravityRequest.detail(for: mode)
            }
            item.toolTip = detail
            if #available(macOS 14.4, *) { item.subtitle = detail }
            menu.addItem(item)
        }
        popUp(menu, from: sandboxButton)
    }
    /// The active agent's start page, or a notice when a CLI could not start.
    func showEmpty() {
        let isChat = activeChat != nil, agent = activeChat?.provider.rawValue ?? active
        if let logo = AgentLogo.image(for: active, side: 56) { emptyIcon.image = logo; emptyIcon.contentTintColor = nil; emptyTile.fill = nil }
        else { emptyIcon.image = Theme.symbol(isChat ? "sparkles" : "terminal", size: 24, weight: .semibold); emptyIcon.contentTintColor = Theme.accent; emptyTile.fill = Theme.accent.withAlphaComponent(0.18) }
        emptyTitle.stringValue = isChat ? L10n.tr("和 \(agent) 一起写作") : L10n.tr("\(active) 未就绪")
        if activeChat?.provider == .antigravity, let tools, tools["agy"] == nil {
            emptyDescription.stringValue = L10n.tr("请安装 Antigravity CLI，在终端运行 agy 登录，然后在「工作区 → 本机工具」中重新检测。")
        } else if activeChat?.provider == .antigravity, agyNeedsLogin {
            emptyDescription.stringValue = L10n.tr("请先在终端运行 agy 登录 Antigravity，再重试。")
        } else {
            emptyDescription.stringValue = isChat ? L10n.tr("在下方输入要做的事，\(agent) 会在当前项目里阅读、修改文件并运行命令。") : L10n.tr("请先在本机安装并登录对应的命令行工具，然后在「工作区」菜单重新检测工具。")
        }
        suggestions?.isHidden = !isChat
        content.subviews.forEach { $0.removeFromSuperview() }; empty.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(empty)
        switcher.selected = tabNames.firstIndex(of: active) ?? -1
        NSLayoutConstraint.activate([empty.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16), empty.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16), empty.centerYAnchor.constraint(equalTo: content.centerYAnchor)])
        needsLayout = true
    }
    /// Pin the source without replacing a draft or starting an agent turn.
    func attach(_ context: AgentSourceContext) {
        selectConversation()
        attachedContext = context; includeContext = true; updateContextChip(); focusComposer()
        hint.stringValue = L10n.tr("上下文已加入 · 输入消息后发送")
    }
    private func selectConversation() {
        if activeChat == nil { select(selectedProvider.tabName) }
    }
    /// An explicit selection is the complete proofreading scope. Leave the current draft intact.
    @discardableResult func proofread(_ context: AgentSourceContext) -> Bool {
        guard context.canProofread else { return false }
        selectConversation()
        let display = L10n.tr("校对选中文字") + " · " + context.reference
        return sendAgent(prompt: context.proofreadingPrompt, display: display, sandbox: .readOnly)
    }
    /// Shared dispatch keeps provider, availability and busy handling consistent for quick actions.
    @discardableResult private func sendAgent(prompt: String, display: String, sandbox: CodexSandbox, images: [ComposerImage] = [], title: String? = nil) -> Bool {
        guard let chat = activeChat else { return false }
        let provider = chat.provider, agent = provider.rawValue
        guard !chat.running else { hint.stringValue = L10n.tr("\(agent) 还在处理上一条 · 等它完成或先点停止"); return false }
        guard let project else { hint.stringValue = L10n.tr("请先打开一个项目"); return false }
        guard let tools else { hint.stringValue = L10n.tr("正在检测本机工具，请稍候。"); return false }
        guard let executable = tools[provider.executableName] else { onError?(L10n.tr("未检测到 \(provider.executableName)。请先安装并登录 \(agent) CLI，然后在「工作区」菜单重新检测工具。")); return false }
        let configuration = current.configuration
        if !images.isEmpty, availableModels(for: provider).first(where: { $0.id == configuration.model })?.supportsImages == false {
            onError?(L10n.tr("当前模型不支持图片。请切换模型或移除图片。")); return false
        }
        let sent = chat.send(prompt: prompt, display: display, executable: executable, directory: project, environment: tools.environment,
                             configuration: configuration, sandbox: sandbox, images: images)
        if sent, current.title == nil {
            current.title = (title ?? display).split(maxSplits: 1, whereSeparator: \.isNewline).first.map { String($0.prefix(120)) }
            updateSessions()
        }
        return sent
    }
    /// Sends the composer text to the current native conversation.
    @objc private func sendPrompt() {
        let text = composer.string.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\u{1b}", with: "")
        guard current.pendingImages == 0 else { hint.stringValue = L10n.tr("正在载入图片…"); return }
        let images = current.images
        guard !text.isEmpty || !images.isEmpty else { return }
        selectConversation()
        let context = includeContext ? (attachedContext ?? currentContext?()) : nil
        let message = text.isEmpty ? L10n.tr("请查看并说明所附图片。") : text
        let prompt = context.map { $0.excerpt.replacingOccurrences(of: "\u{1b}", with: "") + "\n\n" + message } ?? message
        // Keep the attachment visible in the transcript, so the scope is clear after switching files.
        let display = context.map { $0.reference + "\n\n" + message } ?? message
        guard sendAgent(prompt: prompt, display: display, sandbox: sandbox, images: images, title: message) else { return }
        current.images.removeAll(); updateImageStrip()
        attachedContext = nil; updateContextChip(); setComposer("")
    }
    func select(_ requested: String) {
        // "Codex" is the conversation tab; there is no separate Codex terminal.
        let name = requested == "Codex" ? "Agent" : requested
        if let provider = AgentProvider.allCases.first(where: { $0.tabName == name }) { selectedProvider = provider }
        active = name
        defer { updateComposerMode(); updateImageStrip(); updateSessions() }
        switcher.selected = tabNames.firstIndex(of: name) ?? -1
        content.subviews.forEach { $0.removeFromSuperview() }
        if let view = activeChat {
            current.unread = false
            if composerScroll.documentView !== composer {
                let focused = window?.firstResponder === composerScroll.documentView
                composerScroll.documentView = composer
                textDidChange(Notification(name: NSText.didChangeNotification))
                if focused { focusComposer() }
            }
            updateContextChip(); sandboxButton.setTitle(sandbox.title)
            if selectedProvider == .antigravity { loadAgyModels() }
            updateModelButton(); showChatOrEmpty()
            hint.stringValue = view.running ? L10n.tr("\(view.provider.rawValue) 正在工作 · 可在对话里点停止") : idleHint(view.provider)
            refreshUsage(); return
        }
        if name == "Output" { content.pin(logScroll); hint.stringValue = L10n.tr("编译与 Git 输出 · 双击错误定位"); return }
        guard let project, let tools else { showEmpty(); onError?(L10n.tr("正在检测本机工具，请稍候。")); return }
        if let existing = terminals[name] { content.pin(existing, inset: 10); window?.makeFirstResponder(existing); hint.stringValue = "\(name) · \(project.lastPathComponent)"; return }
        let binary = name == "Shell" ? (tools.environment["SHELL"] ?? "/bin/zsh") : tools[name.lowercased()]
        guard let binary else { showEmpty(); onError?(L10n.tr("未检测到 \(name)。请先在本机安装对应 CLI，然后在“工作区”菜单重新检测工具。")); return }
        var options = TerminalOptions.default; options.scrollback = 2000
        let args: [String]
        do { args = name == "Shell" ? ["-l"] : try current.configuration.arguments(for: selectedProvider) }
        catch { showEmpty(); onError?(error.localizedDescription); return }
        let terminal = AdaptiveTerminal(frame: NSRect(x: 0, y: 0, width: max(240, content.bounds.width), height: max(100, content.bounds.height)), font: .monospacedSystemFont(ofSize: 12, weight: .regular), options: options)
        terminal.processDelegate = self; terminal.optionAsMetaKey = false; terminal.updateColors()
        terminals[name] = terminal; content.pin(terminal, inset: 10); content.layoutSubtreeIfNeeded()
        terminal.startProcess(executable: binary, args: args, environment: tools.environment.map { "\($0.key)=\($0.value)" }, currentDirectory: project.path)
        window?.makeFirstResponder(terminal); hint.stringValue = "\(name) · \(project.lastPathComponent)"
    }
    private static func effortTitle(_ value: String) -> String {
        ["": L10n.tr("CLI 默认"), "none": L10n.tr("无 · none"), "minimal": L10n.tr("最少 · minimal"), "low": L10n.tr("低 · low"), "medium": L10n.tr("中 · medium"), "high": L10n.tr("高 · high"), "xhigh": L10n.tr("极高 · xhigh"), "max": L10n.tr("最大 · max"), "ultra": L10n.tr("超高 · ultra"), "persistent": L10n.tr("持续 · persistent")][value] ?? value
    }
    private func clearAgyModels() {
        agyModelReader?.cancel(); agyModelReader = nil; agyModels.removeAll(); agyNeedsLogin = false
    }
    private func loadAgyModels() {
        guard agyModels.isEmpty, agyModelReader == nil, let project, let tools, let executable = tools["agy"] else { return }
        let reader = ProcessRunner(); agyModelReader = reader
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = try? reader.run(executable, ["models"], directory: project, environment: tools.environment, timeout: 15)
            let models = result?.succeeded == true ? AgentConfiguration.antigravityModels(from: result?.output ?? "") : []
            let needsLogin = result?.output.localizedCaseInsensitiveContains("please sign in") == true
            DispatchQueue.main.async {
                guard let self, self.agyModelReader === reader else { return }
                self.agyModelReader = nil; self.agyModels = models; self.agyNeedsLogin = needsLogin
                if self.selectedProvider == .antigravity { self.updateModelButton() }
                if self.activeChat?.provider == .antigravity, self.activeChat?.isEmpty == true { self.showEmpty() }
            }
        }
    }
    func availableModels(for provider: AgentProvider) -> [AgentModel] {
        switch provider {
        case .codex:
            let home = tools?.environment["CODEX_HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
            let data = try? Data(contentsOf: URL(fileURLWithPath: home).appendingPathComponent("models_cache.json"))
            return AgentConfiguration.codexModels(from: data ?? Data(), includeAstraFallback: true)
        case .claude: return ["opus", "sonnet", "haiku"].map { AgentModel(id: $0, name: $0.capitalized, efforts: provider.efforts) }
        case .antigravity: return agyModels
        }
    }
    private func efforts(for provider: AgentProvider, model: String) -> [String] {
        availableModels(for: provider).first { $0.id == model }?.efforts ?? provider.efforts
    }
    private func updateModelButton() {
        var config = current.configuration
        let model = availableModels(for: selectedProvider).first { $0.id == config.model }
        // The CLI's model list can change or arrive after restoring the saved selection.
        if !config.effort.isEmpty, !(model?.efforts ?? selectedProvider.efforts).contains(config.effort) {
            config.effort = ""; current.configuration = config
            UserDefaults.standard.removeObject(forKey: "agent.\(selectedProvider.rawValue).effort")
        }
        let name = model?.name ?? config.model
        let defaultTitle = selectedProvider == .antigravity ? L10n.tr("CLI 默认") : L10n.tr("\(selectedProvider.rawValue) 默认")
        modelButton.setTitle(config.model.isEmpty ? defaultTitle : name)
        modelButton.toolTip = config.model.isEmpty ? L10n.tr("选择模型") : config.model
        effortButton.isEnabled = model?.efforts.isEmpty != true
        updateEffortTitle()
    }
    private func updateEffortTitle() {
        let level = current.configuration.effort
        let value = effortButton.isEnabled ? (level.isEmpty ? L10n.tr("默认") : Self.effortTitle(level).components(separatedBy: " · ")[0]) : L10n.tr("固定")
        let label = L10n.tr("思考 · \(value)")
        effortButton.setTitle(compactEffort ? (level.isEmpty && effortButton.isEnabled ? L10n.tr("思考") : value) : label)
        effortButton.toolTip = effortButton.isEnabled ? L10n.tr("选择思考强度") + " · " + Self.effortTitle(level) : L10n.tr("此模型不支持调整思考强度")
        effortButton.setAccessibilityLabel(effortButton.toolTip)
    }
    /// Pops a picker upward from a composer button without pre-highlighting any row.
    private func popUp(_ menu: NSMenu, from button: NSButton) {
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -(menu.size.height + 6)), in: button)
    }
    private func menuHeader(_ title: String) -> NSMenuItem {
        if #available(macOS 14.0, *) { return NSMenuItem.sectionHeader(title: title) }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""); item.isEnabled = false; return item
    }
    private func showModelMenu() {
        let provider = selectedProvider; let current = self.current.configuration.model
        let models = availableModels(for: provider)
        let menu = NSMenu(); menu.autoenablesItems = false; menu.addItem(menuHeader(L10n.tr("\(provider.rawValue) 模型")))
        func add(_ title: String, _ id: String) {
            let item = NSMenuItem(title: title, action: #selector(modelPicked(_:)), keyEquivalent: ""); item.target = self
            item.representedObject = id; item.state = id == current ? .on : .off; menu.addItem(item)
        }
        add(L10n.tr("CLI 默认"), "")
        if provider == .antigravity, models.isEmpty, tools?["agy"] != nil {
            if agyModelReader != nil { menu.addItem(menuHeader(L10n.tr("正在读取 agy 模型…"))) }
            else { menu.addItem(ClosureMenuItem(L10n.tr("重新读取 agy 模型")) { [weak self] in self?.loadAgyModels() }) }
        }
        for model in models { add(model.name, model.id) }
        if !current.isEmpty, !models.contains(where: { $0.id == current }) { add(current, current) }
        menu.addItem(.separator())
        let custom = NSMenuItem(title: L10n.tr("自定义模型 ID…"), action: #selector(customModel), keyEquivalent: ""); custom.target = self; menu.addItem(custom)
        let effort = NSMenuItem(title: L10n.tr("思考强度"), action: nil, keyEquivalent: "")
        effort.submenu = effortMenu(); effort.isEnabled = effortButton.isEnabled
        menu.addItem(effort)
        addRestartItem(to: menu, provider: provider)
        popUp(menu, from: modelButton)
    }
    func effortMenu() -> NSMenu {
        let provider = selectedProvider; let config = current.configuration
        let menu = NSMenu(); menu.autoenablesItems = false; menu.addItem(menuHeader(L10n.tr("思考强度")))
        for level in [""] + efforts(for: provider, model: config.model) {
            let item = NSMenuItem(title: Self.effortTitle(level), action: #selector(effortPicked(_:)), keyEquivalent: ""); item.target = self
            item.representedObject = level; item.state = level == config.effort ? .on : .off; menu.addItem(item)
        }
        return menu
    }
    private func showEffortMenu() {
        let menu = effortMenu()
        addRestartItem(to: menu, provider: selectedProvider)
        popUp(menu, from: effortButton)
    }
    private func addRestartItem(to menu: NSMenu, provider: AgentProvider) {
        guard chats.contains(where: { $0.provider == provider && !$0.isEmpty }) else { return }
        menu.addItem(.separator())
        let restart = NSMenuItem(title: L10n.tr("用当前配置新建会话"), action: #selector(restartSession), keyEquivalent: ""); restart.target = self; menu.addItem(restart)
    }
    @objc private func modelPicked(_ item: NSMenuItem) {
        var config = current.configuration
        config.model = item.representedObject as? String ?? ""
        apply(config)
    }
    @objc private func effortPicked(_ item: NSMenuItem) {
        var config = current.configuration
        config.effort = item.representedObject as? String ?? ""; apply(config)
    }
    @objc private func customModel() {
        guard let window else { return }
        let alert = NSAlert(); alert.messageText = L10n.tr("自定义 \(selectedProvider.rawValue) 模型"); alert.informativeText = L10n.tr("输入 CLI 支持的模型 ID。")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24)); field.stringValue = current.configuration.model; field.placeholderString = L10n.tr("模型 ID")
        alert.accessoryView = field; alert.addButton(withTitle: L10n.tr("使用")); alert.addButton(withTitle: L10n.tr("取消")); alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            var config = self.current.configuration
            config.model = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines); self.apply(config)
        }
    }
    @objc private func restartSession() { newSession(provider: selectedProvider) }
    private func apply(_ config: AgentConfiguration) {
        let provider = selectedProvider
        do { _ = try config.arguments(for: provider) } catch { onError?(error.localizedDescription); return }
        current.configuration = config
        UserDefaults.standard.set(config.model, forKey: "agent.\(provider.rawValue).model"); UserDefaults.standard.set(config.effort, forKey: "agent.\(provider.rawValue).effort")
        updateModelButton()
        hint.stringValue = L10n.tr("配置已更新 · 下一条消息生效")
    }
    // MARK: History
    /// Lists this project's past conversations, newest first, to resume one.
    private func showHistory() {
        guard let project else { hint.stringValue = L10n.tr("正在检测本机工具，请稍候"); return }
        let codexHome = tools?.environment["CODEX_HOME"]
        hint.stringValue = L10n.tr("正在读取会话历史…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let groups = AgentProvider.allCases.map { ($0, AgentHistory.sessions(for: $0, project: project, codexHome: codexHome)) }
            DispatchQueue.main.async {
                guard let self, self.project == project else { return }
                let menu = NSMenu(); menu.autoenablesItems = false
                let formatter = RelativeDateTimeFormatter(); formatter.unitsStyle = .short; formatter.locale = L10n.locale
                self.history = groups.flatMap(\.1)
                var index = 0
                for (provider, sessions) in groups {
                    if menu.numberOfItems > 0 { menu.addItem(.separator()) }
                    menu.addItem(self.menuHeader(L10n.tr("\(provider.rawValue) · 此项目")))
                    if sessions.isEmpty {
                        let none = NSMenuItem(title: L10n.tr("还没有会话记录"), action: nil, keyEquivalent: ""); none.isEnabled = false; menu.addItem(none)
                    }
                    for session in sessions {
                        let when = session.date == .distantPast ? String(session.id.prefix(8)) : formatter.localizedString(for: session.date, relativeTo: Date())
                        // Keep the menu about as wide as the panel; the full prompt stays in the tooltip.
                        let short = session.title.count > 26 ? String(session.title.prefix(26)) + "…" : session.title
                        let item = NSMenuItem(title: short, action: #selector(self.historyPicked(_:)), keyEquivalent: ""); item.target = self; item.tag = index
                        if #available(macOS 14.4, *) { item.subtitle = when } else { item.title = short + "  ·  " + when }
                        item.toolTip = session.title; menu.addItem(item); index += 1
                    }
                }
                let count = self.history.count
                self.hint.stringValue = count == 0 ? L10n.tr("此项目还没有会话记录") : L10n.tr("共 \(count) 个最近会话 · 选择以恢复")
                menu.popUp(positioning: nil, at: NSPoint(x: self.historyButton.bounds.width - menu.size.width, y: self.historyButton.bounds.height + 6), in: self.historyButton)
            }
        }
    }
    @objc private func historyPicked(_ item: NSMenuItem) {
        guard history.indices.contains(item.tag) else { return }
        let session = history[item.tag]
        newSession(provider: session.provider, resume: session)
    }
    func newSession(provider: AgentProvider? = nil, resume: AgentSession? = nil) {
        if let target = resume?.provider ?? provider ?? (active == "Shell" ? nil : selectedProvider) {
            if let resume, let existing = conversations.first(where: { $0.provider == target && $0.view.thread == resume.id }) {
                activate(existing)
                return
            }
            // A fresh tab has its own CLI process. Never reset or stop the outgoing one.
            let session: AgentConversation
            if resume != nil, let blank = selected[target], !blank.keepOpen, blank.view.isEmpty, !blank.hasDraft {
                session = blank
            } else {
                if resume == nil { selected[target]?.keepOpen = true }
                session = createConversation(target)
            }
            if let resume {
                session.title = resume.title
                session.view.resume(resume, project: project)
            }
            activate(session)
            return
        }
        let name = "Shell"
        let launch = { [weak self] in
            guard let self else { return }
            if let old = self.terminals.removeValue(forKey: name) { old.processDelegate = nil; old.terminate() }
            self.select(name)
        }
        if terminals[name] != nil, let window {
            let alert = NSAlert(); alert.messageText = L10n.tr("结束当前 \(name) 会话并新建？")
            alert.addButton(withTitle: L10n.tr("新建会话")); alert.addButton(withTitle: L10n.tr("取消"))
            alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { launch() } }
        } else { launch() }
    }
    private func rename(_ session: AgentConversation) {
        guard let window else { return }
        let alert = NSAlert(); alert.messageText = L10n.tr("重命名会话…")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = session.name
        alert.accessoryView = field; alert.window.initialFirstResponder = field
        alert.addButton(withTitle: L10n.tr("保存")); alert.addButton(withTitle: L10n.tr("取消"))
        alert.beginSheetModal(for: window) { [weak self, weak session] result in
            let title = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard result == .alertFirstButtonReturn, let session, !title.isEmpty else { return }
            session.title = String(title.prefix(120)); session.keepOpen = true
            self?.updateSessions()
        }
    }

    private func requestClose(_ session: AgentConversation) {
        guard session.view.running || session.hasDraft else { closeSession(session); return }
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = L10n.tr("关闭“\(session.name)”？")
        alert.informativeText = [session.view.running ? L10n.tr("此会话正在运行，关闭会停止当前任务。") : nil,
                                 session.hasDraft ? L10n.tr("未发送的草稿和附件将被丢弃。") : nil].compactMap { $0 }.joined(separator: "\n")
        alert.addButton(withTitle: L10n.tr("取消")); alert.addButton(withTitle: L10n.tr("关闭会话"))
        alert.beginSheetModal(for: window) { [weak self, weak session] result in
            if result == .alertSecondButtonReturn, let session { self?.closeSession(session) }
        }
    }

    private func closeSession(_ session: AgentConversation) {
        guard let index = conversations.firstIndex(where: { $0 === session }) else { return }
        let wasActive = activeChat === session.view
        conversations.remove(at: index)
        if selected[session.provider] === session {
            selected[session.provider] = conversations.last { $0.provider == session.provider }
        }
        discard(session)
        if wasActive {
            if let next = selected[session.provider] ?? conversations.last(where: { $0.keepOpen || !$0.view.isEmpty || $0.hasDraft }) {
                activate(next)
            } else { select(session.provider.tabName) }
        } else { updateSessions(); updateRail() }
    }
    private func discard(_ session: AgentConversation) {
        session.view.onChange = nil; session.view.onUsageChange = nil
        session.view.reset()
        session.composer.delegate = nil
    }
    private func attachContext() {
        guard let context = currentContext?() else { return }
        attach(context)
    }
    func stopActive() {
        if let activeChat { activeChat.stop(); return }
        guard let terminal = terminals.removeValue(forKey: active) else { return }
        terminal.processDelegate = nil; terminal.terminate(); select("Agent")
        hint.stringValue = L10n.tr("会话已结束 · 点击标签重新启动")
    }
    func stopAll() {
        quotaTimer?.invalidate(); quotaTimer = nil; cancelQuotaReads(); clearAgyModels()
        quotaSnapshots.removeAll(); project = nil; tools = nil
        for terminal in terminals.values { terminal.processDelegate = nil; terminal.terminate() }
        terminals.removeAll(); logView.string = ""
        conversations.forEach(discard)
        conversations.removeAll(); selected.removeAll(); nextNumber.removeAll(); history.removeAll()
        select("Agent")
    }
    func append(_ text: String) {
        let storage = logView.textStorage!
        storage.append(NSAttributedString(string: text, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular), .foregroundColor: Theme.muted]))
        if storage.length > 350_000 { storage.deleteCharacters(in: NSRange(location: 0, length: storage.length - 300_000)) }
        logView.scrollToEndOfDocument(nil)
    }
    /// Selects the last occurrence of `text` in the build log and scrolls it into view.
    @discardableResult func revealInLog(_ text: String) -> Bool {
        let range = (logView.string as NSString).range(of: text, options: .backwards)
        guard range.location != NSNotFound else { logView.scrollToEndOfDocument(nil); return false }
        logView.setSelectedRange(range); logView.scrollRangeToVisible(range); logView.showFindIndicator(for: range)
        return true
    }
    @objc func logClicked(_ recognizer: NSClickGestureRecognizer) {
        let position = logView.characterIndexForInsertion(at: recognizer.location(in: logView))
        let text = logView.string as NSString
        let line = text.substring(with: text.lineRange(for: NSRange(location: min(position, text.length), length: 0)))
        if let diagnostic = TeXDiagnostic.parse(line).first { onDiagnostic?(diagnostic.file, diagnostic.line) }
    }
    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func processTerminated(source: TerminalView, exitCode: Int32?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let entry = self.terminals.first(where: { $0.value === source }) else { return }
            self.terminals.removeValue(forKey: entry.key); self.updateComposerMode()
            if self.active == entry.key { self.hint.stringValue = L10n.tr("\(entry.key) 已退出（\(exitCode ?? -1)）· 点击标签重启") }
        }
    }
}
