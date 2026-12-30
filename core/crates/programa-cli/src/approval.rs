//! What an agent asks to do, as the approval cards on this PC and the phone show it (macOS
//! `describePermissionRequest`), with emails and most keys hidden (`redactor.rs`).

use serde_json::Value;

use crate::redactor::{can_read_as_another_command, reads_secret_elsewhere, redact};

/// The text of an approval whose whole command is shown starts with this.
const RUN_PREFIX: &str = "Permission to run: ";

/// The inputs a command card shows, or that do not change what the command does.
const COMMAND_CARD_INPUTS: &[&str] = &["command", "description", "timeout", "run_in_background"];

/// The longest command text a card gets, and the longest of anything else, in characters.
const COMMAND_LENGTH: usize = 900;
const TEXT_LENGTH: usize = 180;

/// What a PermissionRequest hook's tool call wants to do, in one line.
///
/// The phone allows a command whose text it shows, so that text must read exactly as the command. One
/// that the single line changes (a script of several lines, a run of spaces, a tab, a no-break space),
/// with something hidden, with an argument that can't be quoted faithfully, with letters that can
/// read as another command, or with inputs the card leaves out ends in "…", which has no Allow.
pub fn describe(request: &Value) -> Option<String> {
    let tool = request["tool_name"]
        .as_str()
        .filter(|tool| !tool.is_empty())?;
    let input = &request["tool_input"];
    let argv: Option<Vec<&str>> = input["command"]
        .as_array()
        .and_then(|parts| parts.iter().map(Value::as_str).collect());
    let command = input["command"]
        .as_str()
        .map(str::to_owned)
        .or_else(|| argv.as_deref().map(shell_line))
        .or_else(|| input["cmd"].as_str().map(str::to_owned))
        .filter(|command| !command.trim().is_empty());
    // An MCP tool can end in "shell" without running anything on this machine.
    let runs = matches!(
        tool.to_ascii_lowercase().as_str(),
        "bash" | "shell" | "exec" | "command" | "terminal" | "shell_command" | "exec_command"
    );
    if let Some(command) = command.filter(|_| runs) {
        // The part past the display limit can identify a secret in the first word.
        if command.chars().nth(COMMAND_LENGTH).is_some() {
            return Some(format!("{RUN_PREFIX}<token> …"));
        }
        let command = command.trim();
        let shown = single_line(&redact(command));
        let omits = input.as_object().is_some_and(|input| {
            input
                .keys()
                .any(|key| !COMMAND_CARD_INPUTS.contains(&key.as_str()))
        });
        let unfaithful = shown != command
            || argv.is_some_and(|parts| parts.iter().any(|part| part.contains('\'')))
            || reads_secret_elsewhere(command)
            || can_read_as_another_command(command)
            || omits;
        let text = format!("{RUN_PREFIX}{shown}{}", if unfaithful { " …" } else { "" });
        return Some(truncate(&text, COMMAND_LENGTH));
    }
    let path = ["file_path", "path"]
        .iter()
        .find_map(|key| input[*key].as_str().filter(|path| !path.is_empty()));
    let text = match path {
        Some(path) => format!("Permission to use {tool} on {}", redact(file_name(path))),
        None => format!("Permission to use {tool}"),
    };
    Some(short_text(&single_line(&text)))
}

fn shell_line(parts: &[&str]) -> String {
    parts
        .iter()
        .map(
            |part| match part.is_empty() || part.contains(char::is_whitespace) {
                true => format!("'{part}'"),
                false => (*part).to_owned(),
            },
        )
        .collect::<Vec<_>>()
        .join(" ")
}

fn file_name(path: &str) -> &str {
    let trimmed = path.trim_end_matches(['/', '\\']);
    trimmed
        .rsplit(['/', '\\'])
        .next()
        .filter(|name| !name.is_empty())
        .unwrap_or(path)
}

