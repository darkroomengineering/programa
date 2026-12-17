# Programa Mac App Store SSH transport

This package supplies the transport for the opt-in remote terminal. Its only network operation is a client connection to the host and port the user enters. It verifies the server's exact OpenSSH `SHA256:` host-key fingerprint before attempting the selected authentication method. Enter the fingerprint from a trusted source, such as the server administrator. Password sign-in and single-key OpenSSH Ed25519 authentication are available. The key picker reads a user-selected unencrypted OpenSSH private key. Programa Remote reports encrypted keys as unsupported. It keeps credentials in memory for the connection attempt and stores no key file or bookmark. There is no credential store, shell subprocess, tunnel, SSH agent, or listener.

`RemoteSSHSession.connect` returns after the server accepts the PTY and shell requests. Consume `output` in order through one reader. Keep the session alive until disconnect, serialize input writes, and forward grid changes through `resize`. Use Ghostty's manual I/O backend to send terminal input over the SSH session and deliver the returned bytes to `ghostty_surface_process_output`. A bounded output queue closes the connection on overflow to avoid silently dropping terminal bytes.

The package fixture runs the client and an in-process NIOSSH server over connected local socket descriptors. It verifies host identity, password and public-key authentication, raw terminal byte round trips, and PTY resize. The signed Store app still needs a repeat against a real SSH server with App Sandbox and outgoing network connections enabled.

```sh
swift test --package-path MacStore/RemoteTerminalSSH
```
