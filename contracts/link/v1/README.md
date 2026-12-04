# Darkroom app discovery v1

Resolve the exact production bundle identifier in [the app table](apps.json) with Launch Services. Verify the bundle and each invoked executable before use. The executable must resolve within the verified bundle. The Developer ID team is ZNHHMX2RP6. Tagged development bundle identifiers are distinct from these production identifiers.

An app implementing this probe declares integer `DarkroomAppLinkVersion` equal to 1 in its Info.plist. Check this marker before invoking the status entry point. An older entry point may treat an unknown argument as a regular app launch.

Invoke the status entry point with `--app-link-status`, closed stdin and a bounded deadline. It emits a [single JSON object](status.example.json) on stdout and exits zero. The probe may read local policy and query a local readiness endpoint. It does not start the app, change policy, enumerate content, authenticate as the agent or persist a result. Clients match the response's contract and identity to the verified bundle, and ignore additional fields. Version is the app's release version. Capability strings describe the supported entry points. `mcp.stdio` marks a stdio MCP server.

| State | Meaning |
| --- | --- |
| `available` | NoteTaker confirms its build identity and contract version. Clients use the operating system for process state and leave access unknown. Capabilities are empty. |
| `ready` | The app's existing access policy allows this integration and the advertised capability is available. |
| `not_running` | A necessary local process or endpoint is unavailable. |
| `denied` | A policy check rejected this caller. |
| `disabled` | The user has disabled the relevant application or integration setting. |
| `incompatible` | The app cannot speak this version of the contract or reports an incompatible endpoint. |

Installation, running process and access state are independent. `programa apps status --json` adds a top-level contract, an array of peer records, and flags for installation, bundle verification and an observed running production process. A missing bundle is `not_installed`. A failed probe may be `unavailable` and access remains unknown. Check again on every explicit inquiry or helper start so that restarting or moving a peer does not require updating agent configuration.

Agents keep MCP over stdio. A Programa agent adapter can supply `--session programa-<surface UUID>` as an explicit correlation value each time it starts the peer helper, including after an agent reconnect or resume. The value identifies a pane for routing and does not grant access. The owning app applies its existing access and content approval rules.

A user can open a copied Mesinyer conversation in Programa's File menu. The reference syntax is `mesinyer://conversation/<workspace>/<channel>` with two case-sensitive ASCII uppercase alphanumeric IDs, each 1–64 bytes. The action addresses the verified Mesinyer bundle explicitly. Mesinyer checks local workspace membership and its own access setting before navigating.
