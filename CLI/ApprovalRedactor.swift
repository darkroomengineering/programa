import Foundation

/// Hides emails and most keys in what an agent asks to do, and leaves paths, URLs, branches and long names as typed.
/// Allow is offered only for a command this leaves unchanged, so a wrong guess costs a one-tap Allow, never a shown
/// key: when unsure, it hides. A list of shapes is never complete: a short password no rule names still shows.
nonisolated enum ApprovalRedactor {
    static func isCommandTool(_ tool: String) -> Bool {
        // A remote tool name may end in "shell" without running a local command.
        ["bash", "shell", "exec", "command", "terminal", "shell_command", "exec_command"].contains(tool.lowercased())
    }

    /// Mixed-script words, compatibility forms and right-to-left text can read as another command.
    static func canReadAsAnotherCommand(_ command: String) -> Bool {
        let word = #"[\p{L}\p{M}\p{N}]*"#, other = #"[\p{L}&&[\P{Latin}]]"#
        let ambiguous = #"[\p{bc=R}\p{bc=AL}\p{bc=AN}\x{2100}-\x{214F}\x{FF01}-\x{FF5E}\x{1D400}-\x{1D7FF}]"#
        return command.range(
            of: ambiguous + #"|\p{Latin}"# + word + other + "|" + other + word + #"\p{Latin}"#,
            options: .regularExpression
        ) != nil
    }

    static func redact(_ text: String) -> String {
        // The input may come from any upstream command, a continuation or a here-document.
        if text.range(of: #"[\\`^]\r?\n"#, options: .regularExpression) != nil || readsSecretElsewhere(text) {
            return "<token>"
        }
        guard let compiledPatterns else { return "<token>" }
        let named = compiledPatterns.reduce(text) { value, rule in
            let range = NSRange(location: 0, length: value.utf16.count)
            return rule.expression.stringByReplacingMatches(in: value, range: range, withTemplate: rule.replacement)
        }
        return hidingKeyLikeRuns(named)
    }

    /// One shell word, quotes and escapes included; an open quote runs to the end.
    private static let shellWord = #"(?:"(?:[^"\\]|\\[\s\S])*(?:"|\z)|'[^']*(?:'|\z)|\\[\s\S]|[^\s"'\\&])+"#

    /// A name whose value is a secret. The first words count anywhere in the name; the others only where the word
    /// ends, or stands alone, so `author`, `keyboard` and `enclave` do not count. A percent escape (`%3F`) ends a word.
    private static let secretName = #"(?:token|secret|passw(?:or)?[dt]|passphrase|passcode|credential|cookie|signature|bearer|jwt"#
        + #"|api[_-]?key|access[_-]?key|private[_-]?key|session[_-]?id|mnemonic|seed[_-]?phrase|contrase[nñ]|kennwort|senha"#
        + #"|(?:keys?|pass)(?![a-z])|(?:(?<![a-z])|(?<=%[0-9a-f]{2}))(?:auth|sig|pat|pwd|pw|otp|pin|creds?|clave)(?![a-z]))"#

    /// What can close a name before its `=` or `:`, as in `env["TOKEN"] =`.
    private static let nameEnd = #"[\\"'\])]*\s*"#

    /// `sudo` told to read the password from its input. An option's value, such as a prompt, may be quoted.
    private static let sudoStdin =
        #"\bsudo\s+(?:-[A-Za-z-]+(?:(?:=|\s+)(?!-)\#(shellWord)|(?=["'])\#(shellWord))?\s+)*?(?:-[A-RT-Za-z]*S[A-Za-z]*|--stdin)(?![\w-])"#

    /// A command that reads a secret from its input: `sudo`, a `--password-stdin` style flag, `gh auth login
    /// --with-token`, `passwd --stdin` or `chpasswd`.
    private static let secretReader =
        #"(?:\#(sudoStdin)|--(?:(?:password|passwd|token|secret)-stdin|with-token)(?![\w-])"#
        + #"|\bpasswd\s[^|;&\n]*?--stdin(?![\w-])|(?<![\w.-])chpasswd(?![\w./-]))"#

    /// The arguments before a flag of the same command. A `|`, `;` or `&` inside quotes does not end the command.
    private static let sameCommand = #"(?:"(?:[^"\\]|\\[\s\S])*+(?:"|\z)|'[^']*+(?:'|\z)|\\[\s\S]|[^|;&"'\\\s]++|\h)*?"#

    /// Tools whose short flag takes a secret, up to where the secret starts.
    private static let shortFlag =
        #"\b(?:(?i:(?:mysql\w*|mariadb\w*|mongo\w*|sqlcmd|cqlsh|ldap\w+|sshpass|redis-cli|7z\w*|altool|security)(?:\.exe)?"#
        + #"|(?:(?:docker|podman|az)(?:\.exe)?|helm(?:\.exe)?\h+registry)\h+login)\h(?:\#(sameCommand)\h)?-[pPabw][=\h]*"#
        + #"|(?i:(?:zip|unzip)(?:\.exe)?)\h(?:\#(sameCommand)\h)?-[A-Za-z]*P\h*|(?i:lftp(?:\.exe)?)\h(?:\#(sameCommand)\h)?-u\h*)"#

    private static let reader = try? NSRegularExpression(pattern: secretReader)

    /// Whether `text` hands a tool a secret from a place no pattern can point at, such as `cat file | sudo -S`.
    static func readsSecretElsewhere(_ text: String) -> Bool {
        guard let reader else { return true }
        let range = NSRange(location: 0, length: text.utf16.count)
        return reader.rangeOfFirstMatch(in: text, range: range).location != NSNotFound
    }

    // Keep every rule in order. If even one fails to compile, hide the entire input.
    private static let compiledPatterns = try? patterns.map {
        (expression: try NSRegularExpression(pattern: $0.pattern), replacement: $0.replacement)
    }

    private static let patterns: [(pattern: String, replacement: String)] = [
        // <password>value</password>. First, so no placeholder reads as a tag.
        (#"(?i)(<[\w:.-]*"# + secretName + #"[\w:.-]*(?:\s[^<>]*)?>)[^<]+(?=</)"#, "$1<token>"),
        (#"-----BEGIN[\s\S]*?(?:-----END[^-]*-----|\z)"#, "<token>"),
        // Credentials in a URL: scheme://user:secret@host.
        (#"(?i)([a-z][a-z0-9+.-]*://)(?:[^\s"'/]+|[^\s"'/:@]+:[^\s"'@]+)@"#, "$1<token>@"),
        // A header's whole value, up to the quote that ends it.
        (#"(?i)\b((?:authorization|cookie)"# + nameEnd + #"[:=,]\s*[\\"']*)[^\s"'](?:[^"'\r\n]|["'](?=["'$\w]))*"#, "$1<token>"),
        (#"(?i)\b(bearer[\s:=]+["']*)[^\s"']+"#, "$1<token>"),
        // Commands that store secrets: the rest goes, since the names say nothing.
        (#"(?i)(\bsecrets?\s+set\s+|--from-literal[=\s]+|\bheroku(?:\.exe)?\s(?:\#(sameCommand)\s)?config[: ](?:set|add)\s+)(?:\#(shellWord)|\s)+"#,
         "$1<token>"),
        // --password value, --api-key value, -token value.
        (#"(?i)(?<![\w-])(--?[\w-]*"# + secretName + #"[\w-]*+\s+)(?!--)"# + shellWord, "$1<token>"),
        // TOKEN=value and ?key=value, also percent-encoded; inside quotes the value may hold spaces.
        (#"(?i)(?<![\w.-])([\w.-]*"# + secretName + #"[\w.-]*+"# + nameEnd + #"(?:[:+?!]?=[>=~]?|%(?:25)*3D)\s*)"# + shellWord
            + #"(?:[^"'&\r\n]*(?=["']))?"#, "$1<token>"),
        // "password": "value", X-Api-Key: value and ["--password", "value"].
        (#"(?i)(?<![\w.-])([\w.-]*"# + secretName + #"[\w.-]*+"# + nameEnd + #"(?::(?!:)|%(?:25)*3A|(?<=["']),(?=\s*\\?["']))\s*)(?:(?=["'\\])"#
            + shellWord + #"|[^\s"'][^"'\r\n]*)"#, "$1<token>"),
        // SQL dialects disagree on escaped and doubled quotes. Hide the remainder.
        (#"(?i)(\b(?:password|passwd|identified\s+(?:with\s+[\\"'`]*[\w-]+[\\"'`]*\s+)?(?:by|as))\s+)["'\\][\s\S]*"#,
         "$1<token>"),
        // aws configure set aws_secret_access_key value.
        (#"(?i)(\bset\s+(?:-\w+\s+)*[\w./:@-]*"# + secretName + #"[\w.-]*+\s+)(?!-)"# + shellWord, "$1<token>"),
        // curl -u user:secret, also joined to other flags. A numeric pair is a user and group id.
        (#"(?i)(?<!\S)((?:-[a-z]*u|--user|--proxy-user)(?:\s+|=)?)(?!\d+:\d+(?!\S)|[a-z][a-z0-9+.-]*://)"#
            + #"(?:"[^":]*:[^"]*"?|'[^':]*:[^']*'?|[^\s"':]+:\S+)"#, "$1<token>"),
        // HTTPie's -a user:password, also joined to other flags.
        (#"((?<![\w.-])(?i:(?:https?|xhs?)(?:\.exe)?)\h(?:\#(sameCommand)\h)?-[A-Za-z]*?a(?:\h+|=)?)(?!\h)\#(shellWord)"#, "$1<token>"),
        // Tools that take a secret in a short flag: the rest of the command goes, since a flag can repeat.
        (#"(\#(shortFlag))(?!\s)(?:\#(shellWord)|\h)+"#, "$1<token>"),
        // Bytes or groups of hex: a1:b2:c3:…. A MAC address is six bytes, so it stays.
        (#"(?i)(?<!\w)(?:(?:[0-9a-f]{2}[: ]){7,}[0-9a-f]{2}|(?:[0-9a-f]{4,8}[: ]){3,}[0-9a-f]{4,8})(?!\w)"#, "<token>"),
        // Prefixes providers put on their keys. A JWT starts with `eyJ`, which is `{"` in base64.
        (#"(?i)(?<![a-z0-9])(?:(?:sk|rk|pk|sess)[_-][\w.-]{6,}|gh[opusr]_\w{4,}|github_pat_\w{4,}|glpat-[\w-]{4,}|xox[a-z]-[\w-]{4,}|xapp-[\w-]{4,})"#,
         "<token>"),
        (#"(?<![A-Za-z0-9])(?:(?:AKIA|ASIA)[A-Z0-9]{8,}|AIza[\w-]{16,}|eyJ[\w-]{6,}(?:\.[\w-]*)*)"#, "<token>"),
        (#"[\p{L}\p{N}._%+-]+(?:@|%40)[\p{L}\p{N}.-]+\.\p{L}{2,}"#, "<email>"),
        // A rule above can stop at a joiner inside a UUID, so what is joined to a hidden part goes with it.
        (#"(<(?:token|email)>)[-_][\w-]*"#, "$1"),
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
        // A UUID, which the pieces below miss when they are all digits or all letters.
        if run.range(of: #"(?i)[0-9a-f]{8}(?:[-_][0-9a-f]{4}){3}[-_][0-9a-f]{12}"#, options: .regularExpression) != nil { return true }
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
