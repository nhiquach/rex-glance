import AppKit
import SwiftTreeSitter
import TreeSitterBash
import TreeSitterGo
import TreeSitterJSON
import TreeSitterRust
import TreeSitterSwift
import TreeSitterTypeScript
import TreeSitterTSX

extension NSAttributedString.Key {
    static let glanceSyntaxStyle = NSAttributedString.Key("GlanceSyntaxStyle")
}

public struct SyntaxHighlighter: Sendable {
    enum Style: String, Sendable {
        case keyword, string, comment, type, function, number, property

        var color: NSColor {
            NSColor(name: NSColor.Name("GlanceSyntax.\(rawValue)")) { appearance in
                let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let rgb: UInt32 = switch (self, dark) {
                case (.keyword, false): 0x98277D
                case (.keyword, true): 0xFF86CC
                case (.string, false): 0xAB352B
                case (.string, true): 0xFFA797
                case (.comment, false): 0x536775
                case (.comment, true): 0x9FAFB9
                case (.type, false): 0x176A68
                case (.type, true): 0x79D8D3
                case (.function, false): 0x5339A6
                case (.function, true): 0xC8B4FF
                case (.number, false): 0x214FA4
                case (.number, true): 0x9CB7FF
                case (.property, false): 0x265F85
                case (.property, true): 0x91CBF6
                }
                return NSColor(srgbRed: CGFloat(rgb >> 16) / 255,
                               green: CGFloat((rgb >> 8) & 255) / 255,
                               blue: CGFloat(rgb & 255) / 255, alpha: 1)
            }
        }
    }

    struct Token: Sendable {
        let range: NSRange
        let style: Style
    }

    struct Symbol: Sendable {
        let lines: ClosedRange<Int>
        let name: String
    }

    struct Analysis: Sendable {
        let code: String
        let lines: [NSRange]
        let tokens: [Token]
        let symbols: [Symbol]

        func symbol(at line: Int) -> String? {
            symbols.last { $0.lines.contains(line) }?.name
        }

        func attributedLines() -> [NSAttributedString] {
            let result = NSMutableAttributedString(string: code, attributes: [
                .foregroundColor: NSColor.labelColor,
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            ])
            let palette = Dictionary(uniqueKeysWithValues: [
                Style.keyword, .string, .comment, .type, .function, .number, .property
            ].map { ($0, $0.color) })
            result.beginEditing()
            for token in tokens {
                result.addAttributes([
                    .foregroundColor: palette[token.style]!,
                    .glanceSyntaxStyle: token.style.rawValue
                ], range: token.range)
            }
            result.endEditing()
            return lines.map { range in
                range.length == 0 ? NSAttributedString(string: "") : result.attributedSubstring(from: range)
            }
        }
    }

    public init() {}

    public func highlight(code: String, language: String?) -> [NSAttributedString] {
        analyze(code, language: language).attributedLines()
    }

    /// Line numbers are one-based, matching the HUD gutter.
    public func symbolName(atLine line: Int, in code: String, language: String?) -> String? {
        analyze(code, language: language).symbol(at: line)
    }

