// Sources/MomusCapture/CaptureCLI.swift
import Foundation
import MomusShared

enum CaptureCLIMode: Sendable {
    case listTargets
    case snapshot(CaptureTargetSelector, outPath: String?)
    case stream(CaptureTargetSelector, StreamSettings)
    case help
    case version
}

struct CaptureTargetSelector: Sendable, Equatable {
    var kind: ArtifactKind
    var appName: String?
    var bundleId: String?
    var windowTitle: String?
    var windowId: UInt32?
    var pid: Int32?
    var simulatorUdid: String?

    init(
        kind: ArtifactKind,
        appName: String? = nil,
        bundleId: String? = nil,
        windowTitle: String? = nil,
        windowId: UInt32? = nil,
        pid: Int32? = nil,
        simulatorUdid: String? = nil
    ) {
        self.kind = kind
        self.appName = appName
        self.bundleId = bundleId
        self.windowTitle = windowTitle
        self.windowId = windowId
        self.pid = pid
        self.simulatorUdid = simulatorUdid
    }
}

struct StreamSettings: Sendable, Equatable {
    var fps: Int
    var maxWidth: Int
    var jpegQuality: Double

    static let defaultFPS = 15
    static let defaultMaxWidth = 1280
    static let defaultQuality = 0.78

    init(
        fps: Int = defaultFPS,
        maxWidth: Int = defaultMaxWidth,
        jpegQuality: Double = defaultQuality
    ) {
        self.fps = Self.clampFPS(fps)
        self.maxWidth = Self.clampMaxWidth(maxWidth)
        self.jpegQuality = Self.clampQuality(jpegQuality)
    }

    static func clampFPS(_ value: Int) -> Int {
        min(max(value, 1), 60)
    }

    static func clampMaxWidth(_ value: Int) -> Int {
        min(max(value, 160), 4096)
    }

    static func clampQuality(_ value: Double) -> Double {
        guard value.isFinite else { return defaultQuality }
        return min(max(value, 0.1), 1.0)
    }
}

enum CaptureCLIError: Error, CustomStringConvertible {
    case missingMode
    case invalidArgument(String)
    case missingValue(String)

    var description: String {
        switch self {
        case .missingMode:
            return "Missing mode flag. Specify one of: --list-targets, --snapshot, --stream."
        case .invalidArgument(let msg):
            return msg
        case .missingValue(let flag):
            return "Missing value for option \(flag)."
        }
    }
}

enum CaptureCLIParser {
    static func parse(_ arguments: [String]) throws -> CaptureCLIMode {
        var modeName: String?
        var kindRaw: String?
        var appName: String?
        var bundleId: String?
        var windowTitle: String?
        var windowId: UInt32?
        var pid: Int32?
        var simUdid: String?
        var outPath: String?
        var fps = StreamSettings.defaultFPS
        var maxWidth = StreamSettings.defaultMaxWidth
        var quality = StreamSettings.defaultQuality

        var index = 1 // skip argv[0]
        func nextValue(for flag: String) throws -> String {
            guard index + 1 < arguments.count else {
                throw CaptureCLIError.missingValue(flag)
            }
            index += 1
            return arguments[index]
        }

        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--help", "-h":
                return .help
            case "--version", "-v":
                return .version
            case "--list-targets":
                modeName = "list-targets"
            case "--snapshot":
                modeName = "snapshot"
            case "--stream":
                modeName = "stream"
            case "--kind":
                kindRaw = try nextValue(for: arg)
            case "--app", "--app-name":
                appName = try nextValue(for: arg)
            case "--bundle-id":
                bundleId = try nextValue(for: arg)
            case "--window-title":
                windowTitle = try nextValue(for: arg)
            case "--window-id":
                let val = try nextValue(for: arg)
                guard let parsed = UInt32(val) else {
                    throw CaptureCLIError.invalidArgument("Invalid --window-id '\(val)'; expected unsigned integer.")
                }
                windowId = parsed
            case "--pid":
                let val = try nextValue(for: arg)
                guard let parsed = Int32(val), parsed > 0 else {
                    throw CaptureCLIError.invalidArgument("Invalid --pid '\(val)'; expected positive integer.")
                }
                pid = parsed
            case "--sim-udid", "--simulator-udid":
                simUdid = try nextValue(for: arg)
            case "--out", "-o":
                outPath = try nextValue(for: arg)
            case "--fps":
                let val = try nextValue(for: arg)
                guard let parsed = Int(val) else {
                    throw CaptureCLIError.invalidArgument("Invalid --fps '\(val)'; expected integer.")
                }
                fps = parsed
            case "--max-width":
                let val = try nextValue(for: arg)
                guard let parsed = Int(val) else {
                    throw CaptureCLIError.invalidArgument("Invalid --max-width '\(val)'; expected integer.")
                }
                maxWidth = parsed
            case "--quality":
                let val = try nextValue(for: arg)
                guard let parsed = Double(val) else {
                    throw CaptureCLIError.invalidArgument("Invalid --quality '\(val)'; expected float in 0.1..1.0.")
                }
                quality = parsed
            default:
                if arg.hasPrefix("--") {
                    throw CaptureCLIError.invalidArgument("Unknown option: \(arg)")
                }
            }
            index += 1
        }

        guard let modeName else {
            throw CaptureCLIError.missingMode
        }

        if modeName == "list-targets" {
            return .listTargets
        }

        let kind = try parseKind(kindRaw, hasSimUdid: simUdid != nil)
        let selector = CaptureTargetSelector(
            kind: kind,
            appName: nonEmpty(appName),
            bundleId: nonEmpty(bundleId),
            windowTitle: nonEmpty(windowTitle),
            windowId: windowId,
            pid: pid,
            simulatorUdid: nonEmpty(simUdid)
        )

        switch modeName {
        case "snapshot":
            return .snapshot(selector, outPath: nonEmpty(outPath))
        case "stream":
            let settings = StreamSettings(fps: fps, maxWidth: maxWidth, jpegQuality: quality)
            return .stream(selector, settings)
        default:
            throw CaptureCLIError.missingMode
        }
    }

    private static func parseKind(_ raw: String?, hasSimUdid: Bool) throws -> ArtifactKind {
        guard let raw = nonEmpty(raw)?.lowercased() else {
            return hasSimUdid ? .iosSimulator : .macosApp
        }
        switch raw {
        case "ios_simulator", "ios-simulator", "ios", "simulator", "sim":
            return .iosSimulator
        case "macos_app", "macos-app", "macos", "app", "window":
            return .macosApp
        default:
            throw CaptureCLIError.invalidArgument("Invalid --kind '\(raw)'; expected 'ios_simulator' or 'macos_app'.")
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    static let usageText = """
    MomusCapture \(MomusConstants.version) — Ephemeral macOS & iOS Simulator capture worker

    Usage:
      MomusCapture --list-targets
      MomusCapture --snapshot --kind <ios_simulator|macos_app> [target options] [--out <path>]
      MomusCapture --stream   --kind <ios_simulator|macos_app> [target options] [--fps 15] [--max-width 1280] [--quality 0.78]

    Target options:
      --kind <ios_simulator|macos_app>
      --app <name>
      --bundle-id <bundleId>
      --window-title <title>
      --window-id <id>
      --pid <pid>
      --sim-udid <udid|name|booted>
    """
}
