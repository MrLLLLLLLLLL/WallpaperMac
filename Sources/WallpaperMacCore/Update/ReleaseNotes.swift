import Foundation

/// Parse block structure once, retaining Foundation's rich text for inline
/// emphasis, code and links. No HTML renderer or remote image loader is used.
public struct ReleaseNotes: Equatable, Sendable {
    public struct Block: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case heading(Int)
            case paragraph
            case code
            case divider
            case table([[AttributedString]])
        }

        public let kind: Kind
        public let text: AttributedString
        public let marker: String?
        public let depth: Int
        public let quoted: Bool

        fileprivate init(_ kind: Kind, _ text: AttributedString = "", marker: String? = nil,
                         depth: Int = 0, quoted: Bool = false) {
            self.kind = kind
            self.text = text
            self.marker = marker
            self.depth = depth
            self.quoted = quoted
        }
    }

    public let markdown: String
    public let blocks: [Block]

    public static func isWebLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return false }
        return true
    }

    public init(markdown: String) {
        self.markdown = markdown
        let source = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else { blocks = []; return }
        guard source.utf8.count <= 256 * 1024,
              let parsed = try? AttributedString(markdown: source) else {
            blocks = [Block(.paragraph, AttributedString(source))]
            return
        }

        var output: [Block] = []
        var seenItems = Set<Int>()
        var blockCount = 0
        var table = [[AttributedString]]()
        func finishTable() {
            if !table.isEmpty {
                output.append(Block(.table(table)))
                table.removeAll()
            }
        }
        for (intent, range) in parsed.runs[\.presentationIntent] {
            blockCount += 1
            // Also count individual table cells toward the view limit.
            if blockCount > 500 {
                blocks = [Block(.paragraph, AttributedString(source))]
                return
            }
            let components = intent?.components ?? []
            var kind: Block.Kind = .paragraph
            var depth = 0
            var quoted = false
            var marker: String?
            var itemID: Int?
            var ordinal = 0
            var column: Int?
            var tableStart = false
            for node in components {
                switch node.kind {
                case .header(let level): kind = .heading(level)
                case .codeBlock: kind = .code
                case .thematicBreak: kind = .divider
                case .blockQuote: quoted = true
                case .listItem(let index) where itemID == nil:
                    itemID = node.identity
                    ordinal = index
                case .orderedList, .unorderedList:
                    if depth == 0, let itemID, seenItems.insert(itemID).inserted {
                        if case .orderedList = node.kind { marker = "\(ordinal)." }
                        else { marker = "•" }
                    }
                    depth += 1
                case .tableCell(let index): column = index
                case .tableHeaderRow: tableStart = true
                default: break
                }
            }

            var text = AttributedString(parsed[range])
            text.presentationIntent = nil
            text.imageURL = nil
            for (link, range) in text.runs[\.link] {
                if let link, !Self.isWebLink(link) { text[range].link = nil }
            }
            if let column {
                if tableStart && column == 0 { finishTable() }
                if column == 0 || table.isEmpty { table.append([]) }
                table[table.count - 1].append(text)
                continue
            }
            finishTable()
            // Existing releases used plain section labels, sometimes directly
            // followed by a soft line break and "无". Do not rewrite code.
            if kind == .paragraph, depth == 0, !quoted {
                let string = String(text.characters)
                for label in ["添加了新的功能：", "修复了已知问题：", "优化了使用体验："] {
                    if string == label { kind = .heading(3) }
                    if string == label + " 无" {
                        output.append(Block(.heading(3), AttributedString(label)))
                        text = "无"
                    }
                }
            }
            if kind == .code, text.characters.last == "\n" {
                text.removeSubrange(text.characters.index(before: text.endIndex)..<text.endIndex)
            }
            output.append(Block(kind, text, marker: marker, depth: depth, quoted: quoted))
        }
        finishTable()
        blocks = output
    }
}
