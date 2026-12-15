import AppKit
import Foundation
import SwiftUI

enum NativeCodeLanguage: String, CaseIterable, Sendable {
    case swift
    case typescript
    case javascript
    case rust
    case go
    case python
    case c
    case cpp
    case json
    case yaml
    case toml
    case markdown
    case shell
    case plain

    static func detect(filePath: String) -> NativeCodeLanguage {
        let filename = (filePath as NSString).lastPathComponent.lowercased()
        let ext = (filePath as NSString).pathExtension.lowercased()

        switch ext {
        case "swift":
            return .swift
        case "ts", "tsx", "mts", "cts":
            return .typescript
        case "js", "jsx", "mjs", "cjs":
            return .javascript
        case "rs":
            return .rust
        case "go":
            return .go
        case "py", "pyi", "pyw":
            return .python
        case "c", "h":
            return .c
        case "cc", "cpp", "cxx", "hh", "hpp", "hxx", "mm", "m":
            return .cpp
        case "json", "jsonc", "xcstrings":
            return .json
        case "yaml", "yml":
            return .yaml
        case "toml":
            return .toml
        case "md", "markdown", "mdx":
            return .markdown
        case "sh", "bash", "zsh", "fish", "ksh":
            return .shell
        default:
            break
        }

        switch filename {
        case ".bashrc", ".bash_profile", ".zshrc", ".zprofile", ".zshenv", ".profile":
            return .shell
        default:
            return .plain
        }
    }

    static func detect(fenceTag: String?) -> NativeCodeLanguage {
        guard let raw = fenceTag?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return .plain
        }
        let token = raw.prefix { !$0.isWhitespace && $0 != "{" && $0 != "," }.lowercased()
        switch token {
        case "swift":
            return .swift
        case "ts", "typescript", "tsx", "mts", "cts":
            return .typescript
        case "js", "javascript", "jsx", "mjs", "cjs":
            return .javascript
        case "rs", "rust":
            return .rust
        case "go", "golang":
            return .go
        case "py", "python", "python3", "pyi":
            return .python
        case "c":
            return .c
        case "cpp", "c++", "cc", "cxx", "hpp", "h++", "objc", "obj-c", "objective-c", "mm":
            return .cpp
        case "json", "jsonc", "json5":
            return .json
        case "yaml", "yml":
            return .yaml
        case "toml":
            return .toml
        case "md", "markdown", "mdx":
            return .markdown
        case "sh", "bash", "zsh", "shell", "shellscript", "fish", "ksh", "console":
            return .shell
        default:
            return .plain
        }
    }
}

enum NativeCodeHighlighter {
    private enum TokenKind {
        case keyword
        case string
        case number
        case type
        case comment
        case annotation

        var nsColor: NSColor {
            switch self {
            case .keyword:
                return .systemPink
            case .string:
                return .systemRed
            case .number:
                return .systemBlue
            case .type:
                return .systemTeal
            case .comment:
                return .secondaryLabelColor
            case .annotation:
                return .systemOrange
            }
        }
    }

    /// Cap single-line syntax tokenization so pathological minified lines never stall scrolling.
    private static let maxTokenizedUTF8Bytes = 8_192

    static func highlight(
        _ line: String,
        language: NativeCodeLanguage,
        wordDiffRanges: [Range<String.Index>] = [],
        diffKind: ReviewDiffLineKind? = nil
    ) -> AttributedString {
        var attributed = AttributedString(line)
        guard !line.isEmpty else { return attributed }

        attributed.swiftUI.foregroundColor = Color(nsColor: .labelColor)

        if language != .plain, line.utf8.count <= maxTokenizedUTF8Bytes {
            for (range, kind) in tokenize(line, language: language) {
                guard let attrStart = AttributedString.Index(range.lowerBound, within: attributed),
                      let attrEnd = AttributedString.Index(range.upperBound, within: attributed),
                      attrStart < attrEnd else {
                    continue
                }
                attributed[attrStart..<attrEnd].swiftUI.foregroundColor = Color(nsColor: kind.nsColor)
            }
        }

        if let tint = wordDiffBackgroundColor(for: diffKind), !wordDiffRanges.isEmpty {
            for range in wordDiffRanges {
                guard range.lowerBound < range.upperBound,
                      let attrStart = AttributedString.Index(range.lowerBound, within: attributed),
                      let attrEnd = AttributedString.Index(range.upperBound, within: attributed),
                      attrStart < attrEnd else {
                    continue
                }
                attributed[attrStart..<attrEnd].swiftUI.backgroundColor = tint
            }
        }

        return attributed
    }

