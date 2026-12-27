import Foundation

/// A snapshot of the pixels selected in the composer. No source paths or file metadata
/// need to travel with the message.
public struct AgentImage {
    public enum Format: String { case png, jpeg }
    public let data: Data
    public let format: Format

    public init(data: Data, format: Format) {
        self.data = data
        self.format = format
    }

    /// File-based CLIs can read the attachments only for the lifetime of this turn.
    /// Keep even pasted screenshots out of the project and its sync/watch paths.
    static func withFiles<T>(_ images: [AgentImage], perform: ([URL]) throws -> T) throws -> T {
        guard !images.isEmpty else { return try perform([]) }
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("BetterTeX-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: folder) }
        let files = try images.enumerated().map { index, image in
            let url = folder.appendingPathComponent("image-\(index + 1).\(image.format.rawValue)")
            try image.data.write(to: url, options: .withoutOverwriting)
            return url
        }
        return try perform(files)
    }
}
