import AppKit
import BetterTeXCore
import ImageIO
import UniformTypeIdentifiers

struct ComposerImage {
    struct Preview {
        let name: String
        let thumbnail: CGImage
    }
    let preview: Preview
    let attachment: AgentImage

    enum Source {
        case file(URL)
        case bitmap(Data)

        static let formats: [UTType] = [.png, .jpeg, .tiff, .heic, .heif, .gif, .webP, .bmp]
        static let pasteTypes: [NSPasteboard.PasteboardType] = [.fileURL, .png, .tiff, .init(UTType.jpeg.identifier)]

        static func read(_ pasteboard: NSPasteboard) -> [Source] {
            let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true,
                .urlReadingContentsConformToTypes: formats.map(\.identifier)]
            if let files = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL], !files.isEmpty {
                return files.map(Source.file)
            }
            if let type = pasteboard.availableType(from: Array(pasteTypes.dropFirst())),
               let data = pasteboard.data(forType: type) { return [.bitmap(data)] }
            return []
        }

        /// Decode off the main thread, honoring camera orientation and bounding memory for large screenshots.
        func load() -> ComposerImage? {
            let source: CGImageSource?, name: String
            switch self {
            case .file(let url):
                guard url.isFileURL, (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
                source = CGImageSourceCreateWithURL(url as CFURL, nil); name = url.lastPathComponent
            case .bitmap(let data):
                source = CGImageSourceCreateWithData(data as CFData, nil); name = L10n.tr("粘贴的图片")
            }
            guard let source, let type = CGImageSourceGetType(source) as String?,
                  UTType(type)?.conforms(to: .image) == true else { return nil }
            func render(_ size: Int) -> CGImage? {
                CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: size
                ] as CFDictionary)
            }
            guard let pixels = render(2560), let thumb = render(144) else { return nil }
            let bitmap = NSBitmapImageRep(cgImage: pixels)
            let attachment: AgentImage
            if type != UTType.jpeg.identifier, let data = bitmap.representation(using: .png, properties: [:]), data.count <= 4_000_000 {
                attachment = AgentImage(data: data, format: .png)
            } else if let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.85]), data.count <= 5_000_000 {
                attachment = AgentImage(data: data, format: .jpeg)
            } else { return nil }
            return ComposerImage(preview: Preview(name: name, thumbnail: thumb), attachment: attachment)
        }
    }
}

/// The whole composer accepts drops, including the margins around its text view.
final class ComposerCard: Chip {
    var onFocus: (() -> Void)?
    var onImages: (([ComposerImage.Source]) -> Void)?
    // Handle unclaimed clicks in the padding without competing with the text view or buttons.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if hit is NSStackView || type(of: hit) == NSView.self { return self }
        return hit
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onFocus?() }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        ComposerImage.Source.read(sender.draggingPasteboard).isEmpty ? [] : .copy
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let sources = ComposerImage.Source.read(sender.draggingPasteboard)
        guard !sources.isEmpty, let onImages else { return false }
        onImages(sources); return true
    }
}

/// Only small previews survive a sent turn. The draft strip additionally has removal buttons.
final class AgentImageStrip: NSScrollView {
    private let tiles = NSStackView()
    private let onRemove: ((Int) -> Void)?
    init(previews: [ComposerImage.Preview], onRemove: ((Int) -> Void)? = nil) {
        self.onRemove = onRemove
        super.init(frame: .zero)
        drawsBackground = false; borderType = .noBorder
        hasHorizontalScroller = true; autohidesScrollers = true; scrollerStyle = .overlay
        tiles.spacing = 6; tiles.alignment = .centerY
        for (index, preview) in previews.enumerated() {
            let tile = Chip(fill: Theme.fillSoft, radius: 8, border: Theme.hairline)
            tile.size(68, 52); tile.layer?.masksToBounds = true
            let view = NSImageView(image: NSImage(cgImage: preview.thumbnail, size: .zero))
            view.imageScaling = .scaleProportionallyUpOrDown; view.toolTip = preview.name
            view.setAccessibilityLabel(preview.name); tile.pin(view, inset: 1)
            if onRemove != nil {
                let remove = NSButton(image: Theme.symbol("xmark.circle.fill", size: 15) ?? NSImage(), target: self, action: #selector(removeImage(_:)))
                remove.tag = index
                remove.isBordered = false; remove.contentTintColor = Theme.text; remove.size(18, 18)
                remove.toolTip = L10n.tr("移除图片 \(preview.name)"); remove.setAccessibilityLabel(remove.toolTip)
                let close = Chip(fill: Theme.card, radius: -1)
                close.pin(remove); tile.addSubview(close)
                close.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([close.topAnchor.constraint(equalTo: tile.topAnchor, constant: 2),
                                             close.trailingAnchor.constraint(equalTo: tile.trailingAnchor, constant: -2)])
            }
            tiles.addArrangedSubview(tile)
        }
        tiles.frame.size = tiles.fittingSize
        documentView = tiles
        size(nil, 54)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func removeImage(_ sender: NSButton) { onRemove?(sender.tag) }
    override var intrinsicContentSize: NSSize { NSSize(width: tiles.frame.width, height: 54) }
}