    private static func wordDiffBackgroundColor(for diffKind: ReviewDiffLineKind?) -> Color? {
        switch diffKind {
        case .addition:
            return Color.green.opacity(0.28)
        case .deletion:
            return Color.red.opacity(0.28)
        case .context, nil:
            return nil
        }
    }

    // MARK: - Tokenizer

    private static func tokenize(
        _ line: String,
        language: NativeCodeLanguage
    ) -> [(Range<String.Index>, TokenKind)] {
        if language == .markdown {
            return tokenizeMarkdown(line)
        }

        var tokens: [(Range<String.Index>, TokenKind)] = []
        let end = line.endIndex
        var index = line.startIndex
        let supportsSlashComments = supportsCStyleComments(language)
        let supportsHashComments = supportsHashLineComments(language)
        let supportsSingleQuotedStrings = supportsSingleQuotes(language)
        let supportsBackticks = supportsBacktickStrings(language)
        let supportsAtAnnotations = supportsAtAttribute(language)
        let keywords = keywordSet(for: language)

        while index < end {
            let ch = line[index]

            // C-style line and inline block comments.
            if supportsSlashComments, ch == "/" {
                let next = line.index(after: index)
                if next < end, line[next] == "/" {
                    tokens.append((index..<end, .comment))
                    break
                }
                if next < end, line[next] == "*" {
                    var cursor = line.index(after: next)
                    while cursor < end {
                        let afterCursor = line.index(after: cursor)
                        if line[cursor] == "*", afterCursor < end, line[afterCursor] == "/" {
                            cursor = line.index(after: afterCursor)
                            break
                        }
                        cursor = afterCursor
                    }
                    tokens.append((index..<cursor, .comment))
                    index = cursor
                    continue
                }
            }

            // Hash comments, Rust attributes, or preprocessor/compiler directives.
            if ch == "#" {
                if supportsHashComments {
                    tokens.append((index..<end, .comment))
                    break
                }
                if language == .rust {
                    let next = line.index(after: index)
                    var bracketStart: String.Index?
                    if next < end, line[next] == "[" {
                        bracketStart = next
                    } else if next < end, line[next] == "!" {
                        let afterBang = line.index(after: next)
                        if afterBang < end, line[afterBang] == "[" {
                            bracketStart = afterBang
                        }
                    }
                    if let startBracket = bracketStart {
                        var cursor = line.index(after: startBracket)
                        var depth = 1
                        while cursor < end, depth > 0 {
                            if line[cursor] == "[" { depth += 1 }
                            else if line[cursor] == "]" { depth -= 1 }
                            cursor = line.index(after: cursor)
                        }
                        tokens.append((index..<cursor, .annotation))
                        index = cursor
                        continue
                    }
                }
                if language == .swift || language == .c || language == .cpp {
                    let next = line.index(after: index)
                    if next < end, isIdentifierStart(line[next]) {
                        var cursor = line.index(after: next)
                        while cursor < end, isIdentifierContinue(line[cursor]) {
                            cursor = line.index(after: cursor)
                        }
                        tokens.append((index..<cursor, .keyword))
                        index = cursor
                        continue
                    }
                }
            }

            // Annotations / attributes (@MainActor, @decorator).
            if supportsAtAnnotations, ch == "@" {
                let next = line.index(after: index)
                if next < end, isIdentifierStart(line[next]) {
                    var cursor = line.index(after: next)
                    while cursor < end, isIdentifierContinue(line[cursor]) {
                        cursor = line.index(after: cursor)
                    }
                    tokens.append((index..<cursor, .annotation))
                    index = cursor
                    continue
                }
            }

            // TOML section header [section.name]
            if language == .toml, ch == "[", isOnlyWhitespaceBefore(index, in: line) {
                var cursor = line.index(after: index)
                while cursor < end, line[cursor] != "]" {
                    cursor = line.index(after: cursor)
                }
                if cursor < end {
                    cursor = line.index(after: cursor)
                    if cursor < end, line[cursor] == "]" {
                        cursor = line.index(after: cursor)
                    }
                }
                tokens.append((index..<cursor, .type))
                index = cursor
                continue
            }

            // Double-quoted strings (and JSON object keys).
            if ch == "\"" {
                let stringEnd = scanQuoted(in: line, from: index, quote: "\"")
                if language == .json, isFollowedByColon(after: stringEnd, in: line) {
                    tokens.append((index..<stringEnd, .type))
                } else {
                    tokens.append((index..<stringEnd, .string))
                }
                index = stringEnd
                continue
            }

            // Single-quoted strings / Rust char literals & lifetimes.
            if ch == "'" {
                if language == .rust {
                    if let charEnd = scanRustCharLiteral(in: line, from: index) {
                        tokens.append((index..<charEnd, .string))
                        index = charEnd
                        continue
                    }
                    let next = line.index(after: index)
                    if next < end, isIdentifierStart(line[next]) {
                        var cursor = line.index(after: next)
                        while cursor < end, isIdentifierContinue(line[cursor]) {
                            cursor = line.index(after: cursor)
                        }
                        tokens.append((index..<cursor, .annotation))
                        index = cursor
                        continue
                    }
                } else if supportsSingleQuotedStrings {
                    let stringEnd = scanQuoted(in: line, from: index, quote: "'")
                    tokens.append((index..<stringEnd, .string))
                    index = stringEnd
                    continue
                }
            }

            // Backtick template / raw strings.
            if supportsBackticks, ch == "`" {
                let stringEnd = scanQuoted(in: line, from: index, quote: "`")
                tokens.append((index..<stringEnd, .string))
                index = stringEnd
                continue
            }

            // Numeric literals.
            if isASCIIDigit(ch) {
                let numEnd = scanNumber(in: line, from: index)
                tokens.append((index..<numEnd, .number))
                index = numEnd
                continue
            }

            // Identifiers, keywords, and capitalized type names.
            if isIdentifierStart(ch) {
                var cursor = line.index(after: index)
                while cursor < end, isIdentifierContinue(line[cursor]) {
                    cursor = line.index(after: cursor)
                }
                let word = String(line[index..<cursor])
                if keywords.contains(word) {
                    tokens.append((index..<cursor, .keyword))
                } else if (language == .yaml || language == .toml),
                          isConfigKey(range: index..<cursor, in: line, language: language) {
                    tokens.append((index..<cursor, .type))
                } else if isCapitalizedTypeName(word) {
                    tokens.append((index..<cursor, .type))
                }
                index = cursor
                continue
            }

            index = line.index(after: index)
        }

        return tokens
    }