fn single_line(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// The toast needs the ellipsis to recognize an incomplete question or notification.
pub fn short_text(text: &str) -> String {
    truncate(text, TEXT_LENGTH)
}

fn truncate(text: &str, length: usize) -> String {
    if text.chars().nth(length).is_none() {
        return text.to_owned();
    }
    text.chars().take(length - 1).chain(['…']).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn bash(command: &str) -> String {
        describe(&json!({ "tool_name": "Bash", "tool_input": { "command": command } })).unwrap()
    }

    /// The cases of tests/test_cli_registry_behavior.py, so both apps hide the same.
    #[test]
    fn a_command_is_shown_as_typed() {
        let slow = format!("sudo{}", " -a==b".repeat(100));
        for command in [
            "cat /etc/hosts",
            "cat Sources/App.swift",
            "./scripts/build.sh",
            "git diff origin/main",
            "curl https://example.com",
            "npm i @darkroom/ui",
            "git switch franco/inc-2935-phone-paths-with-a-long-name",
            "cat ~/Developer/app/README.md",
            "ls /usr/local/bin",
            "git show ca0bcb94",
            "cat docs/keyboard-shortcuts.md",
            "swift test --filter TerminalNotificationStoreTests/testAnApprovalBannerNamesNoPath",
            "cargo test auth::tests::login",
            "docker run --user 1000:1000 alpine:3.20",
            "docker login registry.example.com",
            "gh auth login --web",
            "http example.com/items",
            "az login --tenant example",
            "helm registry logout registry.example.com",
            "heroku config -a demo",
            "sudo pacman -S foo",
            "arp -a 00:1a:2b:3c:4d:5e",
            "ssh -p 2222 host ls",
            r#"git commit -m "arregla la sesión y añade más caché""#,
            r#"git commit -m "通知の表示を直す""#,
            r#"git commit -m "исправить sync""#,
            r"type C:\repo\Sources\App.cs",
            "ls | wc -l",
            // Built to make the `sudo` rule try every split of `==`: it must finish.
            &slow,
        ] {
            assert_eq!(bash(command), format!("{RUN_PREFIX}{command}"));
        }
    }

    #[test]
    fn emails_and_keys_are_hidden_and_cut_the_command_off() {
        for (command, secret) in [
            ("git log --author me@example.com", "me@example.com"),
            (concat!("echo sk-", "abcdefghijklmnop"), "abcdefghijklmnop"),
            (concat!("echo rk-", "test-abcdef"), "abcdef"),
            (concat!("echo ghp_", "abcdefghijkl"), "abcdefghijkl"),
            (concat!("echo github_pat_", "11ABCDEFG0"), "11ABCDEFG0"),
            (concat!("echo xoxb-", "123456789012-abcdef"), "123456789012"),
            (concat!("echo AKIA", "IOSFODNN7EXAMPLE"), "IOSFODNN7"),
            (
                concat!("echo eyJhbGciOiJIUzI1NiJ9.", "eyJzdWIiOiIxIn0.c2lnbmF0dXJl"),
                "c2lnbmF0dXJl",
            ),
            (
                r#"curl -H "Authorization: Bearer hunter2" https://example.com"#,
                "hunter2",
            ),
            (
                "curl -H 'X-Api-Key: hunter2 hunter3' https://example.com",
                "hunter",
            ),
            ("TOKEN=hunter2 make deploy", "hunter2"),
            (r#"DB_PASSWORD="hunter2 hunter3" make deploy"#, "hunter"),
            ("tool --password hunter2", "hunter2"),
            ("tool --api-key=hunter2", "hunter2"),
            ("mysql -u root -phunter2 app", "hunter2"),
            ("curl -u admin:hunter2 https://example.com", "hunter2"),
            ("curl https://user:hunter2@example.com/a", "hunter2"),
            ("curl https://example.com/a?token=hunter2", "hunter2"),
            (
                r#"curl "https://example.com/a?x=1&key=hunter2&y=2""#,
                "hunter2",
            ),
            ("curl https://example.com/a?x=1&sig=hunter2", "hunter2"),
            (
                concat!("cat ~/keys/ghp_", "abcdefghijkl/readme"),
                "abcdefghijkl",
            ),
            (
                "cat /srv/aB3xK9mQ2pL7vR4tZ8/config.json",
                "aB3xK9mQ2pL7vR4tZ8",
            ),
            (
                "curl https://example.com/hook/wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
                "K7MDENG",
            ),
            ("echo c2VjcmV0LXZhbHVlLWhlcmUtMTIzNDU2Nzg5MA==", "c2VjcmV0"),
            (
                "claude --resume 550e8400-e29b-41d4-a716-446655440000",
                "550e8400",
            ),
            (
                "curl https://example.com/hook/12345678-1234-4123-8123-123456789012",
                "123456789012",
            ),
            ("echo abcdefab-cdef-abcd-abcd-abcdefabcdef", "abcdefabcdef"),
            ("echo ABCDEFAB-CDEF-ABCD-ABCD-ABCDEFABCDEF", "ABCDEFABCDEF"),
            (
                "echo id_12345678_1234_4123_8123_123456789012",
                "123456789012",
            ),
            (
                concat!("echo ghp_", "12345678-1234-4123-8123-123456789012"),
                "123456789012",
            ),
            (
                "echo 1234 5678 9abc 12345678-1234-4123-8123-123456789012",
                "123456789012",
            ),
            (
                concat!("echo sk-", "12345678-1234-4123-8123-123456789012-abc123"),
                "abc123",
            ),
            (
                "curl https://host/hook/12345678-1234-4123-8123-123456789012/Ab3xK9q",
                "Ab3xK9q",
            ),
            (
                r#"psql -c "CREATE USER app WITH PASSWORD 'hunter2'""#,
                "hunter2",
            ),
            (
                r#"mysql -e "CREATE USER app IDENTIFIED BY 'hunter2'""#,
                "hunter2",
            ),
            ("curl -sSu admin:hunter2 https://api.example.com", "hunter2"),
            (r#"run 'os.environ["DB_PASSWORD"]="hunter2"'"#, "hunter2"),
            (r#"run 'headers["Authorization"]="hunter2"'"#, "hunter2"),
            ("mongosh -u admin -p hunter2", "hunter2"),
            ("sqlcmd -U sa -P hunter2", "hunter2"),
            ("ldapsearch -w hunter2", "hunter2"),
            ("zip -P hunter2 a.zip b", "hunter2"),
            ("7z a -phunter2 a.7z", "hunter2"),
            ("lftp -u user,hunter2 host", "hunter2"),
            ("echo hunter2 | sudo -S make install", "hunter2"),
            ("fly secrets set DB=hunter2", "hunter2"),
            (
                "kubectl create secret generic x --from-literal=db=hunter2",
                "hunter2",
            ),
            (r#"run '["--password","hunter2"]'"#, "hunter2"),
            (
                "curl https://example.com/?next=%2Fcb%3Ftoken%3Dhunter2",
                "hunter2",
            ),
            ("echo '<password>hunter2</password>'", "hunter2"),
            (r#"MNEMONIC="hunter2 hunter3" run"#, "hunter"),
            ("CREDS=hunter2 run", "hunter2"),
            ("CLAVE=hunter2 run", "hunter2"),
            ("CONTRASEÑA=hunter2 run", "hunter2"),
            ("echo a1:b2:c3:d4:e5:f6:a7:b8:c9", "a1:b2"),
            ("echo a1 b2 c3 d4 e5 f6 a7 b8 c9", "a1 b2"),
            (
                "git show 9fceb02d0ae598e95dc970b74767f19372d61af8",
                "9fceb02d0ae598e95dc970b74767f19372d61af8",
            ),
        ] {
            let shown = bash(command);
            assert!(!shown.contains(secret), "{command} became {shown}");
            assert!(shown.ends_with('…'), "{command} became {shown}");
        }
    }

    #[test]
    fn a_command_the_card_cannot_show_faithfully_is_cut_off() {
        let slow = format!("sudo{} -S make install", " -a==b".repeat(100));
        for command in [
            "ls  -la",
            "ls\t-la",
            "ls\u{a0}-la",
            "cd a\nmake",
            // Letters that swap places on screen, or pass for Latin ones.
            "mv \u{5d0}.txt \u{5d1}.txt",
            "cat \u{645}\u{644}\u{641}.txt",
            "curl https://g\u{456}thub.com",
            "cat \u{430}pp.swift",
            "cat \u{3bf}utput.log",
            "cat \u{585}utput.log",
            "cat out\u{13a2}ut.log",
            "\u{ff52}\u{ff4d} file",
            "\u{1d42b}\u{1d426} file",
            "cat pw.txt | sudo -S make install",
            &slow,
        ] {
            let shown = bash(command);
            assert!(
                shown.starts_with(RUN_PREFIX) && shown.ends_with('…'),
                "{command} became {shown}"
            );
        }
        let long = bash(&"ls ".repeat(300));
        assert_eq!(long.chars().count(), 900);
        assert!(long.ends_with('…'));
        let oversized = "ls ".repeat(400);
        for input in [
            json!({"command": oversized}),
            json!({"cmd": oversized}),
            json!({"command": ["echo", oversized]}),
        ] {
            assert_eq!(
                describe(&json!({"tool_name": "Bash", "tool_input": input})).unwrap(),
                "Permission to run: <token> …"
            );
        }
    }

    #[test]
    fn other_tools_name_themselves_and_their_file() {
        let shown = |tool: &str, input: Value| {
            describe(&json!({ "tool_name": tool, "tool_input": input })).unwrap()
        };
        assert_eq!(
            shown(
                "mcp__box__exec",
                json!({ "command": "rm", "args": ["-rf"] })
            ),
            "Permission to use mcp__box__exec"
        );
        assert_eq!(
            shown("mcp__prod__shell", json!({ "command": "ls" })),
            "Permission to use mcp__prod__shell"
        );
        assert_eq!(
            shown("Bash", json!({ "command": "rm", "args": ["-rf"] })),
            "Permission to run: rm …"
        );
        assert_eq!(
            shown(
                "Bash",
                json!({ "command": "make", "description": "Build", "timeout": 1000, "run_in_background": true })
            ),
            "Permission to run: make"
        );
        assert_eq!(
            shown(
                "shell",
                json!({ "command": ["git", "commit", "-m", "a b"] })
            ),
            "Permission to run: git commit -m 'a b'"
        );
        assert_eq!(
            shown("shell", json!({ "command": ["echo", "it's"] })),
            "Permission to run: echo it's …"
        );
        assert_eq!(
            shown("Edit", json!({ "file_path": r"C:\repo\Sources\App.cs" })),
            "Permission to use Edit on App.cs"
        );
        let keyed = shown(
            "Edit",
            json!({ "file_path": concat!("/tmp/ghp_", "abcdefghijkl") }),
        );
        assert_eq!(keyed, "Permission to use Edit on <token>");
        assert_eq!(
            shown("WebFetch", json!({ "url": "https://example.com" })),
            "Permission to use WebFetch"
        );
        assert_eq!(describe(&json!({ "tool_input": {} })), None);
    }
}
