// Sources/MomusCapture/SubprocessRunner.swift
import Darwin
import Foundation

struct SubprocessResult: Sendable {
    let exitCode: Int32
    let stdout: Data
    let stderr: Data
    let timedOut: Bool
}

enum SubprocessRunner {
    /// Runs an executable with concurrent stdout/stderr draining and a hard timeout
    /// so large payloads (>64 KB pipe buffer) never deadlock and stalled child processes never hang the worker.
    static func run(
        executablePath: String,
        arguments: [String],
        timeout: TimeInterval = 5.0
    ) -> SubprocessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            let errData = Data("Failed to launch \(executablePath): \(error)".utf8)
            return SubprocessResult(exitCode: -1, stdout: Data(), stderr: errData, timedOut: false)
        }

        let outBox = LockedDataBox()
        let errBox = LockedDataBox()
        let ioGroup = DispatchGroup()

        let outHandle = stdoutPipe.fileHandleForReading
        let errHandle = stderrPipe.fileHandleForReading

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = drain(fileDescriptor: outHandle.fileDescriptor)
            outBox.set(data)
            ioGroup.leave()
        }

        ioGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = drain(fileDescriptor: errHandle.fileDescriptor)
            errBox.set(data)
            ioGroup.leave()
        }

        let exitedSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitedSemaphore.signal()
        }

        var timedOut = false
        let waitResult = exitedSemaphore.wait(timeout: .now() + max(0.1, timeout))
        if waitResult == .timedOut {
            timedOut = true
            let pid = process.processIdentifier
            if pid > 0 {
                kill(pid, SIGTERM)
            }
            if exitedSemaphore.wait(timeout: .now() + 0.35) == .timedOut {
                if pid > 0 {
                    kill(pid, SIGKILL)
                }
                _ = exitedSemaphore.wait(timeout: .now() + 0.25)
            }
        }

        // Wait briefly for pipe drains to finish after child exit.
        _ = ioGroup.wait(timeout: .now() + 0.5)
        try? outHandle.close()
        try? errHandle.close()

        let status = timedOut ? -1 : process.terminationStatus
        return SubprocessResult(
            exitCode: status,
            stdout: outBox.get(),
            stderr: errBox.get(),
            timedOut: timedOut
        )
    }

    private static func drain(fileDescriptor fd: Int32) -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                result.append(contentsOf: buffer[0..<n])
            } else if n == 0 {
                break
            } else {
                if errno == EINTR { continue }
                break
            }
        }
        return result
    }
}

private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ newData: Data) {
        lock.lock()
        data = newData
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

// MARK: - CoreSimulator / simctl Client

struct BootedSimulator: Sendable, Equatable {
    let udid: String
    let name: String
    let runtimeIdentifier: String
    let runtimeDisplayName: String
    let state: String
}

enum SimctlClient {
    private static let directSimctlPath = "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/Resources/bin/simctl"
    private static let xcrunPath = "/usr/bin/xcrun"

    private static func resolveInvocation(_ simctlArgs: [String]) -> (executable: String, arguments: [String]) {
        // Prefer CoreSimulator's direct simctl binary when present: Xcode's `/usr/bin/simctl`
        // wrapper script can stall trying to run `xcodebuild -runFirstLaunch` after Xcode updates.
        if FileManager.default.isExecutableFile(atPath: directSimctlPath) {
            return (directSimctlPath, simctlArgs)
        }
        return (xcrunPath, ["simctl"] + simctlArgs)
    }

    static func listBootedDevices(timeout: TimeInterval = 4.0) -> [BootedSimulator] {
        let cmd = resolveInvocation(["list", "devices", "booted", "-j"])
        let result = SubprocessRunner.run(
            executablePath: cmd.executable,
            arguments: cmd.arguments,
            timeout: timeout
        )
        if result.timedOut {
            CaptureLog.warn("simctl list devices booted timed out after \(timeout)s")
            return []
        }
        guard result.exitCode == 0, !result.stdout.isEmpty else {
            let errText = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !errText.isEmpty {
                CaptureLog.warn("simctl list failed (rc=\(result.exitCode)): \(errText)")
            }
            return []
        }
        return parseSimctlDevicesJSON(result.stdout)
    }

    static func parseSimctlDevicesJSON(_ data: Data) -> [BootedSimulator] {
        struct RawResponse: Decodable {
            struct RawDevice: Decodable {
                let udid: String
                let name: String
                let state: String?
                let isAvailable: Bool?
            }
            let devices: [String: [RawDevice]]
        }

        guard let decoded = try? JSONDecoder().decode(RawResponse.self, from: data) else {
            return []
        }

        var booted: [BootedSimulator] = []
        for (runtimeId, devices) in decoded.devices {
            let runtimeDisplay = formatRuntime(runtimeId)
            for device in devices {
                if device.isAvailable == false { continue }
                let state = device.state ?? "Booted"
                if state.caseInsensitiveCompare("Booted") == .orderedSame {
                    booted.append(BootedSimulator(
                        udid: device.udid,
                        name: device.name,
                        runtimeIdentifier: runtimeId,
                        runtimeDisplayName: runtimeDisplay,
                        state: state
                    ))
                }
            }
        }
        return booted.sorted {
            if $0.name != $1.name { return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            return $0.udid < $1.udid
        }
    }

    static func formatRuntime(_ runtimeId: String) -> String {
        // "com.apple.CoreSimulator.SimRuntime.iOS-26-5" -> "iOS 26.5"
        let prefix = "com.apple.CoreSimulator.SimRuntime."
        let stripped = runtimeId.hasPrefix(prefix) ? String(runtimeId.dropFirst(prefix.count)) : runtimeId
        let parts = stripped.split(separator: "-")
        guard let platform = parts.first else { return stripped }
        if parts.count >= 2 {
            let version = parts.dropFirst().joined(separator: ".")
            return "\(platform) \(version)"
        }
        return String(platform)
    }

    static func captureScreenshot(udid: String, type: String, timeout: TimeInterval = 6.0) -> Data? {
        let cmd = resolveInvocation(["io", udid, "screenshot", "--type=\(type)", "-"])
        let result = SubprocessRunner.run(
            executablePath: cmd.executable,
            arguments: cmd.arguments,
            timeout: timeout
        )
        guard !result.timedOut, result.exitCode == 0, !result.stdout.isEmpty else {
            if result.timedOut {
                CaptureLog.warn("simctl io \(udid) screenshot timed out")
            } else {
                let err = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if !err.isEmpty {
                    CaptureLog.warn("simctl io \(udid) screenshot failed: \(err)")
                }
            }
            return nil
        }
        return result.stdout
    }

    @discardableResult
    static func setAppearance(udid: String, appearance: String, timeout: TimeInterval = 5.0) -> Bool {
        let cmd = resolveInvocation(["ui", udid, "appearance", appearance])
        let result = SubprocessRunner.run(
            executablePath: cmd.executable,
            arguments: cmd.arguments,
            timeout: timeout
        )
        return !result.timedOut && result.exitCode == 0
    }

    @discardableResult
    static func openURL(udid: String, url: String, timeout: TimeInterval = 5.0) -> Bool {
        let cmd = resolveInvocation(["openurl", udid, url])
        let result = SubprocessRunner.run(
            executablePath: cmd.executable,
            arguments: cmd.arguments,
            timeout: timeout
        )
        return !result.timedOut && result.exitCode == 0
    }
}