    private static func tokenizeMarkdown(_ line: String) -> [(Range<String.Index>, TokenKind)] {
        var tokens: [(Range<String.Index>, TokenKind)] = []
        let end = line.endIndex
        var index = line.startIndex

        while index < end, line[index] == " " {
            index = line.index(after: index)
        }

        // ATX headings (# Heading)
        if index < end, line[index] == "#" {
            let hashStart = index
            while index < end, line[index] == "#" {
                index = line.index(after: index)
            }
            if index < end, line[index] == " " {
                tokens.append((hashStart..<index, .keyword))
                tokens.append((index..<end, .type))
                return tokens
            }
            index = hashStart
        }

        // Inline code spans (`code`) and bold/italic markers.
        while index < end {
            if line[index] == "`" {
                let codeEnd = scanQuoted(in: line, from: index, quote: "`")
                tokens.append((index..<codeEnd, .string))
                index = codeEnd
                continue
            }
            index = line.index(after: index)
        }

        return tokens
    }

    private static func scanQuoted(in line: String, from start: String.Index, quote: Character) -> String.Index {
        let end = line.endIndex
        var cursor = line.index(after: start)
        var escaped = false
        while cursor < end {
            let ch = line[cursor]
            cursor = line.index(after: cursor)
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" {
                escaped = true
                continue
            }
            if ch == quote {
                break
            }
        }
        return cursor
    }

    private static func scanRustCharLiteral(in line: String, from start: String.Index) -> String.Index? {
        let end = line.endIndex
        var cursor = line.index(after: start)
        guard cursor < end else { return nil }
        if line[cursor] == "\\" {
            cursor = line.index(after: cursor)
            var count = 0
            while cursor < end, count < 12 {
                if line[cursor] == "'" {
                    return line.index(after: cursor)
                }
                cursor = line.index(after: cursor)
                count += 1
            }
            return nil
        }
        cursor = line.index(after: cursor)
        if cursor < end, line[cursor] == "'" {
            return line.index(after: cursor)
        }
        return nil
    }

    private static func scanNumber(in line: String, from start: String.Index) -> String.Index {
        let end = line.endIndex
        var cursor = line.index(after: start)

        if line[start] == "0", cursor < end {
            let prefix = line[cursor]
            if prefix == "x" || prefix == "X" {
                cursor = line.index(after: cursor)
                while cursor < end, isASCIIHexDigit(line[cursor]) || line[cursor] == "_" {
                    cursor = line.index(after: cursor)
                }
                return consumeNumericSuffix(in: line, from: cursor)
            }
            if prefix == "b" || prefix == "B" || prefix == "o" || prefix == "O" {
                cursor = line.index(after: cursor)
                while cursor < end, isASCIIDigit(line[cursor]) || line[cursor] == "_" {
                    cursor = line.index(after: cursor)
                }
                return consumeNumericSuffix(in: line, from: cursor)
            }
        }

        while cursor < end, isASCIIDigit(line[cursor]) || line[cursor] == "_" {
            cursor = line.index(after: cursor)
        }
        if cursor < end, line[cursor] == "." {
            let afterDot = line.index(after: cursor)
            if afterDot < end, isASCIIDigit(line[afterDot]) {
                cursor = afterDot
                while cursor < end, isASCIIDigit(line[cursor]) || line[cursor] == "_" {
                    cursor = line.index(after: cursor)
                }
            }
        }
        if cursor < end, line[cursor] == "e" || line[cursor] == "E" {
            var exp = line.index(after: cursor)
            if exp < end, line[exp] == "+" || line[exp] == "-" {
                exp = line.index(after: exp)
            }
            if exp < end, isASCIIDigit(line[exp]) {
                cursor = exp
                while cursor < end, isASCIIDigit(line[cursor]) || line[cursor] == "_" {
                    cursor = line.index(after: cursor)
                }
            }
        }
        return consumeNumericSuffix(in: line, from: cursor)
    }

    private static func consumeNumericSuffix(in line: String, from start: String.Index) -> String.Index {
        var cursor = start
        while cursor < line.endIndex, isIdentifierContinue(line[cursor]) {
            cursor = line.index(after: cursor)
        }
        return cursor
    }

    private static func isFollowedByColon(after index: String.Index, in line: String) -> Bool {
        var cursor = index
        while cursor < line.endIndex, line[cursor] == " " || line[cursor] == "\t" {
            cursor = line.index(after: cursor)
        }
        return cursor < line.endIndex && line[cursor] == ":"
    }

    private static func isOnlyWhitespaceBefore(_ index: String.Index, in line: String) -> Bool {
        line[..<index].allSatisfy { $0 == " " || $0 == "\t" }
    }

    private static func isConfigKey(
        range: Range<String.Index>,
        in line: String,
        language: NativeCodeLanguage
    ) -> Bool {
        guard isOnlyWhitespaceBefore(range.lowerBound, in: line) else { return false }
        var cursor = range.upperBound
        while cursor < line.endIndex, line[cursor] == " " || line[cursor] == "\t" {
            cursor = line.index(after: cursor)
        }
        guard cursor < line.endIndex else { return false }
        if language == .yaml {
            return line[cursor] == ":"
        }
        if language == .toml {
            return line[cursor] == "="
        }
        return false
    }

    private static func isIdentifierStart(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let value = scalar.value
        return (value >= 65 && value <= 90) || (value >= 97 && value <= 122) || value == 95
    }

    private static func isIdentifierContinue(_ ch: Character) -> Bool {
        isIdentifierStart(ch) || isASCIIDigit(ch)
    }

    private static func isASCIIDigit(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        return scalar.value >= 48 && scalar.value <= 57
    }

    private static func isASCIIHexDigit(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let value = scalar.value
        return (value >= 48 && value <= 57) || (value >= 65 && value <= 70) || (value >= 97 && value <= 102)
    }

    private static func isCapitalizedTypeName(_ word: String) -> Bool {
        guard let first = word.unicodeScalars.first else { return false }
        return first.value >= 65 && first.value <= 90
    }

    private static func supportsCStyleComments(_ language: NativeCodeLanguage) -> Bool {
        switch language {
        case .swift, .typescript, .javascript, .rust, .go, .c, .cpp, .json:
            return true
        case .python, .yaml, .toml, .markdown, .shell, .plain:
            return false
        }
    }

    private static func supportsHashLineComments(_ language: NativeCodeLanguage) -> Bool {
        switch language {
        case .python, .yaml, .toml, .shell:
            return true
        case .swift, .typescript, .javascript, .rust, .go, .c, .cpp, .json, .markdown, .plain:
            return false
        }
    }

    private static func supportsSingleQuotes(_ language: NativeCodeLanguage) -> Bool {
        switch language {
        case .typescript, .javascript, .python, .c, .cpp, .yaml, .toml, .shell, .go:
            return true
        case .swift, .rust, .json, .markdown, .plain:
            return false
        }
    }

    private static func supportsBacktickStrings(_ language: NativeCodeLanguage) -> Bool {
        switch language {
        case .typescript, .javascript, .go, .shell, .markdown:
            return true
        case .swift, .rust, .python, .c, .cpp, .json, .yaml, .toml, .plain:
            return false
        }
    }

    private static func supportsAtAttribute(_ language: NativeCodeLanguage) -> Bool {
        switch language {
        case .swift, .typescript, .javascript, .python, .c, .cpp:
            return true
        case .rust, .go, .json, .yaml, .toml, .markdown, .shell, .plain:
            return false
        }
    }

    private static func keywordSet(for language: NativeCodeLanguage) -> Set<String> {
        switch language {
        case .swift: return swiftKeywords
        case .typescript: return typescriptKeywords
        case .javascript: return javascriptKeywords
        case .rust: return rustKeywords
        case .go: return goKeywords
        case .python: return pythonKeywords
        case .c: return cKeywords
        case .cpp: return cppKeywords
        case .json: return jsonKeywords
        case .yaml: return yamlKeywords
        case .toml: return tomlKeywords
        case .shell: return shellKeywords
        case .markdown, .plain: return []
        }
    }

    private static let swiftKeywords: Set<String> = [
        "actor", "any", "as", "associatedtype", "async", "await", "break", "case", "catch",
        "class", "continue", "default", "defer", "deinit", "do", "else", "enum", "extension",
        "fallthrough", "false", "fileprivate", "for", "func", "guard", "if", "import", "in",
        "indirect", "infix", "init", "inout", "internal", "is", "isolated", "let", "mutating",
        "nil", "nonisolated", "nonmutating", "open", "operator", "optional", "override", "package",
        "postfix", "precedencegroup", "prefix", "private", "protocol", "public", "repeat",
        "required", "rethrows", "return", "self", "Self", "some", "static", "struct", "subscript",
        "super", "switch", "throw", "throws", "true", "try", "typealias", "unowned", "var", "weak",
        "where", "while",
    ]

    private static let javascriptKeywords: Set<String> = [
        "async", "await", "break", "case", "catch", "class", "const", "continue", "debugger",
        "default", "delete", "do", "else", "export", "extends", "false", "finally", "for", "from",
        "function", "get", "if", "import", "in", "instanceof", "let", "new", "null", "of",
        "return", "set", "static", "super", "switch", "this", "throw", "true", "try", "typeof",
        "undefined", "var", "void", "while", "with", "yield",
    ]

    private static let typescriptKeywords: Set<String> = javascriptKeywords.union([
        "abstract", "as", "declare", "enum", "implements", "infer", "interface", "is", "keyof",
        "module", "namespace", "override", "private", "protected", "public", "readonly",
        "satisfies", "type",
    ])

    private static let rustKeywords: Set<String> = [
        "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum",
        "extern", "false", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move",
        "mut", "pub", "ref", "return", "self", "Self", "static", "struct", "super", "trait",
        "true", "type", "unsafe", "use", "where", "while",
    ]

    private static let goKeywords: Set<String> = [
        "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough",
        "false", "for", "func", "go", "goto", "if", "import", "interface", "iota", "map", "nil",
        "package", "range", "return", "select", "struct", "switch", "true", "type", "var",
    ]

    private static let pythonKeywords: Set<String> = [
        "and", "as", "assert", "async", "await", "break", "case", "class", "continue", "def",
        "del", "elif", "else", "except", "False", "finally", "for", "from", "global", "if",
        "import", "in", "is", "lambda", "match", "None", "nonlocal", "not", "or", "pass", "raise",
        "return", "True", "try", "while", "with", "yield",
    ]

    private static let cKeywords: Set<String> = [
        "auto", "break", "case", "char", "const", "continue", "default", "do", "double", "else",
        "enum", "extern", "false", "float", "for", "goto", "if", "inline", "int", "long", "NULL",
        "register", "restrict", "return", "short", "signed", "sizeof", "static", "struct",
        "switch", "true", "typedef", "union", "unsigned", "void", "volatile", "while",
    ]

    private static let cppKeywords: Set<String> = cKeywords.union([
        "alignas", "alignof", "bool", "catch", "class", "co_await", "co_return", "co_yield",
        "concept", "const_cast", "consteval", "constexpr", "constinit", "decltype", "delete",
        "dynamic_cast", "explicit", "export", "friend", "mutable", "namespace", "new", "noexcept",
        "nullptr", "operator", "private", "protected", "public", "reinterpret_cast", "requires",
        "static_assert", "static_cast", "template", "this", "throw", "try", "typeid", "typename",
        "using", "virtual",
    ])

    private static let jsonKeywords: Set<String> = ["true", "false", "null"]
    private static let yamlKeywords: Set<String> = ["true", "false", "null", "yes", "no", "on", "off"]
    private static let tomlKeywords: Set<String> = ["true", "false"]
    private static let shellKeywords: Set<String> = [
        "case", "do", "done", "elif", "else", "esac", "export", "false", "fi", "for", "function",
        "if", "in", "local", "readonly", "return", "select", "then", "true", "until", "while",
    ]
}

