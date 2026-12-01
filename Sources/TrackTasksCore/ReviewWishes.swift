import Foundation

/// Remarks of a code review marked «желательно»: what was merged without them, kept as a task for later.
public enum ReviewWishes {
    /// Top-level items of the review (`1.`, `1)`, `-`, `*`, `•`) whose first line is marked «желательно»
    /// and not «критично». Each item: its text without the number and the mark, sub-lines kept as they are.
    public static func items(in review: String) -> [String] {
        var blocks: [[String]] = []
        var current: [String]?
        for raw in review.components(separatedBy: "\n") {
            let line = raw.replacingOccurrences(of: "\t", with: "    ")
            if let head = topLevel(line) {
                if let c = current { blocks.append(c) }
                current = [head]
            } else if current != nil, line.trimmingCharacters(in: .whitespaces).isEmpty || line.hasPrefix(" ") {
                current!.append(line)
            } else if let c = current {
                // A paragraph or a heading after the list ends the item.
                blocks.append(c)
                current = nil
            }
        }
        if let c = current { blocks.append(c) }
        return blocks.compactMap { block in
            let mark = block[0].replacingOccurrences(of: "*", with: "").replacingOccurrences(of: "_", with: "").lowercased()
            guard mark.contains("желательно"), !mark.contains("критично") else { return nil }
            var lines = block
            while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
            lines[0] = unmarked(lines[0])
            let text = lines.joined(separator: "\n")
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        }
    }

    /// The task body: a checklist, one item per remark.
    public static func body(_ items: [String], task: String, file: String?) -> String {
        let source = file.map { "«\(task)» (tasks/\($0))" } ?? "«\(task)»"
        let list = items.map { item in
            let lines = item.components(separatedBy: "\n")
            return (["- [ ] " + lines[0]] + lines.dropFirst().map { $0.isEmpty ? "" : "  " + $0 }).joined(separator: "\n")
        }
        return """
        Задача \(source) слита, а эти замечания ревью с пометкой «желательно» остались. Проверь каждое по текущему коду: \
        верное — исправь, неверное или уже неактуальное — не меняй код, отметь пункт [x] и запиши причину в «## Заметки».

        \(list.joined(separator: "\n"))
        """
    }

    public static func title(_ task: String) -> String {
        let t = task.count > 70 ? String(task.prefix(69)) + "…" : task
        return "Пожелания ревью: " + t
    }

    /// The first line of an item without its number or bullet, or nil.
    private static func topLevel(_ line: String) -> String? {
        guard !line.hasPrefix("  "), let r = line.range(of: #"^ ?(\d+[.)]|[-*•])\s+"#, options: .regularExpression) else { return nil }
        // `**Желательно**` starts with `*` but isn't a bullet.
        if line.hasPrefix("**") { return nil }
        return String(line[r.upperBound...])
    }

    private static func unmarked(_ head: String) -> String {
        let pattern = #"^[*_\s]*(?i:желательно)[*_\s]*([—–:\-]\s*)?(\([^)]*\)\s*[—–:\-]?\s*)?"#
        guard let r = head.range(of: pattern, options: .regularExpression) else { return head }
        let rest = head[r.upperBound...].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? head : rest
    }
}