    func analyze(_ input: String, language: String?) -> Analysis {
        let code = input.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let source = code as NSString
        var start = 0
        let lines = code.components(separatedBy: "\n").map { line in
            let range = NSRange(location: start, length: line.utf16.count)
            start = NSMaxRange(range) + 1
            return range
        }
        let language = language?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". ")) ?? ""
        if let grammar = Self.grammar(language), source.length <= Int(UInt32.max / 2) {
            let parser = Parser()
            parser.timeout = 0.07
            if (try? parser.setLanguage(grammar)) != nil, let root = parser.parse(code)?.rootNode {
                var tokens: [Token] = []
                var symbols: [Symbol] = []
                var pending = [root]
                while let node = pending.popLast() {
                    guard let type = node.nodeType, !node.isMissing else { continue }
                    if Self.declarations.contains(type),
                       let name = node.child(byFieldName: "name") {
                        let points = node.pointRange
                        let first = Int(points.lowerBound.row) + 1
                        let last = Int(points.upperBound.row) + (points.upperBound.column > 0 ? 1 : 0)
                        symbols.append(Symbol(lines: first...max(first, last), name: source.substring(with: name.range)))
                    }
                    if let style = Self.style(for: node, type: type) {
                        if node.range.length > 0 {
                            tokens.append(Token(range: node.range, style: style))
                        }
                        if style == .comment || style == .number { continue }
                    }
                    for index in (0..<node.childCount).reversed() {
                        if let child = node.child(at: index) { pending.append(child) }
                    }
                }
                return Analysis(code: code, lines: lines, tokens: tokens, symbols: symbols)
            }
        }
        return Analysis(code: code, lines: lines, tokens: Self.lex(code, language: language),
                        symbols: Self.lexicalSymbols(code, language: language, lines: lines))
    }

    private static func grammar(_ language: String) -> OpaquePointer? {
        switch language {
        case "swift": tree_sitter_swift()
        case "go", "golang": tree_sitter_go()
        case "rust", "rs": tree_sitter_rust()
        case "typescript", "ts", "javascript", "js", "mjs", "cjs": tree_sitter_typescript()
        case "tsx", "jsx": tree_sitter_tsx()
        case "json": tree_sitter_json()
        case "bash", "sh", "shell", "zsh", "shellscript": tree_sitter_bash()
        default: nil
        }
    }

    private static let declarations: Set<String> = [
        "function_declaration", "generator_function_declaration", "function_definition",
        "function_item", "method_declaration", "method_definition", "init_declaration",
        "class_declaration", "struct_item", "enum_item", "interface_declaration", "protocol_declaration"
    ]

    private static let callNodes: Set<String> = ["call_expression", "command_name", "function_call"]
    private static let propertyNodes: Set<String> = ["property_identifier", "field_identifier", "shorthand_property_identifier", "shorthand_property_identifier_pattern"]
    private static let numberNodes: Set<String> = [
        "integer_literal", "float_literal", "number", "real_literal", "imaginary_literal",
        "int_literal", "hex_literal", "oct_literal", "bin_literal"
    ]
    private static let typeNodes: Set<String> = [
        "type_identifier", "primitive_type", "builtin_type", "predefined_type"
    ]
    private static let keywords = Set("""
        actor as associatedtype async await break case catch class const continue convenience default defer def
        del deinit didSet do dyn else elif enum except export extends false fallthrough fi final finally fn for from
        func fun function guard go goto if impl implements import in init interface internal is let loop
        macro_rules match mod move mut new nil none nonisolated not null of open operator override package
        pass private protected protocol pub public raise range repeat require rethrows return self Self select some
        static struct subscript super switch then this throw throws trait true try type typealias typeof undefined
        unsafe use val var void weak where while with yield done esac until extension any set get
        """.split(separator: " ").map(String.init))

    private static func style(for node: Node, type: String) -> Style? {
        if type.contains("comment") { return .comment }
        if let parent = node.parent, let parentType = parent.nodeType {
            if declarations.contains(parentType), parent.child(byFieldName: "name") == node {
                return type.contains("type") || ["class_declaration", "struct_item", "enum_item", "interface_declaration", "protocol_declaration"].contains(parentType) ? .type : .function
            }
            if parentType == "pair", parent.child(byFieldName: "key") == node {
                return .property
            }
            if callNodes.contains(parentType), parent.child(byFieldName: "function") == node, node.childCount == 0 {
                return .function
            }
            if callNodes.contains(parentType), parent.firstChild == node, type == "simple_identifier" {
                return .function
            }
            if parentType == "predefined_type" { return .type }
        }
        if propertyNodes.contains(type) || type == "variable_name" || type == "navigation_suffix" { return .property }
        if type == "command_name" { return .function }
        if type.contains("string") && !type.contains("interpolation") || type == "template_chars" || type == "char_literal" {
            if type == "string_content", let parent = node.parent, parent.parent?.child(byFieldName: "key") == parent {
                return nil
            }
            return .string
        }
        if numberNodes.contains(type) { return .number }
        if typeNodes.contains(type) { return .type }
        if keywords.contains(type) || ["boolean_literal", "nil_literal"].contains(type) { return .keyword }
        return nil
    }

    private static let lexicalTokens = #"""
        (?:"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'|`[^`\n]*`)|\b(?:0[xX][0-9A-Fa-f]+|\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)\b|\b[\p{L}_][\p{L}\p{N}_]*\b
        """#
    private static let hashLexer = try! NSRegularExpression(pattern: #"#[^\n]*|"# + lexicalTokens)
    private static let sqlLexer = try! NSRegularExpression(pattern: #"--[^\n]*|/\*[\s\S]*?\*/|"# + lexicalTokens)
    private static let markdownLexer = try! NSRegularExpression(pattern: #"(?m)^[ \t]{0,3}#{1,6}[ \t]+[^\n]*|<!--[\s\S]*?-->|"# + lexicalTokens)
    private static let genericLexer = try! NSRegularExpression(pattern: #"#[^\n]*|//[^\n]*|/\*[\s\S]*?\*/|"# + lexicalTokens)
    private static let pythonDeclarations = try! NSRegularExpression(pattern: #"^([ \t]*)(?:async\s+)?(?:def|class)\s+([\p{L}_][\p{L}\p{N}_]*)\s*[(:]"#)
    private static let sqlKeywords = Set("""
        alter and as asc begin between by case create cross delete desc distinct drop else end exists false
        from full group having in index inner insert into is join left like limit not null offset on or order
        outer primary references returning right select set table then true union unique update values view when where with
        """.split(separator: " ").map(String.init))

    private static func lex(_ code: String, language: String) -> [Token] {
        let source = code as NSString
        var tokens: [Token] = []
        var expectsName: Style?
        let lexer = switch language {
        case "py", "python", "python3", "yaml", "yml": hashLexer
        case "sql": sqlLexer
        case "markdown", "md": markdownLexer
        default: genericLexer
        }
        lexer.enumerateMatches(in: code, range: NSRange(location: 0, length: source.length)) { match, _, _ in
            guard let range = match?.range else { return }
            let word = source.substring(with: range)
            let next = NSMaxRange(range)
            let style: Style?
            switch word.first(where: { !$0.isWhitespace }) {
            case "#": style = ["markdown", "md"].contains(language) ? .keyword : .comment
            case "-", "/", "<": style = .comment
            case "\"", "'", "`": style = .string
            case let character? where character.isNumber: style = .number
            default:
                if let nameStyle = expectsName {
                    style = nameStyle
                } else if language == "sql" ? sqlKeywords.contains(word.lowercased()) : keywords.contains(word) || ["True", "False", "None", "yes", "no", "on", "off"].contains(word) {
                    style = .keyword
                } else if next < source.length, source.character(at: next) == 58, ["yaml", "yml"].contains(language) {
                    style = .property
                } else if next < source.length, source.character(at: next) == 40 {
                    style = .function
                } else if word.first?.isUppercase == true && language != "sql" {
                    style = .type
                } else {
                    style = nil
                }
            }
            expectsName = switch word {
            case "def", "func", "fn", "function": .function
            case "class", "struct", "interface": .type
            default: nil
            }
            if let style { tokens.append(Token(range: range, style: style)) }
        }
        return tokens
    }

    private static func lexicalSymbols(_ code: String, language: String, lines: [NSRange]) -> [Symbol] {
        guard ["py", "python", "python3"].contains(language) else { return [] }
        let source = code as NSString
        var symbols: [Symbol] = []
        var scopes: [(indent: Int, line: Int, name: String)] = []
        var lastCodeLine = 1
        for (index, range) in lines.enumerated() {
            let line = source.substring(with: range)
            let content = line.drop(while: { $0 == " " || $0 == "\t" })
            if content.isEmpty || content.first == "#" { continue }
            let indent = line.prefix(while: { $0 == " " || $0 == "\t" }).reduce(0) { columns, char in
                char == "\t" ? columns + 8 - columns % 8 : columns + 1
            }
            while let scope = scopes.last, scope.indent >= indent {
                symbols.append(Symbol(lines: scope.line...max(scope.line, lastCodeLine), name: scope.name))
                scopes.removeLast()
            }
            lastCodeLine = index + 1
            if let match = pythonDeclarations.firstMatch(in: line, range: NSRange(location: 0, length: range.length)) {
                scopes.append((indent, lastCodeLine, (line as NSString).substring(with: match.range(at: 2))))
            }
        }
        for scope in scopes.reversed() {
            symbols.append(Symbol(lines: scope.line...lastCodeLine, name: scope.name))
        }
        return symbols.sorted { $0.lines.lowerBound < $1.lines.lowerBound }
    }
}
