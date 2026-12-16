// Sources/MomusCapture/CaptureEngine.swift
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import MomusShared
import ScreenCaptureKit

// MARK: - Error Helpers

enum CaptureEngineError: Error, CustomStringConvertible {
    case targetNotFound(String)
    case screenRecordingDenied(String)
    case captureFailed(String)

    var description: String {
        switch self {
        case .targetNotFound(let msg),
             .screenRecordingDenied(let msg),
             .captureFailed(let msg):
            return msg
        }
    }
}

private func isScreenRecordingPermissionError(_ error: Error) -> Bool {
    let nsError = error as NSError
    if nsError.domain == SCStreamErrorDomain {
        // -3801 = userDeclined, -3803 = missingEntitlements
        if nsError.code == SCStreamError.userDeclined.rawValue
            || nsError.code == SCStreamError.missingEntitlements.rawValue {
            return true
        }
    }
    let desc = nsError.localizedDescription.lowercased()
    return desc.contains("declined") || desc.contains("permission") || desc.contains("not authorized")
}

private let screenRecordingPermissionHint =
    "请在「系统设置 → 隐私与安全性 → 录屏与系统录音」中开启 Momus（net.lesir.momus）的权限；如果通过终端直接运行，也请为当前终端开启录屏权限，授权后重新连接即可。"

// MARK: - Dynamic Legacy CGWindowListCreateImage Fallback

private enum LegacyWindowCapture {
    private typealias CGWindowListCreateImageFn = @convention(c) (
        CGRect,
        CGWindowListOption,
        CGWindowID,
        CGWindowImageOption
    ) -> Unmanaged<CGImage>?

    static func captureWindow(windowId: UInt32) -> CGImage? {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { // RTLD_DEFAULT = -2 on Darwin
            return nil
        }
        let fn = unsafeBitCast(sym, to: CGWindowListCreateImageFn.self)
        guard let unmanaged = fn(.null, .optionIncludingWindow, windowId, [.boundsIgnoreFraming, .bestResolution]) else {
            return nil
        }
        return unmanaged.takeRetainedValue()
    }
}

// MARK: - One-Shot PNG Snapshotter (`--snapshot`)

enum CaptureSnapshotter {
    static func capturePNG(selector: CaptureTargetSelector) async throws -> Data {
        guard let target = TargetDiscovery.resolveTarget(selector: selector) else {
            throw CaptureEngineError.targetNotFound(
                "未找到目标窗口或模拟器（kind=\(selector.kind.rawValue), app=\(selector.appName ?? "-"), windowId=\(selector.windowId.map(String.init) ?? "-"), simUdid=\(selector.simulatorUdid ?? "-")）。"
            )
        }

        // 1. Primary path: ScreenCaptureKit (when target has a live windowId and Screen Recording is available)
        if let windowId = target.windowId {
            let canTrySCK = CGPreflightScreenCaptureAccess() || target.kind == .macosApp
            if canTrySCK {
                do {
                    if let png = try await captureViaSCK(windowId: windowId, target: target) {
                        return png
                    }
                } catch {
                    CaptureLog.warn("SCScreenshotManager snapshot failed: \(error)")
                    if target.kind == .macosApp && (isScreenRecordingPermissionError(error) || !CGPreflightScreenCaptureAccess()) {
                        throw CaptureEngineError.screenRecordingDenied(
                            "缺少录屏权限，无法对 \(target.appName) 截图。\(screenRecordingPermissionHint)"
                        )
                    }
                }
            }
        }

        // 2. Automatic iOS Simulator fallback: `simctl io <udid> screenshot --type=png -`
        // Works even without Screen Recording TCC or when Simulator.app window is off-screen!
        if target.kind == .iosSimulator, let udid = target.simulatorUdid {
            if let png = SimctlClient.captureScreenshot(udid: udid, type: "png", timeout: 8.0) {
                return png
            }
        }

        // 3. Last-resort CGWindowListCreateImage fallback for macOS windows
        if let windowId = target.windowId,
           let cgImage = LegacyWindowCapture.captureWindow(windowId: windowId),
           let png = ImageEncoder.encodePNG(from: cgImage) {
            return png
        }

        if !CGPreflightScreenCaptureAccess() {
            throw CaptureEngineError.screenRecordingDenied(
                "截图失败，可能缺少录屏权限。\(screenRecordingPermissionHint)"
            )
        }
        throw CaptureEngineError.captureFailed("无法获取目标窗口或模拟器的 PNG 截图。")
    }