enum NativeWordDiff {
    private struct Token {
        let range: Range<String.Index>
        let text: Substring
    }

    private static let maxLCSTokens = 512

    static func changedRanges(
        old: String,
        new: String
    ) -> (oldRanges: [Range<String.Index>], newRanges: [Range<String.Index>]) {
        guard old != new else { return ([], []) }
        if old.isEmpty {
            return ([], [new.startIndex..<new.endIndex])
        }
        if new.isEmpty {
            return ([old.startIndex..<old.endIndex], [])
        }

        let oldTokens = tokenize(old)
        let newTokens = tokenize(new)

        var prefixCount = 0
        let minCount = min(oldTokens.count, newTokens.count)
        while prefixCount < minCount, oldTokens[prefixCount].text == newTokens[prefixCount].text {
            prefixCount += 1
        }

        var oldEnd = oldTokens.count
        var newEnd = newTokens.count
        while oldEnd > prefixCount,
              newEnd > prefixCount,
              oldTokens[oldEnd - 1].text == newTokens[newEnd - 1].text {
            oldEnd -= 1
            newEnd -= 1
        }

        let oldMid = Array(oldTokens[prefixCount..<oldEnd])
        let newMid = Array(newTokens[prefixCount..<newEnd])

        if oldMid.isEmpty {
            return ([], mergedRange(for: newMid))
        }
        if newMid.isEmpty {
            return (mergedRange(for: oldMid), [])
        }

        if oldMid.count > maxLCSTokens || newMid.count > maxLCSTokens {
            return (mergedRange(for: oldMid), mergedRange(for: newMid))
        }

        let m = oldMid.count
        let n = newMid.count
        let cols = n + 1
        var dp = Array(repeating: 0, count: (m + 1) * cols)

        for i in stride(from: m - 1, through: 0, by: -1) {
            let rowOffset = i * cols
            let nextRowOffset = (i + 1) * cols
            let oldText = oldMid[i].text
            for j in stride(from: n - 1, through: 0, by: -1) {
                if oldText == newMid[j].text {
                    dp[rowOffset + j] = dp[nextRowOffset + j + 1] + 1
                } else {
                    dp[rowOffset + j] = max(dp[nextRowOffset + j], dp[rowOffset + j + 1])
                }
            }
        }

        var oldRaw: [Range<String.Index>] = []
        var newRaw: [Range<String.Index>] = []
        var i = 0
        var j = 0
        while i < m && j < n {
            if oldMid[i].text == newMid[j].text {
                i += 1
                j += 1
            } else if dp[(i + 1) * cols + j] >= dp[i * cols + j + 1] {
                oldRaw.append(oldMid[i].range)
                i += 1
            } else {
                newRaw.append(newMid[j].range)
                j += 1
            }
        }
        while i < m {
            oldRaw.append(oldMid[i].range)
            i += 1
        }
        while j < n {
            newRaw.append(newMid[j].range)
            j += 1
        }

        return (coalesce(oldRaw), coalesce(newRaw))
    }

    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        let end = text.endIndex
        var index = text.startIndex

