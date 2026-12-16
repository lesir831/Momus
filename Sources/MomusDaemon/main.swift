// Sources/MomusDaemon/main.swift
import Darwin
import Foundation
import MomusServer
import MomusShared
import MomusStorage

@main
struct MomusDaemonMain {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        var hostOverride: String?
        var portOverride: UInt16?
        var dataDirURL = MomusConstants.defaultDataDirectory()
        var webDirURL: URL?
        var captureBinURL: URL?
        var authTokenOverride: String?
        var noAutoDispatch = false

        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            func requireValue(_ flag: String) -> String {
                guard idx + 1 < args.count else {
                    fputs("MomusDaemon: 缺少参数值：\(flag)\n", stderr)
                    Darwin.exit(2)
                }
                idx += 1
                return args[idx]
            }

            switch arg {
            case "--help", "-h":
                printUsage()
                Darwin.exit(0)
            case "--version", "-v":
                print("MomusDaemon \(MomusConstants.version) (\(MomusConstants.bundleIdentifier))")
                Darwin.exit(0)
            case "--host":
                hostOverride = requireValue("--host")
            case "--port":
                let raw = requireValue("--port")
                guard let parsed = UInt16(raw) else {
                    fputs("MomusDaemon: 无效端口号：\(raw)\n", stderr)
                    Darwin.exit(2)
                }
                portOverride = parsed
            case "--data-dir":
                let raw = requireValue("--data-dir")
                let expanded = (raw as NSString).expandingTildeInPath
                dataDirURL = URL(fileURLWithPath: expanded, isDirectory: true)
            case "--web-dir":
                let raw = requireValue("--web-dir")
                let expanded = (raw as NSString).expandingTildeInPath
                webDirURL = URL(fileURLWithPath: expanded, isDirectory: true)
            case "--capture-bin":
                let raw = requireValue("--capture-bin")
                let expanded = (raw as NSString).expandingTildeInPath
                captureBinURL = URL(fileURLWithPath: expanded, isDirectory: false)
            case "--auth-token":
                authTokenOverride = requireValue("--auth-token")
            case "--no-auto-dispatch":
                noAutoDispatch = true
            default:
                fputs("MomusDaemon: 未知参数：\(arg)\n", stderr)
                printUsage()
                Darwin.exit(2)
            }
            idx += 1
        }

        let store: MomusStore
        do {
            store = try MomusStore(dataDirectory: dataDirURL)
        } catch {
            fputs("MomusDaemon: 初始化存储失败：\(error.localizedDescription)\n", stderr)
            Darwin.exit(1)
        }

        let config = store.loadConfig()
        let host = hostOverride ?? config.host
        let port = portOverride ?? config.port
        let authToken = authTokenOverride ?? config.authToken
        let autoDispatch = noAutoDispatch ? false : config.autoDispatchFeedback

        let options = MomusServerOptions(
            host: host,
            port: port,
            dataDirectory: dataDirURL,
            webDirectory: webDirURL,
            captureBinaryURL: captureBinURL,
            authToken: authToken,
            autoDispatchFeedback: autoDispatch
        )

        let server = MomusHTTPServer(options: options, store: store)
        do {
            try server.start()
            let stats = MomusConstants.currentMemoryStats()
            let mb = Double(stats.physicalFootprintBytes) / (1024.0 * 1024.0)
            fputs(
                String(
                    format: "MomusDaemon %@ listening on http://%@:%u (pid=%d, footprint=%.2f MB, data=%@)\n",
                    MomusConstants.version,
                    host,
                    server.actualPort,
                    getpid(),
                    mb,
                    dataDirURL.path
                ),
                stderr
            )

            // Wait cleanly for SIGINT / SIGTERM to stop all capture workers, previews, and remove runtime.json
            let stopSem = DispatchSemaphore(value: 0)
            signal(SIGINT, SIG_IGN)
            signal(SIGTERM, SIG_IGN)
            let sigQueue = DispatchQueue(label: "net.lesir.momus.daemon.signals", qos: .utility)
            let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: sigQueue)
            let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: sigQueue)
            sigInt.setEventHandler { stopSem.signal() }
            sigTerm.setEventHandler { stopSem.signal() }
            sigInt.resume()
            sigTerm.resume()

            stopSem.wait()
            sigInt.cancel()
            sigTerm.cancel()
            server.stop()
            fputs("MomusDaemon: 已安全停止并清理 runtime.json 与子进程。\n", stderr)
        } catch {
            fputs("MomusDaemon: 启动失败：\(error.localizedDescription)\n", stderr)
            server.stop()
            Darwin.exit(1)
        }
    }

    private static func printUsage() {
        let text = """
        Usage: MomusDaemon [options]
          --host <host>          Bind address (default: 0.0.0.0)
          --port <port>          TCP port (default: 7890)
          --data-dir <path>      Data directory (default: ~/Library/Application Support/Momus)
          --web-dir <path>       Static Web UI directory (Resources/web)
          --capture-bin <path>   Path to MomusCapture binary
          --auth-token <token>   Optional bearer/query auth token
          --no-auto-dispatch     Disable automatic reverse session feedback dispatch
          --version              Show version
          --help                 Show help
        """
        print(text)
    }
}
