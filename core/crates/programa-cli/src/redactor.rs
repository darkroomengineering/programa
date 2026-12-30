//! Hides emails and most keys in what an agent asks to do (macOS `ApprovalRedactor`), and leaves
//! paths, URLs, branches and long names as typed.
//!
//! Allow is offered only for a command this leaves unchanged, so a wrong guess costs a one-tap Allow,
//! never a shown key: when unsure, it hides. A list of shapes is never complete: a short password no
//! rule names still shows.

use std::sync::LazyLock;

use fancy_regex::Regex;

const TOKEN: &str = "<token>";

/// One shell word, quotes and escapes included; an open quote runs to the end.
const SHELL_WORD: &str = r#"(?:"(?:[^"\\]|\\[\s\S])*(?:"|\z)|'[^']*(?:'|\z)|\\[\s\S]|[^\s"'\\&])+"#;

/// A name whose value is a secret. The first words count anywhere in the name; the others only where
/// the word ends, or stands alone, so `author`, `keyboard` and `enclave` do not count. A percent
/// escape (`%3F`) ends a word.
const SECRET_NAME: &str = concat!(
    r"(?:token|secret|passw(?:or)?[dt]|passphrase|passcode|credential|cookie|signature|bearer|jwt",
    r"|api[_-]?key|access[_-]?key|private[_-]?key|session[_-]?id|mnemonic|seed[_-]?phrase|contrase[nñ]|kennwort|senha",
    r"|(?:keys?|pass)(?![a-z])|(?:(?<![a-z])|(?<=%[0-9a-f]{2}))(?:auth|sig|pat|pwd|pw|otp|pin|creds?|clave)(?![a-z]))",
);

/// What can close a name before its `=` or `:`, as in `env["TOKEN"] =`.
const NAME_END: &str = r#"[\\"'\])]*\s*"#;

/// The source may precede the reader by several pipes or follow it in a here-document.
const SECRET_READER: &str = concat!(
    r#"\bsudo\s+(?:-[A-Za-z-]+(?:(?:=|\s+)(?!-){WORD}|(?=["']){WORD})?\s+)*?(?:-[A-RT-Za-z]*S[A-Za-z]*|--stdin)(?![\w-])"#,
    r"|--(?:(?:password|passwd|token|secret)-stdin|with-token)(?![\w-])",
    r"|\bpasswd\s[^|;&\n]*?--stdin(?![\w-])|(?<![\w.-])chpasswd(?![\w./-])",
);

/// Separators inside a quoted argument do not start another command.
const SAME_COMMAND: &str =
    r#"(?:"(?:[^"\\]|\\[\s\S])*+(?:"|\z)|'[^']*+(?:'|\z)|\\[\s\S]|[^|;&"'\\\s]++|{H})*?"#;