        while index < end {
            let ch = text[index]
            if isWordChar(ch) {
                var cursor = text.index(after: index)
                while cursor < end, isWordChar(text[cursor]) {
                    cursor = text.index(after: cursor)
                }
                tokens.append(Token(range: index..<cursor, text: text[index..<cursor]))
                index = cursor
            } else if ch.isWhitespace {
                var cursor = text.index(after: index)
                while cursor < end, text[cursor].isWhitespace {
                    cursor = text.index(after: cursor)
                }
                tokens.append(Token(range: index..<cursor, text: text[index..<cursor]))
                index = cursor
            } else {
                let next = text.index(after: index)
                tokens.append(Token(range: index..<next, text: text[index..<next]))
                index = next
            }
        }

        return tokens
    }

    private static func isWordChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_"
    }

    private static func mergedRange(for tokens: [Token]) -> [Range<String.Index>] {
        guard let first = tokens.first, let last = tokens.last else { return [] }
        return [first.range.lowerBound..<last.range.upperBound]
    }

    private static func coalesce(_ ranges: [Range<String.Index>]) -> [Range<String.Index>] {
        guard !ranges.isEmpty else { return [] }
        var merged: [Range<String.Index>] = []
        for range in ranges {
            if let last = merged.last, last.upperBound == range.lowerBound {
                merged[merged.count - 1] = last.lowerBound..<range.upperBound
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}