    static func captureViaSCK(windowId: UInt32, target: ResolvedCaptureTarget) async throws -> Data? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let scWindow = findSCWindow(in: content.windows, target: target, preferredWindowId: windowId) else {
            return nil
        }
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let config = makeSnapshotConfiguration(for: scWindow)
        let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return ImageEncoder.encodePNG(from: cgImage)
    }

    static func findSCWindow(
        in windows: [SCWindow],
        target: ResolvedCaptureTarget,
        preferredWindowId: UInt32? = nil
    ) -> SCWindow? {
        if let wid = preferredWindowId ?? target.windowId,
           let exact = windows.first(where: { $0.windowID == wid }) {
            return exact
        }
        let matchingPid = target.pid.map { pid in windows.filter { $0.owningApplication?.processID == pid } } ?? []
        if let title = target.windowTitle?.lowercased(), !title.isEmpty {
            if let byTitle = matchingPid.first(where: { $0.title?.lowercased() == title })
                ?? matchingPid.first(where: { $0.title?.lowercased().contains(title) == true }) {
                return byTitle
            }
        }
        if let largestByPid = matchingPid
            .filter({ $0.frame.width >= 50 && $0.frame.height >= 50 })
            .max(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) }) {
            return largestByPid
        }
        if let bundleId = target.bundleId?.lowercased() {
            let byBundle = windows.filter {
                $0.owningApplication?.bundleIdentifier.lowercased() == bundleId
                    && $0.frame.width >= 50 && $0.frame.height >= 50
            }
            if let largest = byBundle.max(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) }) {
                return largest
            }
        }
        return nil
    }

    static func makeSnapshotConfiguration(for scWindow: SCWindow) -> SCStreamConfiguration {
        let scale = TargetDiscovery.displayScaleFactor(for: scWindow.frame)
        let dims = ImageEncoder.scaledDimensions(
            windowBounds: scWindow.frame,
            scaleFactor: scale,
            maxWidth: 3840
        )
        let config = SCStreamConfiguration()
        config.width = dims.width
        config.height = dims.height
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.scalesToFit = true
        config.ignoreShadowsSingleWindow = true
        return config
    }
}

// MARK: - Live Stream Engine (`--stream`)

private final class SCStreamBridge: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    weak var session: LiveStreamSession?

    init(session: LiveStreamSession) {
        self.session = session
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        session?.handleSampleBuffer(sampleBuffer, type: type)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        session?.handleStreamStopped(stream, error: error)
    }
}

final class LiveStreamSession: @unchecked Sendable {
    private let packetWriter: PacketWriter
    private let inputController: RemoteInputController
    private let frameQueue = DispatchQueue(label: "net.lesir.momus.capture.frames", qos: .userInteractive)
    private let controlQueue = DispatchQueue(label: "net.lesir.momus.capture.control", qos: .userInitiated)
    private let simctlQueue = DispatchQueue(label: "net.lesir.momus.capture.simctl", qos: .userInitiated)

    private let stateLock = NSLock()
    private var selector: CaptureTargetSelector
    private var settings: StreamSettings
    private var currentTarget: ResolvedCaptureTarget?
    private var activeCaptureMode: String = "sck"
    private var isStopping = false
    private var isEncodingFrame = false
    private var simctlBusy = false
    private var frameSeq: UInt64 = 0
    private var lastEncodedFrameDimensions: (width: Int, height: Int) = (0, 0)
    private var lastKnownWindowFrame: CGRect = .zero
    private var lastResizeConfigUpdateTime: CFAbsoluteTime = 0
    private var lastSimctlErrorCount = 0
    private var hasNotifiedScreenRecordingDenied = false

    // Active capture resources
    private var activeStream: SCStream?
    private var activeFilter: SCContentFilter?
    private var activeSCWindow: SCWindow?
    private var bridge: SCStreamBridge?
    private var simctlTimer: DispatchSourceTimer?
    private var retryTimer: DispatchSourceTimer?

    private let finishedSemaphore = DispatchSemaphore(value: 0)
    private var signaledFinished = false

    init(selector: CaptureTargetSelector, settings: StreamSettings, packetWriter: PacketWriter) {
        self.selector = selector
        self.settings = settings
        self.packetWriter = packetWriter
        self.inputController = RemoteInputController()
        self.bridge = SCStreamBridge(session: self)
    }

    func start() {
        packetWriter.setBrokenPipeHandler { [weak self] in
            CaptureLog.info("Stdout pipe closed by peer; stopping capture worker.")
            self?.stop()
        }
        controlQueue.async { [weak self] in
            self?.startOrReconnectCapture()
        }
    }

