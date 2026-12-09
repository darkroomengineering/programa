//! `ask` and `close-ask`, as on macOS (CLI/Commands/AskCommands.swift): an agent asks its owner to
//! decide through a card in Ultra, and the chosen option is typed into its terminal. Both belong to
//! the terminal the CLI runs in, so they take its ids from the environment and have no flag to name
//! another; Programa also checks that the caller runs inside that terminal.

use serde_json::{Map, Value};

use super::{parse_opts, put, str_or_empty, Command, Env, UsageError, SURFACE_ENV, WORKSPACE_ENV};

pub(crate) fn params(
    command: Command,
    args: &[String],
    env: Env,
) -> Result<Map<String, Value>, UsageError> {
    let opts = parse_opts(command, args, &[], &[])?;
    let terminal = |key: &str| env(key).filter(|id| !id.is_empty());
    let (Some(workspace), Some(surface)) = (terminal(WORKSPACE_ENV), terminal(SURFACE_ENV)) else {
        return Err(UsageError(format!(
            "programa {} runs only inside a Programa terminal",
            command.name()
        )));
    };
    let mut params = Map::new();
    put(&mut params, "workspace_id", Some(workspace));
    put(&mut params, "surface_id", Some(surface));
    match (command, opts.positionals.as_slice()) {
        (Command::Ask, [question, options @ ..]) if (2..=5).contains(&options.len()) => {
            put(&mut params, "question", Some(question.clone()));
            params.insert(
                "options".to_owned(),
                Value::Array(options.iter().cloned().map(Value::String).collect()),
            );
        }
        (Command::Ask, _) => {
            return Err(UsageError(
                "ask takes a question and 2 to 5 options: programa ask <question> <option> <option> [<option>...]".into(),
            ))
        }
        (_, [id]) => put(&mut params, "ask_id", Some(id.clone())),
        _ => return Err(UsageError("close-ask takes one argument: <ask-id>".into())),
    }
    Ok(params)
}

pub(crate) fn render(command: Command, result: &Value) -> String {
    match command {
        Command::Ask => format!("{}\n", str_or_empty(result, "ask_id")),
        _ => "OK\n".to_owned(),
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::{parse_invocation, Invocation};

    fn call(list: &[&str], inside: bool) -> Result<(String, Value), String> {
        let args: Vec<String> = list.iter().map(|s| (*s).to_owned()).collect();
        let env = move |key: &str| match key {
            "PROGRAMA_WORKSPACE_ID" if inside => Some("workspace-1".to_owned()),
            "PROGRAMA_SURFACE_ID" if inside => Some("surface-1".to_owned()),
            _ => None,
        };
        match parse_invocation(&args, &env) {
            Ok(Invocation::Call { request, .. }) => Ok((
                request.command.method().to_owned(),
                Value::Object(request.params),
            )),
            Ok(other) => Err(format!("{other:?}")),
            Err(UsageError(message)) => Err(message),
        }
    }

    #[test]
    fn asks_from_its_own_terminal() {
        assert_eq!(
            call(
                &[
                    "ask",
                    "Merge the migration now?",
                    "Merge it",
                    "Wait for review"
                ],
                true
            )
            .unwrap(),
            (
                "agent.ask".into(),
                json!({
                    "workspace_id": "workspace-1",
                    "surface_id": "surface-1",
                    "question": "Merge the migration now?",
                    "options": ["Merge it", "Wait for review"],
                })
            )
        );
        assert_eq!(
            call(&["close-ask", "3F2504E0-4F89-11D3-9A0C-0305E82C3301"], true).unwrap(),
            (
                "agent.ask.close".into(),
                json!({
                    "workspace_id": "workspace-1",
                    "surface_id": "surface-1",
                    "ask_id": "3F2504E0-4F89-11D3-9A0C-0305E82C3301",
                })
            )
        );
        assert_eq!(
            call(&["ask", "Merge?", "Yes", "No"], false).unwrap_err(),
            "programa ask runs only inside a Programa terminal"
        );
        assert!(call(&["ask", "Merge?", "Yes"], true)
            .unwrap_err()
            .starts_with("ask takes a question and 2 to 5 options"));
        assert!(call(&["ask", "Q", "a", "b", "c", "d", "e", "f"], true).is_err());
        assert_eq!(
            call(&["close-ask"], true).unwrap_err(),
            "close-ask takes one argument: <ask-id>"
        );
        assert_eq!(render(Command::Ask, &json!({"ask_id": "ID"})), "ID\n");
        assert_eq!(render(Command::CloseAsk, &json!({"closed": true})), "OK\n");
    }
}
