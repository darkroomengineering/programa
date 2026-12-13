#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
kit="$root/GhosttyKit.xcframework/macos-arm64"
work="$(mktemp -d "${TMPDIR:-/tmp}/programa-surface.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT

cat > "$work/Probe.swift" <<'SWIFT'
import AppKit

@main
@MainActor
struct Probe {
    static func main() async {
        // Bound initialization and teardown as well as the wait for the I/O thread.
        alarm(10)
        NSApplication.shared.setActivationPolicy(.prohibited)
        let terminal = RemoteTerminalSurface(frame: .zero)
        precondition(terminal.isReady, "Remote surface creation failed")

        let (input, writer) = AsyncStream<Data>.makeStream()
        terminal.onInput = { bytes in
            MainActor.preconditionIsolated()
            writer.yield(bytes)
        }
        // Ask the empty terminal for the cursor position. A reply must travel through Ghostty's write callback.
        let query = Data("\u{1b}[6n".utf8)
        let expected = Data("\u{1b}[1;1R".utf8)
        precondition(terminal.processOutput(query), "Cursor query rejected")
        var reply = Data()
        for await bytes in input {
            reply.append(bytes)
            precondition(expected.starts(with: reply), "Unexpected cursor report")
            if reply == expected { break }
        }
        precondition(reply == expected, "Missing cursor report")
        terminal.close()
        precondition(!terminal.isReady && !terminal.processOutput(query), "Closed terminal still accepts output")
        print("Remote terminal cursor report and teardown passed")
    }
}
SWIFT

env -i PATH=/usr/bin:/bin HOME="$work" TMPDIR="$work" \
    xcrun swiftc -swift-version 6 -O -parse-as-library -target arm64-apple-macosx15.0 \
    -module-cache-path "$work/modules" -I "$kit/Headers" "$kit/libghostty-internal.a" -lc++ \
    -framework Metal -framework QuartzCore -framework IOSurface -framework UniformTypeIdentifiers -framework Carbon \
    "$root/MacStore/Sources/RemoteTerminalSurface.swift" "$work/Probe.swift" -o "$work/probe"

if [[ ${1:-} != --compile-only ]]; then
    env -i PATH=/usr/bin:/bin HOME="$work" TMPDIR="$work" XDG_STATE_HOME="$work" XDG_CACHE_HOME="$work" "$work/probe"
fi
