import Darwin
import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// Which process an answer typed for an agent reaches. A pane's own process is a launchd job without a terminal,
/// or root's `login`; the agent runs below it, on the pane's terminal.
final class TerminalForegroundProcessTests: XCTestCase {
    /// A shell in its own session on a new terminal, which it holds, with one job in the background.
    private struct Session {
        let ptyPath: String
        let shell: pid_t
        let job: pid_t
    }

    private func withSession(_ body: (Session) throws -> Void) throws {
        var master: Int32 = -1
        var slave: Int32 = -1
        var name = [CChar](repeating: 0, count: 128)
        try XCTSkipIf(openpty(&master, &slave, &name, nil, nil) != 0, "no pty available")
        defer {
            Darwin.close(master)
            Darwin.close(slave)
        }
        let ptyPath = String(cString: name)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var files: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&files)
        defer { posix_spawn_file_actions_destroy(&files) }
        // The first terminal a session leader opens becomes its session's terminal.
        posix_spawn_file_actions_addopen(&files, 0, ptyPath, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&files, 0, 1)
        posix_spawn_file_actions_adddup2(&files, 0, 2)

        let command: [String] = ["bash", "-c", "set -m; sleep 60 & wait"]
        var arguments: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) } + [nil]
        defer { arguments.forEach { free($0) } }
        var shell: pid_t = 0
        XCTAssertEqual(posix_spawn(&shell, "/bin/bash", &files, &attributes, &arguments, environ), 0)
        try XCTSkipIf(shell <= 1, "no shell")
        var job: pid_t = 0
        defer {
            if job > 1 { kill(job, SIGKILL) }
            kill(shell, SIGKILL)
            var status: Int32 = 0
            waitpid(shell, &status, 0)
        }
        let deadline = Date().addingTimeInterval(10)
        while job <= 1, Date() < deadline {
            var children = [pid_t](repeating: 0, count: 8)
            let count = proc_listchildpids(shell, &children, Int32(children.count * MemoryLayout<pid_t>.size))
            // The job leaves the shell's group just after it starts.
            if count > 0, getpgid(children[0]) == children[0] { job = children[0] } else { usleep(20_000) }
        }
        XCTAssertGreaterThan(job, 1, "the shell started its job")
        try body(Session(ptyPath: ptyPath, shell: shell, job: job))
    }

    func testTheProcessThatHoldsThePanesTerminalIsFoundWhateverThePanesOwnProcessIs() throws {
        try withSession { session in
            // This app has no terminal, like a pane's launchd job. Process 1 is root's, like `login`.
            for paneProcess in [getpid(), 1] {
                let found = GlobalWorkspaceAccess.foregroundProcess(
                    pid: session.shell, terminal: (childPID: paneProcess, ptyPath: session.ptyPath)
                )
                XCTAssertEqual(found?.pid, session.shell, "pane process \(paneProcess)")
            }
        }
    }

    func testAProcessThatDoesNotHoldThePanesTerminalIsRefused() throws {
        try withSession { session in
            let pane = getpid()
            XCTAssertNil(GlobalWorkspaceAccess.foregroundProcess(
                pid: session.job, terminal: (childPID: pane, ptyPath: session.ptyPath)
            ), "a background job does not read what is typed")
            XCTAssertNil(GlobalWorkspaceAccess.foregroundProcess(
                pid: pane, terminal: (childPID: pane, ptyPath: session.ptyPath)
            ), "a process without a terminal")
            XCTAssertNil(GlobalWorkspaceAccess.foregroundProcess(
                pid: session.shell, terminal: (childPID: session.shell, ptyPath: nil)
            ), "a pane whose terminal is unknown")
            try withSession { other in
                XCTAssertNil(GlobalWorkspaceAccess.foregroundProcess(
                    pid: other.shell, terminal: (childPID: session.shell, ptyPath: session.ptyPath)
                ), "an agent in another pane")
            }
        }
    }
}
