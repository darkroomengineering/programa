import Foundation

/// Hides emails and anything that looks like a key in what Claude Code asks to do, and leaves paths, URLs, branches
/// and long names as typed. Allow is offered only for a command this leaves unchanged, so a wrong guess costs a
/// one-tap Allow, never a shown key: when unsure, it hides.
enum ClaudeApprovalRedactor {
    static func redact(_ text: String) -> String {
        let named = patterns.reduce(text) {
            $0.replacingOccurrences(of: $1.pattern, with: $1.replacement, options: .regularExpression)
        }
        return hidingKeyLikeRuns(named)
    }

    /// One shell word, quotes and escapes included; an open quote runs to the end.
    private static let shellWord = #"(?:"(?:[^"\\]|\\[\s\S])*(?:"|\z)|'[^']*(?:'|\z)|\\[\s\S]|[^\s"'\\&])+"#

    /// A name whose value is a secret. The first words count anywhere in the name; the others only where the word
    /// ends, or stands alone, so `author`, `keyboard` and `pattern` do not count.
    private static let secretName = #"(?:token|secret|passw(?:or)?d|passphrase|passcode|credential|cookie|signature|bearer|jwt"#
        + #"|api[_-]?key|access[_-]?key|private[_-]?key|session[_-]?id"#
        + #"|(?:keys?|pass)(?![a-z])|(?<![a-z])(?:auth|sig|pat|pwd|pw|otp|pin)(?![a-z]))"#

