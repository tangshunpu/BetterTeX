import Foundation

/// Both CLI question tools and the numbered choices in a headless reply use this presentation.
public struct AgentQuestion: Equatable {
    public struct Option: Equatable {
        public let label: String
        public let detail: String
    }

    public let title: String
    public let options: [Option]
    public let multiple: Bool

    static func parse(_ input: [String: Any]) -> [AgentQuestion] {
        let rows = input["questions"] as? [[String: Any]] ?? [input]
        return rows.compactMap { row in
            guard let title = (row["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty, row["isSecret"] as? Bool != true, row["is_secret"] as? Bool != true else { return nil }
            let options = (row["options"] as? [Any] ?? []).compactMap { raw -> Option? in
                let fields = raw as? [String: Any]
                guard let label = (fields?["label"] as? String ?? raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !label.isEmpty else { return nil }
                return Option(label: label, detail: fields?["description"] as? String ?? "")
            }
            return AgentQuestion(title: title, options: options, multiple: row["multiSelect"] as? Bool ?? false)
        }
    }

    public enum Part: Equatable {
        case text(String)
        case question(AgentQuestion)
    }

    /// Only convert an explicit question followed by a list. Keep surrounding prose and code
    /// intact, including a numbered list inside an example.
    public static func parts(in text: String) -> [Part] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var parts: [Part] = [], start = 0, index = 0
        var fence: String?
        func appendText(until end: Int) {
            let body = lines[start..<end].joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !body.isEmpty { parts.append(.text(body)) }
        }
        func skipBlank(_ i: Int) -> Int {
            var j = i
            while j < lines.count, lines[j].trimmingCharacters(in: .whitespaces).isEmpty { j += 1 }
            return j
        }
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            if let current = fence {
                if line.hasPrefix(current) { fence = nil }
                index += 1; continue
            }
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                fence = String(line.prefix(3)); index += 1; continue
            }
            let title = line.trimmingCharacters(in: CharacterSet(charactersIn: "#* \t"))
            guard title.hasSuffix("?") || title.hasSuffix("？") ||
                    ((title.hasSuffix("：") || title.hasSuffix(":")) &&
                     (title.contains("选择") || title.localizedCaseInsensitiveContains("choose") ||
                      title.localizedCaseInsensitiveContains("select"))) else { index += 1; continue }
            var options: [Option] = [], next = skipBlank(index + 1), end = next
            while next < lines.count {
                let option = lines[next].trimmingCharacters(in: .whitespaces)
                guard let marker = option.range(of: #"^(?:[-*•]\s+|(?:\d{1,2}|[A-Ha-h])(?:\.(?!\d)|[)、）．:：])\s*)"#, options: .regularExpression) else { break }
                let body = String(option[marker.upperBound...])
                guard !body.isEmpty else { break }
                let split = body.range(of: #"\s+[—–-]\s+|：\s*|:\s+"#, options: .regularExpression)
                let label = split.map { String(body[..<$0.lowerBound]) } ?? body
                let detail = split.map { String(body[$0.upperBound...]) } ?? ""
                options.append(label.isEmpty ? Option(label: body, detail: "") : Option(label: label, detail: detail))
                end = next + 1; next = skipBlank(end)
            }
            guard (2...10).contains(options.count) else { index += 1; continue }
            appendText(until: index)
            parts.append(.question(.init(title: title, options: options, multiple: title.contains("多选") || title.localizedCaseInsensitiveContains("select all"))))
            index = end; start = end
        }
        if parts.isEmpty { return [.text(text)] }
        appendText(until: lines.count)
        return parts
    }
}
