# Programa Mac App Store SSH transport

This package supplies the transport for the opt-in remote terminal. Its only network operation is a client connection to the host and port the user enters. It verifies the server's exact OpenSSH `SHA256:` host-key fingerprint before attempting password authentication. Enter the fingerprint from a trusted source, such as the server administrator. The transport keeps the password in memory for the connection attempt. It has no password store, shell subprocess, tunnel, SSH agent, or listener.

`RemoteSSHSession.connect` returns after the server accepts the PTY and shell requests. Consume `output` in order through one reader. Keep the session alive until disconnect, serialize input writes, and forward grid changes through `resize`. Use Ghostty's manual I/O backend to send terminal input over the SSH session and deliver the returned bytes to `ghostty_surface_process_output`. A bounded output queue closes the connection on overflow to avoid silently dropping terminal bytes.

The package fixture runs the client and an in-process NIOSSH server over connected local socket descriptors. It verifies host identity, password authentication, raw terminal byte round trips and PTY resize. The signed Store app still needs a repeat against a real SSH server with App Sandbox and outgoing network connections enabled.

```sh
swift test --package-path MacStore/RemoteTerminalSSH
```
