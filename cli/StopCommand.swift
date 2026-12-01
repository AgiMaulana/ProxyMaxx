import Foundation
import RuleKit
import SystemKit
import Darwin

/// `proxymaxx-cli stop`: ask whichever process owns the engine to shut down. Reads the pid
/// from the registry, so it signals the process this tool started rather than grabbing a
/// port, and it is idempotent — stopping when nothing runs succeeds, which is what lets
/// an agent bracket its work with an unconditional `serve … ; stop`.
enum StopCommand {
    static func run(_ arguments: Arguments) throws {
        guard let entry = ProxyRegistry.read() else {
            repairStaleSystemProxy()
            note("no proxy is running")
            StatusCommand.printCurrent()
            return
        }

        let selfPID = Int(ProcessInfo.processInfo.processIdentifier)
        if entry.pid == selfPID {
            throw CLIError("refusing to stop the process running this command")
        }

        let force = arguments.has("force")
        let signal = force ? SIGKILL : SIGTERM
        if kill(pid_t(entry.pid), signal) != 0, errno != ESRCH {
            throw CLIError("could not signal pid \(entry.pid) (errno \(errno))")
        }
        note("asked the \(entry.owner == .cli ? "ProxyMaxx CLI" : "app") (pid \(entry.pid)) to stop")

        // A clean shutdown clears the registry; a killed process leaves it, but the dead
        // pid makes ProxyRegistry.read() report nothing either way.
        let deadline = Date().addingTimeInterval(force ? 3 : 6)
        while Date() < deadline {
            if ProxyRegistry.read() == nil { break }
            Thread.sleep(forTimeInterval: 0.1)
        }

        if ProxyRegistry.read() != nil, !force {
            note("pid \(entry.pid) is still running; retry with `proxymaxx-cli stop --force`")
            exit(ExitCode.failure)
        }
        repairStaleSystemProxy()
        note("stopped")
        StatusCommand.printCurrent()
    }

    /// A run killed with SIGKILL never reaches its exit cleanup, so the macOS system proxy
    /// can stay pointed at a port nothing listens on. The dead writer leaves
    /// `proxy-registry.json` behind; when the system proxy targets that record's port the
    /// leftover is provably ours, so turn it off instead of leaving the machine offline
    /// until someone runs `proxymaxx-cli proxy off`.
    private static func repairStaleSystemProxy() {
        guard let stale = ProxyRegistry.readStale(),
              let current = (try? SystemProxy.currentWebProxy()) ?? nil,
              current.host == "127.0.0.1",
              current.port == stale.httpPort
        else { return }
        _ = try? SystemProxy.disable()
        // Only drop the record while it is still stale: a new engine that started in the
        // meantime owns the file and must keep it.
        if ProxyRegistry.readStale() != nil { ProxyRegistry.clear() }
        note("repaired a system proxy left at 127.0.0.1:\(stale.httpPort) by an unclean exit")
    }
}
