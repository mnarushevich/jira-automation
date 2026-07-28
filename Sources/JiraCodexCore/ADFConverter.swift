import Foundation

public enum ADFConverter {
    public static func markdown(from value: Any?) -> String {
        guard let node = value as? [String: Any] else {
            return value as? String ?? ""
        }
        return render(node: node, depth: 0)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func render(node: [String: Any], depth: Int) -> String {
        let type = node["type"] as? String ?? ""
        let children = node["content"] as? [[String: Any]] ?? []

        if type == "text" {
            var text = node["text"] as? String ?? ""
            for mark in node["marks"] as? [[String: Any]] ?? [] {
                switch mark["type"] as? String {
                case "strong":
                    text = "**\(text)**"
                case "em":
                    text = "*\(text)*"
                case "strike":
                    text = "~~\(text)~~"
                case "code":
                    text = "`\(text)`"
                case "link":
                    if
                        let attributes = mark["attrs"] as? [String: Any],
                        let href = attributes["href"] as? String
                    {
                        text = "[\(text)](\(href))"
                    }
                default:
                    break
                }
            }
            return text
        }

        if type == "hardBreak" {
            return "  \n"
        }
        if type == "rule" {
            return "\n---\n\n"
        }

        let rendered = children.map { render(node: $0, depth: depth + 1) }.joined()
        switch type {
        case "doc":
            return rendered
        case "paragraph":
            return "\(rendered)\n\n"
        case "heading":
            let attributes = node["attrs"] as? [String: Any]
            let level = min(max(attributes?["level"] as? Int ?? 2, 1), 6)
            return "\(String(repeating: "#", count: level)) \(rendered)\n\n"
        case "codeBlock":
            let attributes = node["attrs"] as? [String: Any]
            let language = attributes?["language"] as? String ?? ""
            return "```\(language)\n\(rendered)\n```\n\n"
        case "bulletList", "orderedList":
            return children.enumerated().map { index, child in
                let item = render(node: child, depth: depth + 1)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: "\n  ")
                let prefix = type == "bulletList" ? "-" : "\(index + 1)."
                return "\(prefix) \(item)"
            }.joined(separator: "\n") + "\n\n"
        case "listItem":
            return rendered.trimmingCharacters(in: .whitespacesAndNewlines)
        case "blockquote":
            return rendered
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { "> \($0)" }
                .joined(separator: "\n") + "\n\n"
        case "inlineCard":
            return (node["attrs"] as? [String: Any])?["url"] as? String ?? ""
        case "mention":
            return (node["attrs"] as? [String: Any])?["text"] as? String ?? "@user"
        default:
            return rendered
        }
    }
}
