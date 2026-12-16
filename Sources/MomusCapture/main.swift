// Sources/MomusCapture/main.swift
import Darwin
import Foundation
import MomusShared

@main
struct MomusCaptureMain {
    static func main() async {
        // Never crash on broken stdout pipe; PacketWriter handles EPIPE cleanly.
        signal(SIGPIPE, SIG_IGN)

        let mode: CaptureCLIMode
        do {
            mode = try CaptureCLIParser.parse(CommandLine.arguments)
        } catch {
            CaptureLog.error("\(error)")
            writeStderr("\(CaptureCLIParser.usageText)\n")
            Foundation.exit(2)
        }

        switch mode {
        case .help:
            writeStdout(Data("\(CaptureCLIParser.usageText)\n".utf8))
            Foundation.exit(0)

        case .version:
            writeStdout(Data("MomusCapture \(MomusConstants.version)\n".utf8))
            Foundation.exit(0)

        case .listTargets:
            let targets = TargetDiscovery.listTargets()
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(targets)
                writeStdout(data)
                writeStdout(Data("\n".utf8))
                Foundation.exit(0)
            } catch {
                CaptureLog.error("Failed to encode targets JSON: \(error)")
                Foundation.exit(1)
            }

        case .snapshot(let selector, let outPath):
            do {
                let pngData = try await CaptureSnapshotter.capturePNG(selector: selector)
                if let outPath {
                    let outURL = URL(fileURLWithPath: (outPath as NSString).expandingTildeInPath)
                    try FileManager.default.createDirectory(
                        at: outURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try pngData.write(to: outURL, options: .atomic)
                } else {
                    writeStdout(pngData)
                }
                Foundation.exit(0)
            } catch {
                CaptureLog.error("\(error)")
                Foundation.exit(1)
            }

        case .stream(let selector, let settings):
            runStreamMode(selector: selector, settings: settings)
            Foundation.exit(0)
        }
    }

    private static func runStreamMode(selector: CaptureTargetSelector, settings: StreamSettings) {
        let packetWriter = PacketWriter(fileDescriptor: STDOUT_FILENO)
        let session = LiveStreamSession(
            selector: selector,
            settings: settings,
            packetWriter: packetWriter
        )

        // Clean exit on SIGINT / SIGTERM via DispatchSource
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let signalQueue = DispatchQueue(label: "net.lesir.momus.capture.signals")
        let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
        let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)

        sigintSource.setEventHandler {
            CaptureLog.info("Received SIGINT; shutting down cleanly.")
            session.stop()
        }
        sigtermSource.setEventHandler {
            CaptureLog.info("Received SIGTERM; shutting down cleanly.")
            session.stop()
        }
        sigintSource.resume()
        sigtermSource.resume()

        let stdinReader = StdinCommandReader(
            fileDescriptor: STDIN_FILENO,
            onCommand: { command in
                session.handleInputCommand(command)
            },
            onEOF: {
                CaptureLog.info("stdin reached EOF; shutting down cleanly.")
                session.stop()
            }
        )

        session.start()
        stdinReader.start()
        session.waitUntilStopped()

        sigintSource.cancel()
        sigtermSource.cancel()
    }

    private static func writeStdout(_ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            var offset = 0
            var remaining = raw.count
            while remaining > 0 {
                let n = Darwin.write(STDOUT_FILENO, base.advanced(by: offset), remaining)
                if n > 0 {
                    offset += n
                    remaining -= n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    private static func writeStderr(_ text: String) {
        let data = Data(text.utf8)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            var offset = 0
            var remaining = raw.count
            while remaining > 0 {
                let n = Darwin.write(STDERR_FILENO, base.advanced(by: offset), remaining)
                if n > 0 {
                    offset += n
                    remaining -= n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }
}