    private static let patterns: [(pattern: String, replacement: String)] = [
        (#"-----BEGIN[\s\S]*?(?:-----END[^-]*-----|\z)"#, "<token>"),
        // Credentials in a URL: scheme://user:secret@host.
        (#"(?i)([a-z][a-z0-9+.-]*://)(?:[^\s"'/]+|[^\s"'/:@]+:[^\s"'@]+)@"#, "$1<token>@"),
        // A header's whole value, up to the quote that ends it.
        (#"(?i)\b((?:authorization|cookie)\\?["']?\s*[:=]\s*\\?["']?)[^\s"'](?:[^"'\r\n]|["'](?=["'$\w]))*"#, "$1<token>"),
        (#"(?i)\b(bearer[\s:=]+["']*)[^\s"']+"#, "$1<token>"),
        // --password value, --api-key value, -token value.
        (#"(?i)(?<![\w-])(--?[\w-]*"# + secretName + #"[\w-]*+\s+)(?!--)"# + shellWord, "$1<token>"),
        // TOKEN=value and ?key=value; inside quotes the value may hold spaces.
        (#"(?i)(?<![\w.-])([\w.-]*"# + secretName + #"[\w.-]*+\]?\\?["']?\s*=\s*)"# + shellWord + #"(?:[^"'&\r\n]*(?=["']))?"#,
         "$1<token>"),
        // "password": "value" and X-Api-Key: value.
        (#"(?i)(?<![\w.-])([\w.-]*"# + secretName + #"[\w.-]*+\\?["']?\s*:(?!:)\s*)(?:(?=["'\\])"# + shellWord + #"|[^\s"'][^"'\r\n]*)"#,
         "$1<token>"),
        // aws configure set aws_secret_access_key value.
        (#"(?i)(\bset\s+(?:-\w+\s+)*[\w./:@-]*"# + secretName + #"[\w.-]*+\s+)(?!-)"# + shellWord, "$1<token>"),
        // curl -u user:secret. A numeric pair is a user and group id.
        (#"(?i)(?<!\S)((?:-u|--user|--proxy-user)(?:\s+|=)?)(?!\d+:\d+(?!\S)|[a-z][a-z0-9+.-]*://)"#
            + #"(?:"[^":]*:[^"]*"?|'[^':]*:[^']*'?|[^\s"':]+:\S+)"#, "$1<token>"),
        // Tools that take a secret in a short flag: the rest of the command goes, since a flag can repeat.
        (#"\b((?:mysql\w*|mariadb\w*|sshpass|redis-cli|(?:docker|podman)\s+login|gh\s+secret\s+set|security)\s(?:[^|;&]*?\s)?(?:-[pabw]|--body)[\s=]*)(?![\s-])(?:"#
            + shellWord + #"|\s)+"#, "$1<token>"),
        // Prefixes providers put on their keys. A JWT starts with `eyJ`, which is `{"` in base64.
        (#"(?i)(?<![a-z0-9])(?:(?:sk|rk|pk|sess)[_-][\w.-]{6,}|gh[opusr]_\w{4,}|github_pat_\w{4,}|glpat-[\w-]{4,}|xox[a-z]-[\w-]{4,}|xapp-[\w-]{4,})"#,
         "<token>"),
        (#"(?<![A-Za-z0-9])(?:(?:AKIA|ASIA)[A-Z0-9]{8,}|AIza[\w-]{16,}|eyJ[\w-]{6,}(?:\.[\w-]*)*)"#, "<token>"),
        (#"[\p{L}\p{N}._%+-]+(?:@|%40)[\p{L}\p{N}.-]+\.\p{L}{2,}"#, "<email>"),
    ]

    // MARK: - Key-like runs

    /// Shorter than this, letters and digits are a version, a ticket, a short commit hash or a container id.
    private static let keyLength = 16

    /// Hides each run of pieces joined by `-`, `_`, `/`, `.`, `+`, `~` or `%` that holds a key. A key can contain
    /// those joiners itself (base64), so a run is judged as a whole and hidden as a whole.
    private static func hidingKeyLikeRuns(_ text: String) -> String {
        var result = ""
        var rest = text[...]
        while let range = rest.range(of: #"[A-Za-z0-9][A-Za-z0-9_/.+~%-]*"#, options: .regularExpression) {
            result += rest[..<range.lowerBound]
            result += holdsKey(rest[range]) ? "<token>" : rest[range]
            rest = rest[range.upperBound...]
        }
        return result + rest
    }

    private static func holdsKey(_ run: Substring) -> Bool {
        var scrambled = 0
        for piece in run.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            let words = self.words(in: piece)
            if readsAsName(words, length: piece.count) { continue }
            if piece.count >= keyLength { return true }
            // `K7MDENG` or `41d4`, which a joiner may have cut from a longer key. A lone `src` or `2935` is no sign.
            if words.count > 1 { scrambled += piece.count }
        }
        return scrambled >= keyLength
    }

    /// The camel-case humps, acronyms and numbers of a piece: `iOS26SimulatorTests` is i, OS, 26, Simulator, Tests.
    private static func words(in piece: Substring) -> [Substring] {
        var words: [Substring] = []
        var rest = piece
        while let range = rest.range(of: "[A-Z]+(?![a-z])|[A-Z]?[a-z]+|[0-9]+", options: .regularExpression) {
            words.append(rest[range])
            rest = rest[range.upperBound...]
        }
        return words
    }

    /// A long piece reads as a name when it has at most one number and most of it is pronounceable words of a
    /// believable length.
    private static func readsAsName(_ words: [Substring], length: Int) -> Bool {
        guard length * 2 >= words.count * 7, words.filter({ $0.first?.isNumber == true }).count < 2 else { return false }
        let spelled = words.filter { word in
            let vowels = word.filter { "aeiouAEIOU".contains($0) }.count
            // An acronym is short; a long run of capitals is base32.
            guard (3..<(word.allSatisfy(\.isUppercase) ? 8 : 24)).contains(word.count), vowels > 0 else { return false }
            return word.count < 12 || vowels * 4 >= word.count
                && word.range(of: "[b-df-hj-np-tv-xzB-DF-HJ-NP-TV-XZ]{5}", options: .regularExpression) == nil
        }
        return spelled.reduce(0) { $0 + $1.count } * 10 >= length * 7
    }
}
