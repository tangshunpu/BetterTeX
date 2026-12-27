import AppKit
import BetterTeXCore

/// An open tab owns its CLI turn and composer, even when neither view is on screen.
@MainActor final class AgentConversation {
    let view: AgentChatView
    let composer = ComposerTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 22))
    var provider: AgentProvider { view.provider }
    let number: Int
    var title: String?
    var keepOpen = false
    var unread = false
    var wasRunning = false
    var images: [ComposerImage] = []
    var pendingImages = 0
    var includeContext = true
    var attachment: AgentSourceContext?
    var answer: (question: AgentQuestion, range: NSRange, separator: String, choices: [String])?
    var configuration: AgentConfiguration
    var sandbox: CodexSandbox = .workspaceWrite
    var sandboxKey: String { provider == .antigravity ? "agent.agy.sandbox" : "agent.codex.sandbox" }

    init(provider: AgentProvider, number: Int) {
        self.number = number
        view = AgentChatView(provider: provider)
        let defaults = UserDefaults.standard
        configuration = AgentConfiguration(model: defaults.string(forKey: "agent.\(provider.rawValue).model") ?? "",
                                           effort: defaults.string(forKey: "agent.\(provider.rawValue).effort") ?? "")
        sandbox = CodexSandbox(rawValue: defaults.string(forKey: sandboxKey) ?? "") ?? .workspaceWrite
    }

    var hasDraft: Bool { !composer.string.isEmpty || !images.isEmpty || pendingImages > 0 || attachment != nil }
    var name: String { title ?? "\(provider.rawValue) \(number)" }
    var status: String {
        if view.running { return L10n.tr("运行中") }
        if unread { return L10n.tr("有新消息") }
        return hasDraft ? L10n.tr("有草稿") : L10n.tr("空闲")
    }
}

/// A short row of directly selectable tabs. The menu also reaches offscreen conversations.
final class AgentSessionBar: Surface {
    var onSelect: ((AgentConversation) -> Void)?
    var onClose: ((AgentConversation) -> Void)?
    var onRename: ((AgentConversation) -> Void)?
    private let list = NSButton(title: "", target: nil, action: nil)
    private var tabs: [Chip] = []
    private var conversations: [AgentConversation] = []
    private weak var selected: AgentConversation?

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill = Theme.base; bottomLine = true
        list.isBordered = false; list.imagePosition = .imageRight
        list.image = Theme.symbol("chevron.down", size: 10, weight: .semibold)
        list.target = self; list.action = #selector(showList)
        list.toolTip = L10n.tr("切换会话") + "  ⌃Tab / ⌃⇧Tab"; list.setAccessibilityLabel(list.toolTip)
        addSubview(list)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ sessions: [AgentConversation], selected: AgentConversation?) {
        self.selected = selected; conversations = sessions
        tabs.forEach { $0.removeFromSuperview() }
        tabs = sessions.map { session in
            let active = session === selected
            let chip = Chip(fill: active ? Theme.accent.withAlphaComponent(0.14) : Theme.fillSoft, radius: 7)
            // Hidden overflow tabs still need a nonzero width for their internal constraints.
            chip.frame = NSRect(x: 0, y: 0, width: 110, height: 27)
            let button = RowButton(height: 26) { [weak self, weak session] in
                if let session { self?.onSelect?(session) }
            }
            button.layer?.cornerRadius = 7
            let name = Theme.label(session.name, size: 12, color: active ? Theme.accent : Theme.text,
                                   weight: active ? .semibold : .regular)
            name.lineBreakMode = .byTruncatingTail; name.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            name.setContentHuggingPriority(.init(1), for: .horizontal)
            let marker: NSView
            if session.view.running {
                let spinner = NSProgressIndicator()
                spinner.style = .spinning; spinner.controlSize = .mini; spinner.startAnimation(nil)
                marker = spinner
            } else {
                let icon = NSImageView()
                icon.image = session.unread ? Theme.symbol("circle.fill", size: 8) :
                    AgentLogo.image(for: session.provider.rawValue, side: 14) ?? Theme.symbol("bubble.left", size: 12)
                if session.unread { icon.contentTintColor = Theme.accent }
                marker = icon
            }
            marker.size(14, 14)
            let row = NSStackView(views: [marker, name]); row.alignment = .centerY; row.spacing = 5
            button.pinRow(row, leading: 7, trailing: 1)
            let detail = "\(session.provider.rawValue) · \(session.name) · \(session.status)"
            button.toolTip = detail; button.setAccessibilityLabel(detail)
            let close = ActionButton("", symbol: "xmark") { [weak self, weak session] in
                if let session { self?.onClose?(session) }
            }
            NSLayoutConstraint.deactivate(close.constraints)
            close.size(18, 18); close.image = Theme.symbol("xmark", size: 9, weight: .semibold)
            close.toolTip = L10n.tr("关闭会话"); close.setAccessibilityLabel(L10n.tr("关闭会话") + " " + session.name)
            let body = NSStackView(views: [button, close]); body.spacing = 1; body.alignment = .centerY
            chip.pinRow(body, leading: 0, trailing: 4)
            addSubview(chip)
            return chip
        }
        let color = sessions.contains(where: { $0.unread }) ? Theme.accent : Theme.muted
        list.attributedTitle = NSAttributedString(string: "\(sessions.count) ", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: color
        ])
        list.contentTintColor = color
        needsLayout = true
    }

    override func layout() {
        super.layout()
        list.frame = NSRect(x: max(0, bounds.width - 47), y: 4, width: 40, height: 28)
        guard !tabs.isEmpty else { return }
        let space = max(0, list.frame.minX - 14)
        let count = min(tabs.count, max(1, Int((space + 5) / 104)))
        let index = conversations.firstIndex { $0 === selected } ?? 0
        let first = min(tabs.count - count, max(0, index - count / 2))
        let width = min(192, floor((space + 5) / CGFloat(count)) - 5)
        for (i, chip) in tabs.enumerated() {
            chip.isHidden = !(first..<(first + count)).contains(i) || width < 60
            if !chip.isHidden { chip.frame = NSRect(x: 10 + CGFloat(i - first) * (width + 5), y: 4, width: width, height: 27) }
        }
    }

    func sessionMenu() -> NSMenu {
        let menu = NSMenu()
        for session in conversations {
            let title = session.name.count > 30 ? String(session.name.prefix(30)) + "…" : session.name
            let item = ClosureMenuItem(title, checked: session === selected) { [weak self, weak session] in
                if let session { self?.onSelect?(session) }
            }
            item.image = AgentLogo.image(for: session.provider.rawValue, side: 16)
            let detail = "\(session.provider.rawValue) · \(session.status)"
            if #available(macOS 14.4, *) { item.subtitle = detail } else { item.title += "  ·  " + detail }
            item.toolTip = session.name
            menu.addItem(item)
        }
        if let selected {
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem(L10n.tr("重命名会话…"), symbol: "pencil") { [weak self] in self?.onRename?(selected) })
            menu.addItem(ClosureMenuItem(L10n.tr("关闭会话"), symbol: "xmark") { [weak self] in self?.onClose?(selected) })
        }
        return menu
    }
    @objc private func showList() {
        let menu = sessionMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: list.bounds.width - menu.size.width, y: list.bounds.height + 5), in: list)
    }
}
