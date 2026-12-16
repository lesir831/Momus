// Sources/MomusCLI/main.swift
import Darwin
import Foundation
import MomusManagement
import MomusShared

@main
struct MomusCLIMain {
    static func main() async {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
        let args = ProcessInfo.processInfo.arguments
        let fallbackFormat = CLIArgumentParser.extractFormat(arguments: args)

        let exitCode: CLIExitCode
        do {
            let invocation = try CLIArgumentParser.parse(arguments: args)
            let runner = CLIRunner(invocation: invocation)
            exitCode = try await runner.execute()
        } catch let error as CLIError {
            CLIRenderer.printError(error, format: fallbackFormat)
            exitCode = error.exitCode
        } catch let error as ManagementError {
            CLIRenderer.printError(
                CLIError(code: "ERR_MANAGEMENT", message: error.localizedDescription, exitCode: .runtimeError),
                format: fallbackFormat
            )
            exitCode = .runtimeError
        } catch {
            CLIRenderer.printError(
                CLIError(code: "ERR_INTERNAL", message: error.localizedDescription, exitCode: .runtimeError),
                format: fallbackFormat
            )
            exitCode = .runtimeError
        }

        Darwin.fflush(Darwin.stdout)
        Darwin.fflush(Darwin.stderr)
        Darwin.exit(exitCode.rawValue)
    }
}
