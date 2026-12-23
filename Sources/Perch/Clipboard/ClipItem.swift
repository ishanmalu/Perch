import AppKit

struct ClipItem: Codable, Identifiable, Equatable {
    enum Kind: String, Codable, CaseIterable { case text, url, color, image, file }

    var id = UUID()
    var kind: Kind
    var text: String            // preview / payload for text kinds
    var imageFile: String?      // filename inside the images directory
    var sourceApp: String?      // bundle id
    var sourceName: String?
    var date: Date
    var pinned: Bool = false
    var hash: String
    /// Copied files as separate absolute paths. Older history stored them
    /// newline-joined in `text`, which a newline in a file name could split.
    var filePaths: [String]? = nil
    /// Name of the file holding the formatted versions (RTF, HTML), if any.
    var richFile: String? = nil
    /// Words found in an image. Nil means not looked at yet, empty means none.
    var imageText: String? = nil
    var pixelWidth: Int? = nil
    var pixelHeight: Int? = nil

    var preview: String {
        switch kind {
        case .image:
            let words = (imageText ?? "").split(whereSeparator: \.isWhitespace).prefix(12).joined(separator: " ")
            return words.isEmpty ? "Image" : words
        case .file:
            let paths = filePaths ?? []
            guard let first = paths.first else { return text }
            let name = (first as NSString).lastPathComponent
            return paths.count > 1 ? "\(name) and \(paths.count - 1) more" : name
        default:
            // Rows show one line, so there is no point trimming a whole book.
            return String(text.prefix(400)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    var symbol: String {
        switch kind {
        case .text: return "text.alignleft"
        case .url: return "link"
        case .color: return "paintpalette"
        case .image: return "photo"
        case .file: return "doc"
        }
    }

    /// What pasting without formatting gives: the words in an image, the paths
    /// of files, otherwise the text itself.
    var plainText: String { kind == .image ? (imageText ?? "") : text }
}

/// The filter row at the top of the history window.
enum ClipFilter: String, CaseIterable, Identifiable {
    case all, pinned, text, links, images, files
    var id: String { rawValue }
    var title: String { rawValue.capitalized }

    func includes(_ item: ClipItem) -> Bool {
        switch self {
        case .all: return true
        case .pinned: return item.pinned
        case .text: return item.kind == .text || item.kind == .color
        case .links: return item.kind == .url
        case .images: return item.kind == .image
        case .files: return item.kind == .file
        }
    }

    func moved(by delta: Int) -> ClipFilter {
        let all = Self.allCases
        let i = all.firstIndex(of: self) ?? 0
        return all[(i + delta + all.count) % all.count]
    }
}

/// Finding a clip. Every word typed has to appear, in any order, in the text,
/// the words inside an image, or the name of the app it came from.
enum ClipSearch {
    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// The searchable form of an item. Long clips are matched on their start,
    /// which keeps typing instant with a full history.
    static func haystack(_ item: ClipItem) -> String {
        fold([String(item.text.prefix(20_000)), item.imageText ?? "", item.sourceName ?? ""].joined(separator: "\n"))
    }

    static func matches(_ query: String, haystack: String) -> Bool {
        fold(query).split(whereSeparator: \.isWhitespace).allSatisfy { haystack.contains($0) }
    }
}

/// Small edits offered as "Paste as". Each returns nil when it does not apply
/// or would change nothing, so the menu only lists what is useful.
enum ClipTransform: String, CaseIterable, Identifiable {
    case trimmed, singleLine, uppercase, lowercase, titleCase, prettyJSON, cleanLink
    var id: String { rawValue }

    var title: String {
        switch self {
        case .trimmed: return "Without Extra Spaces"
        case .singleLine: return "One Line"
        case .uppercase: return "UPPERCASE"
        case .lowercase: return "lowercase"
        case .titleCase: return "Title Case"
        case .prettyJSON: return "Formatted JSON"
        case .cleanLink: return "Link Without Tracking"
        }
    }

    func apply(_ s: String) -> String? {
        let out: String?
        switch self {
        case .trimmed:
            out = s.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        case .singleLine:
            out = s.contains(where: \.isNewline) ? s.split(whereSeparator: \.isWhitespace).joined(separator: " ") : nil
        case .uppercase: out = s.uppercased()
        case .lowercase: out = s.lowercased()
        case .titleCase: out = s.capitalized
        case .prettyJSON:
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard t.hasPrefix("{") || t.hasPrefix("["),
                  (try? JSONSerialization.jsonObject(with: Data(t.utf8))) != nil else { return nil }
            out = Self.indentJSON(t)
        case .cleanLink: out = Self.withoutTracking(s)
        }
        return out == s ? nil : out
    }

    /// Lays out valid JSON without rebuilding it: going through a dictionary
    /// would reorder keys and round long numbers.
    private static func indentJSON(_ s: String) -> String {
        var out = "", depth = 0, inString = false, escaped = false
        func newline() { out += "\n" + String(repeating: "  ", count: depth) }
        let chars = Array(s.unicodeScalars)
        for (i, c) in chars.enumerated() {
            if inString {
                out.unicodeScalars.append(c)
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
                continue
            }
            switch c {
            case " ", "\n", "\r", "\t": continue
            case "\"": inString = true; out += "\""
            case "{", "[":
                out.unicodeScalars.append(c)
                depth += 1
                let next = chars[(i + 1)...].first { !CharacterSet.whitespacesAndNewlines.contains($0) }
                if next != "}" && next != "]" { newline() }
            case "}", "]":
                depth -= 1
                if let last = out.unicodeScalars.last, last != "{", last != "[" { newline() }
                out.unicodeScalars.append(c)
            case ",": out += ","; newline()
            case ":": out += ": "
            default: out.unicodeScalars.append(c)
            }
        }
        return out
    }

    /// Parameters that only identify the click. Anything not listed is kept:
    /// dropping one a site needs would break the link.
    private static let tracking: Set<String> = [
        "fbclid", "gclid", "dclid", "gbraid", "wbraid", "msclkid", "yclid", "twclid", "ttclid",
        "igshid", "igsh", "mc_cid", "mc_eid", "_hsenc", "_hsmi", "vero_id", "mkt_tok",
    ]

    private static func withoutTracking(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var c = URLComponents(string: t), c.scheme?.hasPrefix("http") == true,
              let query = c.percentEncodedQueryItems else { return nil }
        let kept = query.filter { !tracking.contains($0.name.lowercased()) && !$0.name.lowercased().hasPrefix("utm_") }
        guard kept.count != query.count else { return nil }
        c.percentEncodedQueryItems = kept.isEmpty ? nil : kept
        return c.string
    }
}