/// The shapes to hide, in order, with what replaces them.
const PATTERNS: &[(&str, &str)] = &[
    // <password>value</password>. First, so no placeholder reads as a tag.
    (
        r"(?i)(<[\w:.-]*{NAME}[\w:.-]*(?:\s[^<>]*)?>)[^<]+(?=</)",
        "$1<token>",
    ),
    (r"-----BEGIN[\s\S]*?(?:-----END[^-]*-----|\z)", TOKEN),
    // Credentials in a URL: scheme://user:secret@host.
    (
        r#"(?i)([a-z][a-z0-9+.-]*://)(?:[^\s"'/]+|[^\s"'/:@]+:[^\s"'@]+)@"#,
        "$1<token>@",
    ),
    // A header's whole value, up to the quote that ends it.
    (
        r#"(?i)\b((?:authorization|cookie){END}[:=,]\s*[\\"']*)[^\s"'](?:[^"'\r\n]|["'](?=["'$\w]))*"#,
        "$1<token>",
    ),
    (r#"(?i)\b(bearer[\s:=]+["']*)[^\s"']+"#, "$1<token>"),
    // Commands that store secrets: the rest goes, since the names say nothing.
    (
        r"(?i)(\bsecrets?\s+set\s+|--from-literal[=\s]+|\bheroku(?:\.exe)?\s(?:{SAME}\s)?config[: ](?:set|add)\s+)(?:{WORD}|\s)+",
        "$1<token>",
    ),
    // --password value, --api-key value, -token value.
    (
        r"(?i)(?<![\w-])(--?[\w-]*{NAME}[\w-]*+\s+)(?!--){WORD}",
        "$1<token>",
    ),
    // TOKEN=value and ?key=value, also percent-encoded; inside quotes the value may hold spaces.
    (
        r#"(?i)(?<![\w.-])([\w.-]*{NAME}[\w.-]*+{END}(?:[:+?!]?=[>=~]?|%(?:25)*3D)\s*){WORD}(?:[^"'&\r\n]*(?=["']))?"#,
        "$1<token>",
    ),
    // "password": "value", X-Api-Key: value and ["--password", "value"].
    (
        r#"(?i)(?<![\w.-])([\w.-]*{NAME}[\w.-]*+{END}(?::(?!:)|%(?:25)*3A|(?<=["']),(?=\s*\\?["']))\s*)(?:(?=["'\\]){WORD}|[^\s"'][^"'\r\n]*)"#,
        "$1<token>",
    ),
    // SQL dialects disagree on quoting. A doubled or escaped quote can start another secret fragment.
    (
        r#"(?i)(\b(?:password|passwd|identified\s+(?:with\s+[\\"'`]*[\w-]+[\\"'`]*\s+)?(?:by|as))\s+)["'\\][\s\S]*"#,
        "$1<token>",
    ),
    // aws configure set aws_secret_access_key value.
    (
        r"(?i)(\bset\s+(?:-\w+\s+)*[\w./:@-]*{NAME}[\w.-]*+\s+)(?!-){WORD}",
        "$1<token>",
    ),
    // curl -u user:secret, also joined to other flags. A numeric pair is a user and group id.
    (
        r#"(?i)(?<!\S)((?:-[a-z]*u|--user|--proxy-user)(?:\s+|=)?)(?!\d+:\d+(?!\S)|[a-z][a-z0-9+.-]*://)(?:"[^":]*:[^"]*"?|'[^':]*:[^']*'?|[^\s"':]+:\S+)"#,
        "$1<token>",
    ),
    // Tools that take a secret in a short flag: the rest of the command goes, since a flag can repeat.
    (
        r"((?<![\w.-])(?i:(?:https?|xhs?)(?:\.exe)?){H}(?:{SAME}{H})?-[A-Za-z]*?a(?:{H}+|=)?)(?!{H}){WORD}",
        "$1<token>",
    ),
    (
        concat!(
            r"\b((?i:(?:mysql\w*|mariadb\w*|mongo\w*|sqlcmd|cqlsh|ldap\w+|sshpass|redis-cli|7z\w*|altool|security)(?:\.exe)?",
            r"|(?:(?:docker|podman|az)(?:\.exe)?|helm(?:\.exe)?{H}+registry){H}+login)",
            r"{H}(?:{SAME}{H})?-[pPabw][=\t ]*|(?i:(?:zip|unzip)(?:\.exe)?){H}(?:{SAME}{H})?-[A-Za-z]*P{H}*",
            r"|(?i:lftp(?:\.exe)?){H}(?:{SAME}{H})?-u{H}*)(?!\s)(?:{WORD}|{H})+",
        ),
        "$1<token>",
    ),
    // Bytes or groups of hex: a1:b2:c3:…. A MAC address is six bytes, so it stays.
    (
        r"(?i)(?<!\w)(?:(?:[0-9a-f]{2}[: ]){7,}[0-9a-f]{2}|(?:[0-9a-f]{4,8}[: ]){3,}[0-9a-f]{4,8})(?!\w)",
        TOKEN,
    ),
    // Prefixes providers put on their keys. A JWT starts with `eyJ`, which is `{"` in base64.
    (
        r"(?i)(?<![a-z0-9])(?:(?:sk|rk|pk|sess)[_-][\w.-]{6,}|gh[opusr]_\w{4,}|github_pat_\w{4,}|glpat-[\w-]{4,}|xox[a-z]-[\w-]{4,}|xapp-[\w-]{4,})",
        TOKEN,
    ),
    (
        r"(?<![A-Za-z0-9])(?:(?:AKIA|ASIA)[A-Z0-9]{8,}|AIza[\w-]{16,}|eyJ[\w-]{6,}(?:\.[\w-]*)*)",
        TOKEN,
    ),
    (
        r"[\p{L}\p{N}._%+-]+(?:@|%40)[\p{L}\p{N}.-]+\.\p{L}{2,}",
        "<email>",
    ),
    // A rule above can stop at a joiner inside a UUID, so what is joined to a hidden part goes too.
    (r"(<(?:token|email)>)[-_][\w-]*", "$1"),
];

fn regex(pattern: &str) -> Option<Regex> {
    let pattern = pattern
        .replace("{SAME}", SAME_COMMAND)
        .replace("{H}", r"[\t\p{Zs}]")
        .replace("{WORD}", SHELL_WORD)
        .replace("{NAME}", SECRET_NAME)
        .replace("{END}", NAME_END);
    Regex::new(&pattern).ok()
}

/// `PATTERNS`, compiled; None when one does not compile, which hides every text.
static RULES: LazyLock<Option<Vec<(Regex, &str)>>> = LazyLock::new(|| {
    PATTERNS
        .iter()
        .map(|(pattern, replacement)| Some((regex(pattern)?, *replacement)))
        .collect()
});

/// `text` with emails and most keys replaced. A text the rules cannot finish is hidden whole.
pub fn redact(text: &str) -> String {
    // A line continuation in sh, PowerShell or cmd.exe can separate a flag from the tool.
    let continued = text.split_inclusive('\n').any(|line| {
        line.ends_with('\n')
            && line
                .trim_end_matches(['\r', '\n'])
                .ends_with(['\\', '`', '^'])
    });
    if continued || reads_secret_elsewhere(text) {
        return TOKEN.to_owned();
    }
    let named = RULES.as_ref().and_then(|rules| {
        rules
            .iter()
            .try_fold(text.to_owned(), |text, (rule, replacement)| {
                let hidden = rule.try_replacen(&text, 0, *replacement).ok()?;
                Some(hidden.into_owned())
            })
    });
    named
        .and_then(|named| hiding_key_like_runs(&named))
        .unwrap_or_else(|| TOKEN.to_owned())
}

/// Whether `text` hands a tool a secret from a place no pattern can point at, such as
/// `cat file | sudo -S`.
pub fn reads_secret_elsewhere(text: &str) -> bool {
    static READER: LazyLock<Option<Regex>> = LazyLock::new(|| regex(SECRET_READER));
    READER
        .as_ref()
        .is_none_or(|rule| rule.is_match(text).unwrap_or(true))
}

/// Whether the letters of a command can read as another one: right-to-left letters swap places on
/// screen, and a word that mixes Latin with Cyrillic or Greek letters (`gіthub`) passes for a Latin
/// one. The ranges are the blocks Unicode reserves for right-to-left scripts.
pub fn can_read_as_another_command(command: &str) -> bool {
    matches(
        concat!(
            r"[\x{0590}-\x{08FF}\x{FB1D}-\x{FDFF}\x{FE70}-\x{FEFE}\x{10800}-\x{10FFF}\x{1E800}-\x{1EFFF}]",
            r"|\p{Latin}[\p{L}\p{M}\p{N}]*[\p{Cyrillic}\p{Greek}]",
            r"|[\p{Cyrillic}\p{Greek}][\p{L}\p{M}\p{N}]*\p{Latin}",
        ),
        command,
    )
}

/// Whether the pattern is in the text; a text it cannot finish counts, since these mark a danger.
fn matches(pattern: &str, text: &str) -> bool {
    regex(pattern).is_none_or(|regex| regex.is_match(text).unwrap_or(true))
}

/// Shorter than this, letters and digits are a version, a ticket, a short commit hash or a
/// container id.
const KEY_LENGTH: usize = 16;

/// Hides each run of pieces joined by `-`, `_`, `/`, `.`, `+`, `~` or `%` that holds a key. A key can
/// contain those joiners itself (base64), so a run is judged as a whole and hidden as a whole.
fn hiding_key_like_runs(text: &str) -> Option<String> {
    let run = regex(r"[A-Za-z0-9][A-Za-z0-9_/.+~%-]*")?;
    let uuid = regex(r"(?i)[0-9a-f]{8}(?:[-_][0-9a-f]{4}){3}[-_][0-9a-f]{12}")?;
    let mut result = String::new();
    let mut end = 0;
    for found in run.find_iter(text) {
        let found = found.ok()?;
        result.push_str(&text[end..found.start()]);
        // A UUID, which the pieces miss when they are all digits or all letters.
        let holds = uuid.is_match(found.as_str()).ok()? || holds_key(found.as_str());
        result.push_str(if holds { TOKEN } else { found.as_str() });
        end = found.end();
    }
    result.push_str(&text[end..]);
    Some(result)
}

fn holds_key(run: &str) -> bool {
    let mut scrambled = 0;
    for piece in run.split(|letter: char| !letter.is_ascii_alphanumeric()) {
        let words = words(piece);
        if reads_as_name(&words, piece.len()) {
            continue;
        }
        if piece.len() >= KEY_LENGTH {
            return true;
        }
        // `K7MDENG` or `41d4`, which a joiner may have cut from a longer key. A lone `src` or `2935`
        // is no sign.
        if words.len() > 1 {
            scrambled += piece.len();
        }
    }
    scrambled >= KEY_LENGTH
}

/// The camel-case humps, acronyms and numbers of an ASCII piece: `iOS26SimulatorTests` is i, OS, 26,
/// Simulator, Tests.
fn words(piece: &str) -> Vec<&str> {
    let bytes = piece.as_bytes();
    let run = |from: usize, of: fn(&u8) -> bool| {
        from + bytes[from..].iter().take_while(|byte| of(byte)).count()
    };
    let mut words = Vec::new();
    let mut start = 0;
    while start < bytes.len() {
        let end = if bytes[start].is_ascii_digit() {
            run(start, u8::is_ascii_digit)
        } else {
            let capitals = run(start, u8::is_ascii_uppercase);
            let small = run(capitals, u8::is_ascii_lowercase);
            match (capitals - start, small > capitals) {
                // The last capital of a run belongs to the word after it.
                (2.., true) => capitals - 1,
                (_, true) => small,
                (_, false) => capitals,
            }
        };
        words.push(&piece[start..end]);
        start = end;
    }
    words
}

/// A long piece reads as a name when it has at most one number and most of it is pronounceable words
/// of a believable length.
fn reads_as_name(words: &[&str], length: usize) -> bool {
    let numbers = words
        .iter()
        .filter(|word| word.starts_with(|first: char| first.is_ascii_digit()))
        .count();
    if length * 2 < words.len() * 7 || numbers >= 2 {
        return false;
    }
    let is_vowel = |letter: char| "aeiouAEIOU".contains(letter);
    let spelled: usize = words
        .iter()
        .filter(|word| {
            let vowels = word.chars().filter(|letter| is_vowel(*letter)).count();
            // An acronym is short; a long run of capitals is base32.
            let capitals = word.chars().all(|letter| letter.is_ascii_uppercase());
            if !(3..if capitals { 8 } else { 24 }).contains(&word.len()) || vowels == 0 {
                return false;
            }
            let consonants = word
                .split(|letter: char| is_vowel(letter) || "yY".contains(letter))
                .map(str::len)
                .max()
                .unwrap_or(0);
            word.len() < 12 || (vowels * 4 >= word.len() && consonants < 5)
        })
        .map(|word| word.len())
        .sum();
    spelled * 10 >= length * 7
}