    func waitUntilStopped() {
        finishedSemaphore.wait()
    }

    func stop() {
        var shouldCleanup = false
        stateLock.lock()
        if !isStopping {
            isStopping = true
            shouldCleanup = true
        }
        stateLock.unlock()

        guard shouldCleanup else { return }

        cancelTimers()

        let streamToStop: SCStream?
        stateLock.lock()
        streamToStop = activeStream
        activeStream = nil
        activeFilter = nil
        activeSCWindow = nil
        stateLock.unlock()

        if let streamToStop {
            let stopDone = DispatchSemaphore(value: 0)
            Task.detached {
                do {
                    try await streamToStop.stopCapture()
                } catch {
                    CaptureLog.warn("SCStream stopCapture returned error on exit: \(error)")
                }
                stopDone.signal()
            }
            _ = stopDone.wait(timeout: .now() + 1.0)
        }

        if !packetWriter.isBrokenPipe {
            packetWriter.flush()
        }

        stateLock.lock()
        let shouldSignal = !signaledFinished
        signaledFinished = true
        stateLock.unlock()
        if shouldSignal {
            finishedSemaphore.signal()
        }
    }

    // MARK: - Stdin Command Routing

    func handleInputCommand(_ command: CaptureInputCommand) {
        if checkStopping() { return }
        switch command.type.lowercased() {
        case "snapshot":
            handleSnapshotCommand(requestId: command.requestId)
        case "quality":
            handleQualityCommand(command)
        case "retarget":
            handleRetargetCommand(command)
        default:
            inputController.handle(command, packetWriter: packetWriter)
        }
    }

    private func handleQualityCommand(_ cmd: CaptureInputCommand) {
        var updated: StreamSettings
        let mode: String
        let stream: SCStream?
        let window: SCWindow?

        stateLock.lock()
        if let fps = cmd.fps {
            settings.fps = StreamSettings.clampFPS(fps)
        }
        if let maxWidth = cmd.maxWidth {
            settings.maxWidth = StreamSettings.clampMaxWidth(maxWidth)
        }
        if let q = cmd.jpegQuality {
            settings.jpegQuality = StreamSettings.clampQuality(q)
        }
        updated = settings
        mode = activeCaptureMode
        stream = activeStream
        window = activeSCWindow
        stateLock.unlock()

        if mode == "sck", let stream, let window {
            let newConfig = makeStreamConfiguration(for: window.frame, settings: updated)
            Task.detached { [weak self] in
                do {
                    try await stream.updateConfiguration(newConfig)
                    self?.emitCurrentStatus(state: "streaming", message: "已更新画质设置")
                } catch {
                    CaptureLog.warn("Failed to update SCStream configuration: \(error)")
                }
            }
        } else if mode == "simctl" {
            controlQueue.async { [weak self] in
                self?.rescheduleSimctlTimer()
                self?.emitCurrentStatus(state: "streaming", message: "已更新画质设置")
            }
        } else {
            emitCurrentStatus(state: "connecting", message: "已更新画质设置")
        }
    }

    private func handleRetargetCommand(_ cmd: CaptureInputCommand) {
        stateLock.lock()
        if let wid = cmd.windowId {
            selector.windowId = wid
        }
        if let app = cmd.appName?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
            selector.appName = app
            if cmd.windowId == nil { selector.windowId = nil }
        }
        if let bid = cmd.bundleId?.trimmingCharacters(in: .whitespacesAndNewlines), !bid.isEmpty {
            selector.bundleId = bid
            if cmd.windowId == nil { selector.windowId = nil }
        }
        if let udid = cmd.simulatorUdid?.trimmingCharacters(in: .whitespacesAndNewlines), !udid.isEmpty {
            selector.kind = .iosSimulator
            selector.simulatorUdid = udid
            if cmd.windowId == nil { selector.windowId = nil }
        }
        hasNotifiedScreenRecordingDenied = false
        stateLock.unlock()

