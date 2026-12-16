// Tests/MomusTests/CaptureProtocolTests.swift
import CoreGraphics
import Darwin
import Foundation
import XCTest
@testable import MomusShared

final class CaptureProtocolTests: XCTestCase {

    // MARK: - Test Helpers (MMF1 Reference Codec)

    private struct DecodedMMF1Packet {
        let type: CapturePacketType
        let metaData: Data
        let payloadData: Data
    }

    private func encodeMMF1(type: CapturePacketType, metaData: Data, payloadData: Data = Data()) -> Data {
        var packet = Data(capacity: 13 + metaData.count + payloadData.count)
        packet.append(contentsOf: [0x4D, 0x4D, 0x46, 0x31]) // "MMF1"
        packet.append(type.rawValue)
        var metaLenBE = UInt32(metaData.count).bigEndian
        var payloadLenBE = UInt32(payloadData.count).bigEndian
        withUnsafeBytes(of: &metaLenBE) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &payloadLenBE) { packet.append(contentsOf: $0) }
        packet.append(metaData)
        packet.append(payloadData)
        return packet
    }

    private func decodeAllMMF1(_ data: Data) throws -> [DecodedMMF1Packet] {
        var packets: [DecodedMMF1Packet] = []
        var offset = 0
        let bytes = [UInt8](data)

        while offset < bytes.count {
            guard offset + 13 <= bytes.count else {
                throw NSError(domain: "MMF1Test", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Truncated MMF1 header at offset \(offset)/\(bytes.count)"
                ])
            }
            guard bytes[offset] == 0x4D,
                  bytes[offset + 1] == 0x4D,
                  bytes[offset + 2] == 0x46,
                  bytes[offset + 3] == 0x31 else {
                throw NSError(domain: "MMF1Test", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Invalid MMF1 magic at offset \(offset)"
                ])
            }
            guard let packetType = CapturePacketType(rawValue: bytes[offset + 4]) else {
                throw NSError(domain: "MMF1Test", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "Unknown MMF1 packet type \(bytes[offset + 4])"
                ])
            }

            let metaLen = Int(
                (UInt32(bytes[offset + 5]) << 24)
                    | (UInt32(bytes[offset + 6]) << 16)
                    | (UInt32(bytes[offset + 7]) << 8)
                    | UInt32(bytes[offset + 8])
            )
            let payloadLen = Int(
                (UInt32(bytes[offset + 9]) << 24)
                    | (UInt32(bytes[offset + 10]) << 16)
                    | (UInt32(bytes[offset + 11]) << 8)
                    | UInt32(bytes[offset + 12])
            )
            offset += 13

            guard offset + metaLen + payloadLen <= bytes.count else {
                throw NSError(domain: "MMF1Test", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "Truncated MMF1 body at offset \(offset)"
                ])
            }

            let metaData = Data(bytes[offset..<(offset + metaLen)])
            offset += metaLen
            let payloadData = Data(bytes[offset..<(offset + payloadLen)])
            offset += payloadLen

            packets.append(DecodedMMF1Packet(type: packetType, metaData: metaData, payloadData: payloadData))
        }
        return packets
    }

    private func locateMomusCaptureBinary() -> URL? {
        let fm = FileManager.default
        let bundleDir = Bundle(for: type(of: self)).bundleURL.deletingLastPathComponent()
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MomusTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root

        let candidates = [
            bundleDir.appendingPathComponent("MomusCapture"),
            bundleDir.deletingLastPathComponent().appendingPathComponent("MomusCapture"),
            repoRoot.appendingPathComponent(".build/out/Products/Debug/MomusCapture"),
            repoRoot.appendingPathComponent(".build/debug/MomusCapture"),
            repoRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/MomusCapture"),
            repoRoot.appendingPathComponent(".build/x86_64-apple-macosx/debug/MomusCapture"),
        ]
        return candidates.first(where: { fm.isExecutableFile(atPath: $0.path) })
    }

    private func runProcess(
        executable: URL,
        arguments: [String],
        stdinData: Data? = nil,
        timeout: TimeInterval = 6.0
    ) throws -> (exitCode: Int32, stdout: Data, stderr: Data) {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let stdinPipe = Pipe()
        if stdinData != nil {
            proc.standardInput = stdinPipe
        } else {
            proc.standardInput = FileHandle.nullDevice
        }

        try proc.run()

        if let stdinData {
            stdinPipe.fileHandleForWriting.write(stdinData)
            try? stdinPipe.fileHandleForWriting.close()
        }

        let outBox = LockedData()
        let errBox = LockedData()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global().async {
            outBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            errBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        let done = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in done.signal() }

        if done.wait(timeout: .now() + timeout) == .timedOut {
            proc.terminate()
            _ = done.wait(timeout: .now() + 1.0)
            XCTFail("Process \(executable.lastPathComponent) timed out after \(timeout)s")
        }
        _ = group.wait(timeout: .now() + 2.0)

        return (proc.terminationStatus, outBox.data, errBox.data)
    }

    // MARK: - Protocol & Model Unit Tests

    func testCapturePacketTypeRawValuesMatchContract() {
        XCTAssertEqual(CapturePacketType.jpegFrame.rawValue, 1)
        XCTAssertEqual(CapturePacketType.pngSnapshot.rawValue, 2)
        XCTAssertEqual(CapturePacketType.statusJson.rawValue, 3)
        XCTAssertEqual(CapturePacketType.errorJson.rawValue, 4)
    }

    func testCaptureFrameMetaRoundTrip() throws {
        let original = CaptureFrameMeta(
            width: 1170,
            height: 2532,
            seq: 42,
            timestampMs: 1_735_000_123_456,
            windowId: 8812,
            windowTitle: "iPhone 17 Pro – iOS 26.5",
            appName: "Simulator",
            simulatorUdid: "89837DD0-6447-464B-B6AD-05DF173B1780",
            captureMode: "sck",
            requestId: "snap-001"
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(CaptureFrameMeta.self, from: data)

        XCTAssertEqual(decoded.width, 1170)
        XCTAssertEqual(decoded.height, 2532)
        XCTAssertEqual(decoded.seq, 42)
        XCTAssertEqual(decoded.timestampMs, 1_735_000_123_456)
        XCTAssertEqual(decoded.windowId, 8812)
        XCTAssertEqual(decoded.windowTitle, "iPhone 17 Pro – iOS 26.5")
        XCTAssertEqual(decoded.appName, "Simulator")
        XCTAssertEqual(decoded.simulatorUdid, "89837DD0-6447-464B-B6AD-05DF173B1780")
        XCTAssertEqual(decoded.captureMode, "sck")
        XCTAssertEqual(decoded.requestId, "snap-001")
    }

    func testCaptureInputCommandsRoundTripAllTypes() throws {
        let commands: [CaptureInputCommand] = [
            CaptureInputCommand(type: "mousemove", x: 0.25, y: 0.75),
            CaptureInputCommand(type: "mousedown", x: 0.5, y: 0.5, button: "left"),
            CaptureInputCommand(type: "mouseup", x: 0.5, y: 0.2, button: "left"),
            CaptureInputCommand(type: "click", x: 0.1, y: 0.9),
            CaptureInputCommand(type: "dblclick", x: 0.4, y: 0.4),
            CaptureInputCommand(type: "rightclick", x: 0.8, y: 0.3, button: "right"),
            CaptureInputCommand(type: "wheel", x: 0.5, y: 0.5, deltaX: -12.5, deltaY: 120.0),
            CaptureInputCommand(type: "keydown", key: "a", code: "KeyA", modifiers: ["meta", "shift"]),
            CaptureInputCommand(type: "keyup", key: "a", code: "KeyA", modifiers: ["meta"]),
            CaptureInputCommand(type: "text", text: "你好 Momus 🚀\n第二行"),
            CaptureInputCommand(type: "shortcut", key: "z", code: "KeyZ", modifiers: ["ctrl", "meta"]),
            CaptureInputCommand(type: "sim_action", action: "open_url", url: "https://example.com/demo", simulatorUdid: "UUID-1"),
            CaptureInputCommand(type: "snapshot", requestId: "req-99"),
            CaptureInputCommand(type: "quality", maxWidth: 1280, fps: 15, jpegQuality: 0.78),
            CaptureInputCommand(type: "retarget", windowId: 1234, appName: "Finder", bundleId: "com.apple.finder"),
        ]

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for cmd in commands {
            let line = try encoder.encode(cmd)
            XCTAssertFalse(line.contains(0x0A), "NDJSON command must not contain raw newlines")
            let decoded = try decoder.decode(CaptureInputCommand.self, from: line)
            XCTAssertEqual(decoded.type, cmd.type)
            XCTAssertEqual(decoded.x, cmd.x)
            XCTAssertEqual(decoded.y, cmd.y)
            XCTAssertEqual(decoded.text, cmd.text)
            XCTAssertEqual(decoded.action, cmd.action)
            XCTAssertEqual(decoded.url, cmd.url)
            XCTAssertEqual(decoded.requestId, cmd.requestId)
            XCTAssertEqual(decoded.modifiers, cmd.modifiers)
            XCTAssertEqual(decoded.windowId, cmd.windowId)
        }
    }

    func testLiveTargetInfoRoundTripMacOSAndHeadlessSimulator() throws {
        let targets: [LiveTargetInfo] = [
            LiveTargetInfo(
                kind: .iosSimulator,
                title: "iPhone 17 Pro (iOS 26.5)",
                appName: "Simulator",
                bundleId: "com.apple.iphonesimulator",
                pid: nil,
                windowId: nil,
                width: nil,
                height: nil,
                simulatorUdid: "89837DD0-6447-464B-B6AD-05DF173B1780",
                simulatorName: "iPhone 17 Pro",
                simulatorRuntime: "iOS 26.5",
                state: "Booted"
            ),
            LiveTargetInfo(
                kind: .macosApp,
                title: "Safari — Momus",
                appName: "Safari",
                bundleId: "com.apple.Safari",
                pid: 4321,
                windowId: 9001,
                width: 1440,
                height: 900,
                state: "Visible"
            ),
        ]

        let data = try JSONEncoder().encode(targets)
        let decoded = try JSONDecoder().decode([LiveTargetInfo].self, from: data)
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].kind, .iosSimulator)
        XCTAssertNil(decoded[0].windowId)
        XCTAssertEqual(decoded[0].simulatorUdid, "89837DD0-6447-464B-B6AD-05DF173B1780")
        XCTAssertEqual(decoded[1].kind, .macosApp)
        XCTAssertEqual(decoded[1].windowId, 9001)
    }

    func testMMF1FramingHeaderEndiannessAndConcatenation() throws {
        let meta1 = try JSONEncoder().encode(CaptureFrameMeta(
            width: 800,
            height: 600,
            seq: 1,
            timestampMs: 1000,
            captureMode: "sck"
        ))
        let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9])
        let pkt1 = encodeMMF1(type: .jpegFrame, metaData: meta1, payloadData: jpegBytes)

        // Verify exact header bytes
        XCTAssertEqual(String(decoding: pkt1[0..<4], as: UTF8.self), "MMF1")
        XCTAssertEqual(pkt1[4], CapturePacketType.jpegFrame.rawValue)
        let encodedMetaLen = (UInt32(pkt1[5]) << 24) | (UInt32(pkt1[6]) << 16) | (UInt32(pkt1[7]) << 8) | UInt32(pkt1[8])
        let encodedPayloadLen = (UInt32(pkt1[9]) << 24) | (UInt32(pkt1[10]) << 16) | (UInt32(pkt1[11]) << 8) | UInt32(pkt1[12])
        XCTAssertEqual(Int(encodedMetaLen), meta1.count)
        XCTAssertEqual(Int(encodedPayloadLen), jpegBytes.count)

        let statusMeta = Data(#"{"type":"status","state":"streaming","captureMode":"simctl"}"#.utf8)
        let pkt2 = encodeMMF1(type: .statusJson, metaData: statusMeta)

        var stream = Data()
        stream.append(pkt1)
        stream.append(pkt2)

        let decoded = try decodeAllMMF1(stream)
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].type, .jpegFrame)
        XCTAssertEqual(decoded[0].payloadData, jpegBytes)
        let frameMeta = try JSONDecoder().decode(CaptureFrameMeta.self, from: decoded[0].metaData)
        XCTAssertEqual(frameMeta.width, 800)
        XCTAssertEqual(frameMeta.seq, 1)
        XCTAssertEqual(decoded[1].type, .statusJson)
        XCTAssertTrue(decoded[1].payloadData.isEmpty)

        // Bad magic must fail
        var corrupted = pkt1
        corrupted[0] = 0x58
        XCTAssertThrowsError(try decodeAllMMF1(corrupted))
    }

    func testNormalizedCoordinateMappingAcrossDisplays() {
        func mapNormalized(x: Double, y: Double, in rect: CGRect) -> CGPoint {
            let cx = min(max(x.isFinite ? x : 0.0, 0.0), 1.0)
            let cy = min(max(y.isFinite ? y : 0.0, 0.0), 1.0)
            return CGPoint(
                x: rect.origin.x + cx * rect.width,
                y: rect.origin.y + cy * rect.height
            )
        }

        // Secondary display to the left of primary display (negative X origin)
        let frame = CGRect(x: -1200, y: 100, width: 400, height: 800)
        let center = mapNormalized(x: 0.5, y: 0.5, in: frame)
        XCTAssertEqual(center.x, -1000, accuracy: 0.001)
        XCTAssertEqual(center.y, 500, accuracy: 0.001)

        // Clamping out-of-range coordinates
        let clampedMin = mapNormalized(x: -0.4, y: .nan, in: frame)
        XCTAssertEqual(clampedMin.x, -1200, accuracy: 0.001)
        XCTAssertEqual(clampedMin.y, 100, accuracy: 0.001)

        let clampedMax = mapNormalized(x: 1.8, y: 2.5, in: frame)
        XCTAssertEqual(clampedMax.x, -800, accuracy: 0.001)
        XCTAssertEqual(clampedMax.y, 900, accuracy: 0.001)
    }

    // MARK: - Live Compiled `MomusCapture` Executable Integration Tests

    func testCompiledMomusCaptureVersionAndInvalidArgs() throws {
        guard let bin = locateMomusCaptureBinary() else {
            throw XCTSkip("MomusCapture binary not built yet; run `swift build --product MomusCapture` first.")
        }

        let ver = try runProcess(executable: bin, arguments: ["--version"])
        XCTAssertEqual(ver.exitCode, 0)
        let verText = String(decoding: ver.stdout, as: UTF8.self)
        XCTAssertTrue(verText.contains(MomusConstants.version), "Expected version in stdout, got: \(verText)")

        let invalid = try runProcess(executable: bin, arguments: ["--unknown-flag"])
        XCTAssertNotEqual(invalid.exitCode, 0)
        XCTAssertTrue(invalid.stdout.isEmpty, "Errors must go to stderr, never stdout")
        XCTAssertFalse(invalid.stderr.isEmpty)
    }

    func testCompiledMomusCaptureListTargetsProducesCleanJSON() throws {
        guard let bin = locateMomusCaptureBinary() else {
            throw XCTSkip("MomusCapture binary not built yet; run `swift build --product MomusCapture` first.")
        }

        let res = try runProcess(executable: bin, arguments: ["--list-targets"], timeout: 8.0)
        XCTAssertEqual(res.exitCode, 0, "stderr: \(String(decoding: res.stderr, as: UTF8.self))")

        let targets = try JSONDecoder().decode([LiveTargetInfo].self, from: res.stdout)
        let excludedNames: Set<String> = ["window server", "dock", "control center", "wallpaper", "notification center"]
        for target in targets {
            XCTAssertFalse(
                excludedNames.contains(target.appName.lowercased()),
                "System overlay window should be excluded: \(target.appName)"
            )
            if target.kind == .macosApp {
                if let w = target.width, let h = target.height {
                    XCTAssertGreaterThanOrEqual(w, 50)
                    XCTAssertGreaterThanOrEqual(h, 50)
                }
            }
        }
    }

    func testCompiledMomusCaptureStreamMMF1FramingQualitySnapshotAndEOFCleanExit() throws {
        guard let bin = locateMomusCaptureBinary() else {
            throw XCTSkip("MomusCapture binary not built yet; run `swift build --product MomusCapture` first.")
        }

        let proc = Process()
        proc.executableURL = bin
        proc.arguments = [
            "--stream",
            "--kind", "macos_app",
            "--window-id", "999999999",
            "--fps", "12",
            "--max-width", "1024",
            "--quality", "0.80",
        ]

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let outBox = LockedData()
        let errBox = LockedData()
        let ioGroup = DispatchGroup()

        try proc.run()

        ioGroup.enter()
        DispatchQueue.global().async {
            outBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            ioGroup.leave()
        }
        ioGroup.enter()
        DispatchQueue.global().async {
            errBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            ioGroup.leave()
        }

        // Wait briefly for initial connecting + TARGET_NOT_FOUND packets
        Thread.sleep(forTimeInterval: 0.25)

        // Send malformed line (must be ignored safely), quality update, and snapshot request with requestId
        let commands = """
        not valid json
        {"type":"quality","fps":8,"maxWidth":800,"jpegQuality":0.72}
        {"type":"snapshot","requestId":"req-42"}
        """ + "\n"
        stdinPipe.fileHandleForWriting.write(Data(commands.utf8))
        Thread.sleep(forTimeInterval: 0.35)

        // Close stdin -> worker must exit cleanly with status 0
        try? stdinPipe.fileHandleForWriting.close()

        let exitSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exitSem.signal() }
        let waitRes = exitSem.wait(timeout: .now() + 5.0)
        if waitRes == .timedOut {
            proc.terminate()
            XCTFail("MomusCapture --stream did not exit cleanly after stdin EOF")
            return
        }
        _ = ioGroup.wait(timeout: .now() + 2.0)

        XCTAssertEqual(proc.terminationStatus, 0, "stderr: \(String(decoding: errBox.data, as: UTF8.self))")

        // Every single byte on stdout MUST be valid MMF1 packets
        let packets = try decodeAllMMF1(outBox.data)
        XCTAssertGreaterThanOrEqual(packets.count, 3, "Expected connecting status, error, quality status, and snapshot error packets")

        var sawConnecting = false
        var sawTargetNotFound = false
        var sawQualityUpdate = false
        var sawSnapshotErrorWithRequestId = false

        for pkt in packets {
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: pkt.metaData) as? [String: Any])
            switch pkt.type {
            case .statusJson:
                XCTAssertTrue(pkt.payloadData.isEmpty)
                XCTAssertEqual(obj["type"] as? String, "status")
                if obj["state"] as? String == "connecting" {
                    sawConnecting = true
                }
                if (obj["fps"] as? Int) == 8 && (obj["maxWidth"] as? Int) == 800 {
                    sawQualityUpdate = true
                }
            case .errorJson:
                XCTAssertTrue(pkt.payloadData.isEmpty)
                XCTAssertEqual(obj["type"] as? String, "error")
                if obj["code"] as? String == "TARGET_NOT_FOUND" {
                    sawTargetNotFound = true
                }
                if obj["code"] as? String == "SNAPSHOT_FAILED" && obj["requestId"] as? String == "req-42" {
                    sawSnapshotErrorWithRequestId = true
                }
            default:
                break
            }
        }

        XCTAssertTrue(sawConnecting, "Expected initial connecting statusJson packet")
        XCTAssertTrue(sawTargetNotFound, "Expected TARGET_NOT_FOUND errorJson packet")
        XCTAssertTrue(sawQualityUpdate, "Expected quality update statusJson reflecting fps=8, maxWidth=800")
        XCTAssertTrue(sawSnapshotErrorWithRequestId, "Expected SNAPSHOT_FAILED errorJson preserving requestId=req-42")
    }

    func testCompiledMomusCaptureStreamSIGTERMShutdown() throws {
        guard let bin = locateMomusCaptureBinary() else {
            throw XCTSkip("MomusCapture binary not built yet; run `swift build --product MomusCapture` first.")
        }

        let proc = Process()
        proc.executableURL = bin
        proc.arguments = [
            "--stream",
            "--kind", "macos_app",
            "--window-id", "999999998",
        ]
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let outBox = LockedData()
        let ioGroup = DispatchGroup()

        try proc.run()
        ioGroup.enter()
        DispatchQueue.global().async {
            outBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            ioGroup.leave()
        }

        Thread.sleep(forTimeInterval: 0.25)
        kill(proc.processIdentifier, SIGTERM)

        let exitSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exitSem.signal() }
        let waitRes = exitSem.wait(timeout: .now() + 4.0)
        try? stdinPipe.fileHandleForWriting.close()
        if waitRes == .timedOut {
            proc.terminate()
            XCTFail("MomusCapture --stream did not exit cleanly on SIGTERM")
            return
        }
        _ = ioGroup.wait(timeout: .now() + 2.0)

        XCTAssertEqual(proc.terminationStatus, 0)
        let packets = try decodeAllMMF1(outBox.data)
        XCTAssertFalse(packets.isEmpty)
    }

    func testCompiledMomusCaptureSnapshotMissingTargetWritesNothingToStdout() throws {
        guard let bin = locateMomusCaptureBinary() else {
            throw XCTSkip("MomusCapture binary not built yet; run `swift build --product MomusCapture` first.")
        }

        let res = try runProcess(
            executable: bin,
            arguments: ["--snapshot", "--kind", "macos_app", "--window-id", "999999999"]
        )
        XCTAssertNotEqual(res.exitCode, 0)
        XCTAssertTrue(res.stdout.isEmpty, "Failed --snapshot must never pollute stdout with error text")
        XCTAssertFalse(res.stderr.isEmpty)
    }
}

private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    var data: Data {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}
