import Foundation

public enum AgentProvider: String, CaseIterable {
    case codex = "Codex", claude = "Claude", antigravity = "Antigravity"

    public var executableName: String {
        switch self {
        case .codex: return "codex"
        case .claude: return "claude"
        case .antigravity: return "agy"
        }
    }

    public var efforts: [String] {
        switch self {
        case .codex: return AgentConfiguration.knownEfforts
        case .claude: return ["low", "medium", "high", "xhigh", "max"]
        case .antigravity: return ["none", "low", "medium", "high", "xhigh", "max"]
        }
    }
}

public struct AgentModel: Equatable {
    public let id: String
    public let name: String
    public let efforts: [String]
    public let supportsImages: Bool?
    public init(id: String, name: String, efforts: [String], supportsImages: Bool? = nil) {
        self.id = id; self.name = name; self.efforts = efforts; self.supportsImages = supportsImages
    }
}

public struct AgentConfiguration: Equatable {
    public var model: String
    public var effort: String
    public init(model: String = "", effort: String = "") { self.model = model; self.effort = effort }
    public static let knownEfforts = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra", "persistent"]
    private static let astra = AgentModel(id: "gpt-6.3-astra", name: "GPT-6.3-Astra",
                                          efforts: ["low", "medium", "high", "xhigh", "max", "ultra", "persistent"])
    public func arguments(for provider: AgentProvider) throws -> [String] {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard model.isEmpty || (model.count <= 150 && model.range(of: "^[A-Za-z0-9][A-Za-z0-9._:/+\\-]*$", options: .regularExpression) != nil) else {
            throw BetterTeXError.message(L10n.tr("模型名称包含无效字符，请使用 CLI 接受的模型 ID。"))
        }
        guard effort.isEmpty || provider.efforts.contains(effort) else { throw BetterTeXError.message(L10n.tr("不支持的思考强度。")) }
        var result: [String] = []
        if !model.isEmpty { result += ["--model", model] }
        if !effort.isEmpty {
            switch provider {
            case .codex: result += ["-c", "model_reasoning_effort=\"\(effort)\""]
            case .claude, .antigravity: result += ["--effort", effort]
            }
        }
        return result
    }
    public static func codexModels(from data: Data) -> [AgentModel] {
        codexModels(from: data, includeAstraFallback: false)
    }
    /// Only the picker offers Astra before the CLI's cache has caught up. Respect explicit hides.
    public static func codexModels(from data: Data, includeAstraFallback: Bool) -> [AgentModel] {
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let models = root?["models"] as? [[String: Any]] ?? []
        var visible = models.compactMap { entry -> AgentModel? in
            guard let id = entry["slug"] as? String else { return nil }
            if let visibility = entry["visibility"] as? String, visibility == "hide" { return nil }
            let levels = entry["supported_reasoning_levels"] as? [Any]
            let efforts = levels?.compactMap { ($0 as? [String: Any])?["effort"] as? String ?? $0 as? String }.filter(knownEfforts.contains)
                ?? (id == astra.id ? astra.efforts : ["low", "medium", "high", "xhigh"])
            let modalities = entry["input_modalities"] as? [String]
            return AgentModel(id: id, name: entry["display_name"] as? String ?? id, efforts: efforts,
                              supportsImages: modalities?.contains("image"))
        }
        if includeAstraFallback, !models.contains(where: { $0["slug"] as? String == astra.id }) { visible.insert(astra, at: 0) }
        return visible
    }

    /// "agy models" prints a slug and display name per row. Group the effort variants so
    /// the two pickers can't send contradictory values such as --model …-high --effort low.
    public static func antigravityModels(from output: String) -> [AgentModel] {
        let efforts = AgentProvider.antigravity.efforts
        var ids: [String] = [], names: [String: String] = [:], levels: [String: Set<String>] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let row = line.trimmingCharacters(in: .whitespaces)
            guard let gap = row.range(of: #"\s{2,}|\t"#, options: .regularExpression) else { continue }
            var id = String(row[..<gap.lowerBound]), name = String(row[gap.upperBound...])
            guard !name.isEmpty, !["model", "slug", "id"].contains(id.lowercased()),
                  (try? AgentConfiguration(model: id).arguments(for: .antigravity)) != nil else { continue }
            if let effort = efforts.first(where: { id.hasSuffix("-" + $0) && name.lowercased().hasSuffix(" (\($0))") }) {
                id.removeLast(effort.count + 1); name.removeLast(effort.count + 3)
                levels[id, default: []].insert(effort)
            }
            if names[id] == nil { ids.append(id); names[id] = name }
        }
        return ids.map { id in
            AgentModel(id: id, name: names[id] ?? id, efforts: efforts.filter { levels[id]?.contains($0) == true })
        }
    }
}