        emitCurrentStatus(state: "retargeting", message: "正在重新定位目标窗口…")
        controlQueue.async { [weak self] in
            self?.startOrReconnectCapture()
        }
    }

    private func handleSnapshotCommand(requestId: String?) {
        Task.detached { [weak self] in
            guard let self, !self.checkStopping() else { return }
            await self.captureAndEmitSnapshot(requestId: requestId)
        }
    }

    private func captureAndEmitSnapshot(requestId: String?) async {
        let snapshotState: (mode: String, target: ResolvedCaptureTarget?, filter: SCContentFilter?, scWindow: SCWindow?) = stateLock.withLock {
            (activeCaptureMode, currentTarget, activeFilter, activeSCWindow)
        }

        // 1. Primary crisp lossless snapshot via SCScreenshotManager when SCK filter is active
        if let filter = snapshotState.filter, let scWindow = snapshotState.scWindow {
            do {
                let config = CaptureSnapshotter.makeSnapshotConfiguration(for: scWindow)
                let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                if let png = ImageEncoder.encodePNG(from: cgImage) {
                    emitPNGSnapshotPacket(
                        pngData: png,
                        width: cgImage.width,
                        height: cgImage.height,
                        captureMode: "sck",
                        target: snapshotState.target,
                        requestId: requestId
                    )
                    return
                }
            } catch {
                CaptureLog.warn("In-stream SCScreenshotManager failed: \(error)")
            }
        }

        // 2. Fallback for iOS Simulator via `simctl io <udid> screenshot --type=png -`
        if let target = snapshotState.target, target.kind == .iosSimulator, let udid = target.simulatorUdid {
            if let png = SimctlClient.captureScreenshot(udid: udid, type: "png", timeout: 8.0) {
                let dims = ImageEncoder.imageDimensions(from: png) ?? (0, 0)
                emitPNGSnapshotPacket(
                    pngData: png,
                    width: dims.width,
                    height: dims.height,
                    captureMode: "simctl",
                    target: target,
                    requestId: requestId
                )
                return
            }
        }

        // 3. Last-resort CGWindowListCreateImage fallback or one-shot CaptureSnapshotter
        if let target = snapshotState.target,
           let wid = target.windowId,
           let cgImage = LegacyWindowCapture.captureWindow(windowId: wid),
           let png = ImageEncoder.encodePNG(from: cgImage) {
            emitPNGSnapshotPacket(
                pngData: png,
                width: cgImage.width,
                height: cgImage.height,
                captureMode: "cgwindow",
                target: target,
                requestId: requestId
            )
            return
        }

        if snapshotState.filter == nil {
            let currentSel = stateLock.withLock { selector }
            if let png = try? await CaptureSnapshotter.capturePNG(selector: currentSel) {
                let dims = ImageEncoder.imageDimensions(from: png) ?? (0, 0)
                emitPNGSnapshotPacket(
                    pngData: png,
                    width: dims.width,
                    height: dims.height,
                    captureMode: snapshotState.mode,
                    target: snapshotState.target,
                    requestId: requestId
                )
                return
            }
        }

        packetWriter.sendError(CaptureErrorPayload(
            code: "SNAPSHOT_FAILED",
            message: "获取无损 PNG 截图失败，请检查目标窗口是否仍处于打开状态。",
            recoverable: true,
            requestId: requestId
        ))
    }

    private func emitPNGSnapshotPacket(
        pngData: Data,
        width: Int,
        height: Int,
        captureMode: String,
        target: ResolvedCaptureTarget?,
        requestId: String?
    ) {
        let seq = nextSequence()
        let meta = CaptureFrameMeta(
            width: width,
            height: height,
            seq: seq,
            timestampMs: PacketWriter.nowMs(),
            windowId: target?.windowId,
            windowTitle: target?.windowTitle,
            appName: target?.appName,
            simulatorUdid: target?.simulatorUdid,
            captureMode: captureMode,
            requestId: requestId
        )
        packetWriter.sendPNGSnapshot(meta: meta, pngData: pngData)
    }

    // MARK: - Capture Lifecycle

    private func startOrReconnectCapture() {
        if checkStopping() { return }
        teardownActiveCaptureLocked()

        let currentSelector: CaptureTargetSelector
        let currentSettings: StreamSettings
        stateLock.lock()
        currentSelector = selector
        currentSettings = settings
        stateLock.unlock()

        let hasScreenRecording = CGPreflightScreenCaptureAccess()
        packetWriter.sendStatus(CaptureStatusPayload(
            state: "connecting",
            captureMode: nil,
            message: "正在查找目标窗口…",
            fps: currentSettings.fps,
            maxWidth: currentSettings.maxWidth,
            jpegQuality: currentSettings.jpegQuality,
            accessibilityTrusted: RemoteInputController.isAccessibilityTrusted,
            screenRecordingGranted: hasScreenRecording
        ))

        guard let target = TargetDiscovery.resolveTarget(selector: currentSelector) else {
            let msg: String
            if currentSelector.kind == .iosSimulator {
                msg = "未找到已启动的 iOS 模拟器（\(currentSelector.simulatorUdid ?? "booted")）。请先启动模拟器，Momus 将自动重连。"
            } else {
                let hintName = currentSelector.appName ?? currentSelector.bundleId ?? currentSelector.windowTitle ?? currentSelector.windowId.map(String.init) ?? "目标应用"
                msg = "未找到可见的 macOS 应用窗口（\(hintName)）。请打开或取消最小化窗口，Momus 将自动重连。"
            }
            packetWriter.sendError(CaptureErrorPayload(
                code: "TARGET_NOT_FOUND",
                message: msg,
                recoverable: true
            ))
            scheduleRetry(after: 2.0)
            return
        }

        stateLock.lock()
        currentTarget = target
        lastKnownWindowFrame = target.windowBounds ?? .zero
        stateLock.unlock()
        inputController.updateTarget(target)

        // If iOS Simulator has no visible window or no Screen Recording permission, go straight to simctl fallback!
        if target.kind == .iosSimulator, let udid = target.simulatorUdid {
            if target.windowId == nil {
                startSimctlFallback(
                    target: target,
                    udid: udid,
                    reason: "模拟器窗口未在屏幕上显示，已自动使用 simctl 抓帧模式（支持远程刷新与截图）。"
                )
                return
            }
            if !hasScreenRecording {
                startSimctlFallback(
                    target: target,
                    udid: udid,
                    reason: "未授予录屏权限，已自动切换为 simctl 抓帧模式（无需录屏权限即可预览与批注）。"
                )
                return
            }
        }

        // Avoid repeatedly invoking SCShareableContent when macOS Screen Recording TCC is still denied
        if target.kind == .macosApp && !hasScreenRecording {
            let alreadyNotified = stateLock.withLock { () -> Bool in
                let prev = hasNotifiedScreenRecordingDenied
                hasNotifiedScreenRecordingDenied = true
                return prev
            }
            if !alreadyNotified {
                packetWriter.sendError(CaptureErrorPayload(
                    code: "SCREEN_RECORDING_PERMISSION",
                    message: "缺少「录屏与系统录音」权限，无法实时捕获 \(target.appName)。",
                    hint: screenRecordingPermissionHint,
                    recoverable: true
                ))
            }
            scheduleRetry(after: 3.0)
            return
        }

        stateLock.withLock {
            hasNotifiedScreenRecordingDenied = false
        }

        // Primary path: ScreenCaptureKit SCStream
        if target.windowId != nil {
            Task.detached { [weak self] in
                guard let self, !self.checkStopping() else { return }
                await self.startScreenCaptureKit(target: target)
            }
        } else {
            packetWriter.sendError(CaptureErrorPayload(
                code: "TARGET_NOT_FOUND",
                message: "目标缺少有效窗口 ID。",
                recoverable: true
            ))
            scheduleRetry(after: 2.0)
        }
    }

    private func startScreenCaptureKit(target: ResolvedCaptureTarget) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            if checkStopping() { return }

            guard let scWindow = CaptureSnapshotter.findSCWindow(in: content.windows, target: target) else {
                if target.kind == .iosSimulator, let udid = target.simulatorUdid {
                    startSimctlFallback(
                        target: target,
                        udid: udid,
                        reason: "ScreenCaptureKit 未找到模拟器窗口，已自动切换为 simctl 抓帧模式。"
                    )
                    return
                }
                packetWriter.sendError(CaptureErrorPayload(
                    code: "TARGET_NOT_FOUND",
                    message: "目标窗口已关闭或不可见（\(target.appName)），正在等待恢复…",
                    recoverable: true
                ))
                scheduleRetry(after: 2.0)
                return
            }

            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let currentSettings = getSettings()
            let config = makeStreamConfiguration(for: scWindow.frame, settings: currentSettings)

            guard let bridge = self.bridge else { return }
            let stream = SCStream(filter: filter, configuration: config, delegate: bridge)
            try stream.addStreamOutput(bridge, type: .screen, sampleHandlerQueue: frameQueue)
            try await stream.startCapture()

            if checkStopping() {
                try? await stream.stopCapture()
                return
            }

            var updatedTarget = target
            updatedTarget.windowId = scWindow.windowID
            updatedTarget.windowBounds = scWindow.frame
            if let title = scWindow.title, !title.isEmpty {
                updatedTarget.windowTitle = title
            }

            stateLock.withLock {
                activeStream = stream
                activeFilter = filter
                activeSCWindow = scWindow
                activeCaptureMode = "sck"
                currentTarget = updatedTarget
                lastKnownWindowFrame = scWindow.frame
            }

            inputController.updateTarget(updatedTarget)
            emitCurrentStatus(state: "streaming", message: "ScreenCaptureKit 实时推流已启动")

            // Kick an initial frame via SCScreenshotManager if the window is static
            // so the browser sees pixels immediately without waiting for the target window to repaint!
            await emitInitialSCKFrameIfNeeded(filter: filter, scWindow: scWindow, target: updatedTarget)
        } catch {
            if checkStopping() { return }
            CaptureLog.warn("SCStream start failed: \(error)")

            if target.kind == .iosSimulator, let udid = target.simulatorUdid {
                startSimctlFallback(
                    target: target,
                    udid: udid,
                    reason: "ScreenCaptureKit 启动失败，已自动切换为 simctl 抓帧模式。"
                )
                return
            }

            if isScreenRecordingPermissionError(error) || !CGPreflightScreenCaptureAccess() {
                packetWriter.sendError(CaptureErrorPayload(
                    code: "SCREEN_RECORDING_PERMISSION",
                    message: "缺少「录屏与系统录音」权限，无法实时捕获 \(target.appName)。",
                    hint: screenRecordingPermissionHint,
                    recoverable: true
                ))
                scheduleRetry(after: 3.0)
            } else {
                packetWriter.sendError(CaptureErrorPayload(
                    code: "CAPTURE_FAILED",
                    message: "ScreenCaptureKit 启动失败：\(error.localizedDescription)",
                    recoverable: true
                ))
                scheduleRetry(after: 2.5)
            }
        }
    }

    private func emitInitialSCKFrameIfNeeded(
        filter: SCContentFilter,
        scWindow: SCWindow,
        target: ResolvedCaptureTarget
    ) async {
        // Wait briefly to see if SCStream already delivered its own initial frame
        try? await Task.sleep(nanoseconds: 120_000_000)
        if checkStopping() { return }

        let hasEmittedFrame: Bool = stateLock.withLock {
            frameSeq > 0
        }
        if hasEmittedFrame { return }

        let currentSettings = getSettings()
        let config = makeStreamConfiguration(for: scWindow.frame, settings: currentSettings)
        do {
            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            guard let jpeg = ImageEncoder.encodeJPEG(from: cgImage, quality: currentSettings.jpegQuality) else {
                return
            }
            let seq = nextSequence()
            stateLock.withLock {
                lastEncodedFrameDimensions = (cgImage.width, cgImage.height)
            }

            let meta = CaptureFrameMeta(
                width: cgImage.width,
                height: cgImage.height,
                seq: seq,
                timestampMs: PacketWriter.nowMs(),
                windowId: target.windowId,
                windowTitle: target.windowTitle,
                appName: target.appName,
                simulatorUdid: target.simulatorUdid,
                captureMode: "sck"
            )
            packetWriter.sendJPEGFrame(meta: meta, jpegData: jpeg)
        } catch {
            // Non-fatal: SCStream will still deliver frames on next repaint
            CaptureLog.warn("Initial SCK frame kick skipped: \(error)")
        }
    }

    private func makeStreamConfiguration(for windowFrame: CGRect, settings: StreamSettings) -> SCStreamConfiguration {
        let scale = TargetDiscovery.displayScaleFactor(for: windowFrame)
        let dims = ImageEncoder.scaledDimensions(
            windowBounds: windowFrame,
            scaleFactor: scale,
            maxWidth: settings.maxWidth
        )
        let config = SCStreamConfiguration()
        config.width = dims.width
        config.height = dims.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, settings.fps)))
        config.queueDepth = 2
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.scalesToFit = true
        config.ignoreShadowsSingleWindow = true
        return config
    }

    // MARK: - SCStream Sample Handling (Zero-Growth Backpressure)

    func handleSampleBuffer(_ sampleBuffer: CMSampleBuffer, type: SCStreamOutputType) {
        guard type == .screen, !checkStopping(), sampleBuffer.isValid else { return }

        // Check frame status attachment: only encode complete frames
        if let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let attachments = attachmentsArray.first {
            if let statusRaw = attachments[.status] as? Int,
               let status = SCFrameStatus(rawValue: statusRaw),
               status != .complete {
                return
            }
            if let screenRectDict = attachments[.screenRect] as? NSDictionary,
               let screenRect = CGRect(dictionaryRepresentation: screenRectDict),
               screenRect.width > 1, screenRect.height > 1 {
                inputController.updateWindowFrame(screenRect)
                maybeAdjustStreamSize(for: screenRect)
            }
        }

        // Adaptive backpressure: drop incoming frames while previous frame is still encoding
        stateLock.lock()
        if isEncodingFrame || isStopping {
            stateLock.unlock()
            return
        }
        isEncodingFrame = true
        let quality = settings.jpegQuality
        let target = currentTarget
        stateLock.unlock()

        defer {
            stateLock.lock()
            isEncodingFrame = false
            stateLock.unlock()
        }

        autoreleasepool {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            guard let encoded = ImageEncoder.encodeJPEG(from: pixelBuffer, quality: quality) else { return }

            let seq = nextSequence()
            stateLock.lock()
            lastEncodedFrameDimensions = (encoded.width, encoded.height)
            stateLock.unlock()

            let meta = CaptureFrameMeta(
                width: encoded.width,
                height: encoded.height,
                seq: seq,
                timestampMs: PacketWriter.nowMs(),
                windowId: target?.windowId,
                windowTitle: target?.windowTitle,
                appName: target?.appName,
                simulatorUdid: target?.simulatorUdid,
                captureMode: "sck"
            )
            packetWriter.sendJPEGFrame(meta: meta, jpegData: encoded.data)
        }
    }

    private func maybeAdjustStreamSize(for newFrame: CGRect) {
        let now = CFAbsoluteTimeGetCurrent()
        let streamToUpdate: SCStream?
        let currentSettings: StreamSettings

        stateLock.lock()
        let widthDelta = abs(newFrame.width - lastKnownWindowFrame.width)
        let heightDelta = abs(newFrame.height - lastKnownWindowFrame.height)
        guard (widthDelta > 8 || heightDelta > 8),
              now - lastResizeConfigUpdateTime > 0.4,
              let stream = activeStream else {
            stateLock.unlock()
            return
        }
        lastKnownWindowFrame = newFrame
        lastResizeConfigUpdateTime = now
        streamToUpdate = stream
        currentSettings = settings
        stateLock.unlock()

        if let streamToUpdate {
            let newConfig = makeStreamConfiguration(for: newFrame, settings: currentSettings)
            Task.detached {
                try? await streamToUpdate.updateConfiguration(newConfig)
            }
        }
    }

    func handleStreamStopped(_ stream: SCStream, error: any Error) {
        if checkStopping() { return }

        let target: ResolvedCaptureTarget?
        stateLock.lock()
        guard activeStream === stream else {
            stateLock.unlock()
            return
        }
        activeStream = nil
        activeFilter = nil
        activeSCWindow = nil
        target = currentTarget
        stateLock.unlock()

        CaptureLog.warn("SCStream stopped unexpectedly: \(error)")

        if let target, target.kind == .iosSimulator, let udid = target.simulatorUdid {
            controlQueue.async { [weak self] in
                self?.startSimctlFallback(
                    target: target,
                    udid: udid,
                    reason: "ScreenCaptureKit 推流中断，已自动切换为 simctl 抓帧模式。"
                )
            }
            return
        }

        if isScreenRecordingPermissionError(error) {
            packetWriter.sendError(CaptureErrorPayload(
                code: "SCREEN_RECORDING_PERMISSION",
                message: "录屏权限被撤销或未授权，推流已停止。",
                hint: screenRecordingPermissionHint,
                recoverable: true
            ))
            scheduleRetry(after: 3.0)
        } else {
            packetWriter.sendError(CaptureErrorPayload(
                code: "STREAM_INTERRUPTED",
                message: "目标窗口推流已中断（\(error.localizedDescription)），正在尝试自动重连…",
                recoverable: true
            ))
            scheduleRetry(after: 2.0)
        }
    }

    // MARK: - iOS Simulator `simctl` Fallback Loop

    private func startSimctlFallback(target: ResolvedCaptureTarget, udid: String, reason: String) {
        if checkStopping() { return }
        teardownActiveCaptureLocked()

        stateLock.lock()
        currentTarget = target
        activeCaptureMode = "simctl"
        lastSimctlErrorCount = 0
        stateLock.unlock()

        emitCurrentStatus(state: "streaming", message: reason)
        rescheduleSimctlTimer()
    }

    private func rescheduleSimctlTimer() {
        if checkStopping() { return }

        stateLock.lock()
        simctlTimer?.cancel()
        simctlTimer = nil
        let effectiveFPS = min(max(settings.fps, 1), 6)
        let timer = DispatchSource.makeTimerSource(queue: simctlQueue)
        simctlTimer = timer
        stateLock.unlock()

        let intervalMs = max(160, Int((1000.0 / Double(effectiveFPS)).rounded()))
        timer.schedule(deadline: .now(), repeating: .milliseconds(intervalMs), leeway: .milliseconds(30))
        timer.setEventHandler { [weak self] in
            self?.runSimctlCaptureTick()
        }
        timer.resume()
    }

    private func runSimctlCaptureTick() {
        let context: (udid: String, target: ResolvedCaptureTarget, settings: StreamSettings)? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            if isStopping || simctlBusy { return nil }
            guard let target = currentTarget, let udid = target.simulatorUdid else { return nil }
            simctlBusy = true
            return (udid, target, settings)
        }()

        guard let ctx = context else { return }
        defer {
            stateLock.lock()
            simctlBusy = false
            stateLock.unlock()
        }

        autoreleasepool {
            guard let rawJpeg = SimctlClient.captureScreenshot(udid: ctx.udid, type: "jpeg", timeout: 4.0) else {
                stateLock.lock()
                lastSimctlErrorCount += 1
                let errCount = lastSimctlErrorCount
                stateLock.unlock()

                if errCount == 3 || (errCount > 3 && errCount % 10 == 0) {
                    packetWriter.sendError(CaptureErrorPayload(
                        code: "SIMCTL_CAPTURE_FAILED",
                        message: "simctl 抓取模拟器画面失败（\(ctx.udid)），请确认模拟器仍在运行。",
                        recoverable: true
                    ))
                }
                return
            }

            guard let encoded = ImageEncoder.fitJPEG(
                from: rawJpeg,
                maxWidth: ctx.settings.maxWidth,
                quality: ctx.settings.jpegQuality
            ) else {
                return
            }

            let seq = nextSequence()
            stateLock.lock()
            lastSimctlErrorCount = 0
            lastEncodedFrameDimensions = (encoded.width, encoded.height)
            stateLock.unlock()

            let meta = CaptureFrameMeta(
                width: encoded.width,
                height: encoded.height,
                seq: seq,
                timestampMs: PacketWriter.nowMs(),
                windowId: ctx.target.windowId,
                windowTitle: ctx.target.windowTitle,
                appName: ctx.target.appName,
                simulatorUdid: ctx.target.simulatorUdid,
                captureMode: "simctl"
            )
            packetWriter.sendJPEGFrame(meta: meta, jpegData: encoded.data)
        }
    }

    // MARK: - Helpers

    private func scheduleRetry(after seconds: Double) {
        if checkStopping() { return }
        stateLock.lock()
        retryTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        retryTimer = timer
        stateLock.unlock()

        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler { [weak self] in
            guard let self, !self.checkStopping() else { return }
            self.startOrReconnectCapture()
        }
        timer.resume()
    }

    private func cancelTimers() {
        stateLock.lock()
        let sTimer = simctlTimer
        let rTimer = retryTimer
        simctlTimer = nil
        retryTimer = nil
        stateLock.unlock()

        sTimer?.cancel()
        rTimer?.cancel()
    }

    private func teardownActiveCaptureLocked() {
        cancelTimers()

        let oldStream: SCStream?
        stateLock.lock()
        oldStream = activeStream
        activeStream = nil
        activeFilter = nil
        activeSCWindow = nil
        stateLock.unlock()

        if let oldStream {
            Task.detached {
                try? await oldStream.stopCapture()
            }
        }
    }

    private func emitCurrentStatus(state: String, message: String? = nil) {
        stateLock.lock()
        let target = currentTarget
        let mode = activeCaptureMode
        let cfg = settings
        let dims = lastEncodedFrameDimensions
        stateLock.unlock()

        let width = dims.width > 0 ? dims.width : target?.windowBounds.map { Int($0.width.rounded()) }
        let height = dims.height > 0 ? dims.height : target?.windowBounds.map { Int($0.height.rounded()) }

        packetWriter.sendStatus(CaptureStatusPayload(
            state: state,
            captureMode: mode,
            message: message,
            windowId: target?.windowId,
            windowTitle: target?.windowTitle,
            appName: target?.appName,
            bundleId: target?.bundleId,
            pid: target?.pid,
            simulatorUdid: target?.simulatorUdid,
            simulatorName: target?.simulatorName,
            width: width,
            height: height,
            fps: cfg.fps,
            maxWidth: cfg.maxWidth,
            jpegQuality: cfg.jpegQuality,
            accessibilityTrusted: RemoteInputController.isAccessibilityTrusted,
            screenRecordingGranted: CGPreflightScreenCaptureAccess()
        ))
    }

    private func checkStopping() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isStopping
    }

    private func getSettings() -> StreamSettings {
        stateLock.lock()
        defer { stateLock.unlock() }
        return settings
    }

    private func nextSequence() -> UInt64 {
        stateLock.lock()
        frameSeq += 1
        let val = frameSeq
        stateLock.unlock()
        return val
    }
}
