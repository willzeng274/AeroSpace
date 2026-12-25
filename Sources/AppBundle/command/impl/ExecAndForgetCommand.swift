import AppKit
import Common

/// Launching a process takes up to tens of milliseconds, too long to hold up the main actor.
/// A serial queue keeps the launch order of consecutive commands.
private let launchQueue = DispatchQueue(label: "exec-and-forget")

struct ExecAndForgetCommand: Command {
    let args: ExecAndForgetCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false

    func run(_ env: CmdEnv, _ io: CmdIo) -> BinaryExitCode {
        // todo shall exec-and-forget fork exec session?
        let process = Process()
        process.environment = config.execConfig.envVariables + env.asMap
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = ["-c", args.bashScript]
        launchQueue.async { try? process.run() }
        return .succ
    }
}
