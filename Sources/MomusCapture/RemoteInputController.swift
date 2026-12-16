// Sources/MomusCapture/RemoteInputController.swift
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import MomusShared

/// Injects normalized mouse, drag, wheel, keyboard, Unicode/IME text, and iOS Simulator actions
/// into the live target window/application using CoreGraphics `CGEvent` and `simctl`.
final class RemoteInputController: @unchecked Sendable {
    private let queue = DispatchQueue(label: "net.lesir.momus.capture.input", qos: .userInteractive)
    private let stateLock = NSLock()

    private var target: ResolvedCaptureTarget?
    private var lastFrameRefreshTime: CFAbsoluteTime = 0
    private var lastActivateTime: CFAbsoluteTime = 0

    // Mouse / drag tracking (accessed exclusively on `queue`)
    private var isLeftMouseDown = false
    private var isRightMouseDown = false
    private var lastCursorPoint: CGPoint?
    private var lastClickTime: CFAbsoluteTime = 0
    private var lastClickPoint: CGPoint?
    private var consecutiveClickCount: Int64 = 0

    init(target: ResolvedCaptureTarget? = nil) {
        self.target = target
        self.lastFrameRefreshTime = CFAbsoluteTimeGetCurrent()
    }

    static var isAccessibilityTrusted: Bool {
        AXIsProcessTrusted()
    }

    func updateTarget(_ newTarget: ResolvedCaptureTarget?) {
        stateLock.lock()
        target = newTarget
        lastFrameRefreshTime = CFAbsoluteTimeGetCurrent()
        stateLock.unlock()

        queue.async { [weak self] in
            self?.isLeftMouseDown = false
            self?.isRightMouseDown = false
        }
    }

    func updateWindowFrame(_ frame: CGRect) {
        guard frame.width > 1, frame.height > 1 else { return }
        stateLock.lock()
        target?.windowBounds = frame
        lastFrameRefreshTime = CFAbsoluteTimeGetCurrent()
        stateLock.unlock()
    }

    func handle(_ command: CaptureInputCommand, packetWriter: PacketWriter) {
        queue.async { [weak self] in
            self?.execute(command, packetWriter: packetWriter)
        }
    }

    private func execute(_ cmd: CaptureInputCommand, packetWriter: PacketWriter) {
        autoreleasepool {
            let cmdType = cmd.type.lowercased()
            switch cmdType {
            case "mousemove":
                handleMouseMove(cmd)
            case "mousedown":
                handleMouseDown(cmd)
            case "mouseup":
                handleMouseUp(cmd)
            case "click":
                handleClick(cmd, doubleClick: false)
            case "dblclick":
                handleClick(cmd, doubleClick: true)
            case "rightclick":
                handleRightClick(cmd)
            case "wheel":
                handleWheel(cmd)
            case "keydown":
                handleKey(cmd, isDown: true)
            case "keyup":
                handleKey(cmd, isDown: false)
            case "shortcut":
                handleShortcut(cmd)
            case "text":
                if let text = cmd.text, !text.isEmpty {
                    activateTargetApp(raiseWindow: false)
                    injectUnicodeText(text)
                }
            case "sim_action":
                handleSimulatorAction(cmd, packetWriter: packetWriter)
            default:
                CaptureLog.warn("Unsupported input command type: \(cmd.type)")
            }
        }
    }

    // MARK: - Target Frame & Focus

    private func currentTargetSnapshot(refreshIfOlderThan maxAge: TimeInterval) -> ResolvedCaptureTarget? {
        let now = CFAbsoluteTimeGetCurrent()
        stateLock.lock()
        let current = target
        let age = now - lastFrameRefreshTime
        stateLock.unlock()

        guard var resolved = current else { return nil }
        if let wid = resolved.windowId, (resolved.windowBounds == nil || age > maxAge) {
            if let liveFrame = TargetDiscovery.currentWindowFrame(windowId: wid) {
                resolved.windowBounds = liveFrame
                stateLock.lock()
                if target?.windowId == wid {
                    target?.windowBounds = liveFrame
                    lastFrameRefreshTime = now
                }
                stateLock.unlock()
            }
        } else if resolved.windowId == nil, resolved.kind == .iosSimulator, age > 2.0 {
            // If Simulator window appeared after starting headless simctl mode, bind to it lazily.
            let selector = CaptureTargetSelector(
                kind: .iosSimulator,
                windowTitle: resolved.windowTitle,
                simulatorUdid: resolved.simulatorUdid
            )
            if let refreshed = TargetDiscovery.resolveTarget(selector: selector),
               let wid = refreshed.windowId, let frame = refreshed.windowBounds {
                resolved.windowId = wid
                resolved.pid = refreshed.pid
                resolved.windowBounds = frame
                stateLock.lock()
                target = resolved
                lastFrameRefreshTime = now
                stateLock.unlock()
            } else {
                stateLock.lock()
                lastFrameRefreshTime = now
                stateLock.unlock()
            }
        }
        return resolved
    }

    private func resolvePoint(x: Double?, y: Double?, maxFrameAge: TimeInterval) -> CGPoint? {
        guard let target = currentTargetSnapshot(refreshIfOlderThan: maxFrameAge),
              let frame = target.windowBounds else {
            return lastCursorPoint
        }
        if let x, let y {
            let pt = CoordinateMapper.mapNormalized(x: x, y: y, in: frame)
            lastCursorPoint = pt
            return pt
        }
        return lastCursorPoint ?? CGPoint(x: frame.midX, y: frame.midY)
    }

    private func activateTargetApp(raiseWindow: Bool) {
        guard let target = currentTargetSnapshot(refreshIfOlderThan: 2.0) else {
            return
        }

        let runningApp: NSRunningApplication?
        if let pid = target.pid, pid > 0 {
            runningApp = NSRunningApplication(processIdentifier: pid)
        } else if target.kind == .iosSimulator {
            runningApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.iphonesimulator").first
        } else if let bundleId = target.bundleId {
            runningApp = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first
        } else {
            runningApp = nil
        }

        guard let app = runningApp else { return }

        let now = CFAbsoluteTimeGetCurrent()
        let shouldActivate: Bool
        stateLock.lock()
        if now - lastActivateTime > 0.25 {
            lastActivateTime = now
            shouldActivate = true
        } else {
            shouldActivate = false
        }
        stateLock.unlock()

        if !app.isActive && shouldActivate {
            _ = app.activate()
            usleep(20_000) // 20ms settle for window focus
        }
        if raiseWindow && AXIsProcessTrusted() {
            raiseTargetWindow(
                pid: app.processIdentifier,
                expectedFrame: target.windowBounds,
                expectedTitle: target.windowTitle
            )
        }
    }

    private func raiseTargetWindow(pid: Int32, expectedFrame: CGRect?, expectedTitle: String?) {
        let appElement = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef)
        guard err == .success, let axWindows = windowsRef as? [AXUIElement], !axWindows.isEmpty else {
            return
        }

        var matchedWindow: AXUIElement?
        if let expectedFrame {
            for win in axWindows {
                if let frame = axWindowFrame(win),
                   abs(frame.origin.x - expectedFrame.origin.x) <= 4,
                   abs(frame.origin.y - expectedFrame.origin.y) <= 4,
                   abs(frame.width - expectedFrame.width) <= 4,
                   abs(frame.height - expectedFrame.height) <= 4 {
                    matchedWindow = win
                    break
                }
            }
        }
        if matchedWindow == nil, let expectedTitle, !expectedTitle.isEmpty {
            for win in axWindows {
                var titleRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success,
                   let title = titleRef as? String,
                   title == expectedTitle {
                    matchedWindow = win
                    break
                }
            }
        }
        if let win = matchedWindow ?? axWindows.first {
            AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        }
    }

    private func axWindowFrame(_ window: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var pos = CGPoint.zero
        var size = CGSize.zero
        let axPos = posVal as! AXValue
        let axSize = sizeVal as! AXValue
        guard AXValueGetValue(axPos, .cgPoint, &pos),
              AXValueGetValue(axSize, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: pos, size: size)
    }

    // MARK: - Mouse Injection

    private func makeEventSource() -> CGEventSource? {
        CGEventSource(stateID: .hidSystemState) ?? CGEventSource(stateID: .combinedSessionState)
    }

    private func handleMouseMove(_ cmd: CaptureInputCommand) {
        guard let point = resolvePoint(x: cmd.x, y: cmd.y, maxFrameAge: 0.5) else { return }
        let source = makeEventSource()
        let eventType: CGEventType
        let button: CGMouseButton
        if isLeftMouseDown {
            eventType = .leftMouseDragged
            button = .left
        } else if isRightMouseDown {
            eventType = .rightMouseDragged
            button = .right
        } else {
            eventType = .mouseMoved
            button = .left
        }
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: eventType,
            mouseCursorPosition: point,
            mouseButton: button
        ) else { return }

        if let modifiers = cmd.modifiers, !modifiers.isEmpty {
            event.flags = KeyCodeMapper.eventFlags(from: modifiers)
        }
        event.post(tap: .cghidEventTap)
    }

    private func handleMouseDown(_ cmd: CaptureInputCommand) {
        guard let point = resolvePoint(x: cmd.x, y: cmd.y, maxFrameAge: 0.2) else { return }
        activateTargetApp(raiseWindow: true)

        let isRight = cmd.button?.lowercased() == "right"
        let source = makeEventSource()

        if isRight {
            isRightMouseDown = true
            guard let event = CGEvent(
                mouseEventSource: source,
                mouseType: .rightMouseDown,
                mouseCursorPosition: point,
                mouseButton: .right
            ) else { return }
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.flags = KeyCodeMapper.eventFlags(from: cmd.modifiers)
            event.post(tap: .cghidEventTap)
            return
        }

        let now = CFAbsoluteTimeGetCurrent()
        if let prevPt = lastClickPoint,
           now - lastClickTime <= 0.35,
           hypot(point.x - prevPt.x, point.y - prevPt.y) <= 6.0 {
            consecutiveClickCount = min(consecutiveClickCount + 1, 3)
        } else {
            consecutiveClickCount = 1
        }
        lastClickTime = now
        lastClickPoint = point
        isLeftMouseDown = true

        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: .leftMouseDown,
            mouseCursorPosition: point,
            mouseButton: .left
        ) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: consecutiveClickCount)
        event.flags = KeyCodeMapper.eventFlags(from: cmd.modifiers)
        event.post(tap: .cghidEventTap)
    }

    private func handleMouseUp(_ cmd: CaptureInputCommand) {
        guard let point = resolvePoint(x: cmd.x, y: cmd.y, maxFrameAge: 0.35) else {
            isLeftMouseDown = false
            isRightMouseDown = false
            return
        }
        let isRight = (cmd.button?.lowercased() == "right") || (cmd.button == nil && isRightMouseDown && !isLeftMouseDown)
        let source = makeEventSource()

        if isRight {
            isRightMouseDown = false
            guard let event = CGEvent(
                mouseEventSource: source,
                mouseType: .rightMouseUp,
                mouseCursorPosition: point,
                mouseButton: .right
            ) else { return }
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.flags = KeyCodeMapper.eventFlags(from: cmd.modifiers)
            event.post(tap: .cghidEventTap)
            return
        }

        let clickState = max(1, consecutiveClickCount)
        isLeftMouseDown = false
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: .leftMouseUp,
            mouseCursorPosition: point,
            mouseButton: .left
        ) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: clickState)
        event.flags = KeyCodeMapper.eventFlags(from: cmd.modifiers)
        event.post(tap: .cghidEventTap)
    }

    private func handleClick(_ cmd: CaptureInputCommand, doubleClick: Bool) {
        guard let point = resolvePoint(x: cmd.x, y: cmd.y, maxFrameAge: 0.2) else { return }
        activateTargetApp(raiseWindow: true)
        let source = makeEventSource()
        let flags = KeyCodeMapper.eventFlags(from: cmd.modifiers)

        let clicks: [Int64] = doubleClick ? [1, 2] : [1]
        for clickState in clicks {
            if let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left) {
                down.setIntegerValueField(.mouseEventClickState, value: clickState)
                down.flags = flags
                down.post(tap: .cghidEventTap)
            }
            usleep(12_000)
            if let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
                up.setIntegerValueField(.mouseEventClickState, value: clickState)
                up.flags = flags
                up.post(tap: .cghidEventTap)
            }
            if doubleClick && clickState == 1 {
                usleep(20_000)
            }
        }
        isLeftMouseDown = false
    }

    private func handleRightClick(_ cmd: CaptureInputCommand) {
        guard let point = resolvePoint(x: cmd.x, y: cmd.y, maxFrameAge: 0.2) else { return }
        activateTargetApp(raiseWindow: true)
        let source = makeEventSource()
        let flags = KeyCodeMapper.eventFlags(from: cmd.modifiers)

        if let down = CGEvent(mouseEventSource: source, mouseType: .rightMouseDown, mouseCursorPosition: point, mouseButton: .right) {
            down.setIntegerValueField(.mouseEventClickState, value: 1)
            down.flags = flags
            down.post(tap: .cghidEventTap)
        }
        usleep(12_000)
        if let up = CGEvent(mouseEventSource: source, mouseType: .rightMouseUp, mouseCursorPosition: point, mouseButton: .right) {
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            up.flags = flags
            up.post(tap: .cghidEventTap)
        }
        isRightMouseDown = false
    }

    private func handleWheel(_ cmd: CaptureInputCommand) {
        let source = makeEventSource()
        if let point = resolvePoint(x: cmd.x, y: cmd.y, maxFrameAge: 0.35) {
            if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
                move.post(tap: .cghidEventTap)
            }
        }
        let rawDY = cmd.deltaY ?? 0
        let rawDX = cmd.deltaX ?? 0
        // Browser WheelEvent uses positive deltaY for scrolling down; CGEvent pixel scroll uses negative wheel1 for scrolling down.
        let clampedY = Int32(min(max((-rawDY).rounded(), -1200.0), 1200.0))
        let clampedX = Int32(min(max((-rawDX).rounded(), -1200.0), 1200.0))
        guard clampedY != 0 || clampedX != 0 else { return }

        guard let scroll = CGEvent(
            scrollWheelEvent2Source: source,
            units: .pixel,
            wheelCount: 2,
            wheel1: clampedY,
            wheel2: clampedX,
            wheel3: 0
        ) else { return }
        if let modifiers = cmd.modifiers, !modifiers.isEmpty {
            scroll.flags = KeyCodeMapper.eventFlags(from: modifiers)
        }
        scroll.post(tap: .cghidEventTap)
    }

    // MARK: - Keyboard & Unicode Text Injection

    private func handleKey(_ cmd: CaptureInputCommand, isDown: Bool) {
        let flags = KeyCodeMapper.eventFlags(from: cmd.modifiers)
        if isDown {
            activateTargetApp(raiseWindow: false)
        }

        if let vk = KeyCodeMapper.virtualKeyCode(code: cmd.code, key: cmd.key, explicitKeyCode: cmd.keyCode) {
            postVirtualKey(vk, keyDown: isDown, flags: flags)
            return
        }

        // Fallback for non-ASCII / IME single character delivered via keydown without a standard US key code
        if isDown,
           let key = cmd.key,
           key.count == 1,
           !flags.contains(.maskCommand),
           !flags.contains(.maskControl) {
            injectUnicodeText(key)
        }
    }

    private func handleShortcut(_ cmd: CaptureInputCommand) {
        activateTargetApp(raiseWindow: true)
        guard let vk = KeyCodeMapper.virtualKeyCode(code: cmd.code, key: cmd.key, explicitKeyCode: cmd.keyCode) else {
            CaptureLog.warn("Unmapped shortcut key: code=\(cmd.code ?? "nil") key=\(cmd.key ?? "nil")")
            return
        }
        let flags = KeyCodeMapper.eventFlags(from: cmd.modifiers)
        postKeyTap(vk, flags: flags)
    }

    private func postVirtualKey(_ keyCode: CGKeyCode, keyDown: Bool, flags: CGEventFlags) {
        let source = makeEventSource()
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: keyDown) else {
            return
        }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    private func postKeyTap(_ keyCode: CGKeyCode, flags: CGEventFlags) {
        postVirtualKey(keyCode, keyDown: true, flags: flags)
        usleep(18_000)
        postVirtualKey(keyCode, keyDown: false, flags: flags)
    }

    /// Injects arbitrary Unicode / Chinese IME strings using `CGEvent.keyboardSetUnicodeString`.
    /// Splits into safe UTF-16 chunks (<= 16 code units, preserving surrogate pairs) and maps `\n` to Return.
    private func injectUnicodeText(_ text: String) {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        let source = makeEventSource()

        for (lineIndex, line) in lines.enumerated() {
            if !line.isEmpty {
                let utf16 = Array(line.utf16)
                var offset = 0
                while offset < utf16.count {
                    var end = min(offset + 16, utf16.count)
                    // Avoid splitting a UTF-16 surrogate pair across chunk boundaries
                    if end < utf16.count {
                        let lastUnit = utf16[end - 1]
                        if lastUnit >= 0xD800 && lastUnit <= 0xDBFF {
                            end -= 1
                        }
                    }
                    if end <= offset {
                        end = min(offset + 2, utf16.count)
                    }
                    let chunk = Array(utf16[offset..<end])
                    postUnicodeChunk(chunk, source: source)
                    offset = end
                    if offset < utf16.count {
                        usleep(6_000)
                    }
                }
            }
            if lineIndex + 1 < lines.count {
                postKeyTap(KeyCodeMapper.kVKReturn, flags: [])
                usleep(8_000)
            }
        }
    }

    private func postUnicodeChunk(_ chunk: [UniChar], source: CGEventSource?) {
        guard !chunk.isEmpty else { return }
        if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) {
            down.flags = []
            chunk.withUnsafeBufferPointer { buf in
                if let ptr = buf.baseAddress {
                    down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: ptr)
                }
            }
            down.post(tap: .cghidEventTap)
        }
        usleep(4_000)
        if let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
            up.flags = []
            chunk.withUnsafeBufferPointer { buf in
                if let ptr = buf.baseAddress {
                    up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: ptr)
                }
            }
            up.post(tap: .cghidEventTap)
        }
    }

    // MARK: - iOS Simulator Actions

    private func handleSimulatorAction(_ cmd: CaptureInputCommand, packetWriter: PacketWriter) {
        guard let rawAction = cmd.action?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !rawAction.isEmpty else {
            return
        }

        let target = currentTargetSnapshot(refreshIfOlderThan: 1.0)
        let udid = cmd.simulatorUdid ?? target?.simulatorUdid

        switch rawAction {
        case "home", "home_button":
            activateTargetApp(raiseWindow: true)
            postKeyTap(KeyCodeMapper.kVKANSI_H, flags: [.maskCommand, .maskShift])

        case "shake":
            activateTargetApp(raiseWindow: true)
            postKeyTap(KeyCodeMapper.kVKANSI_Z, flags: [.maskControl, .maskCommand])

        case "rotate_left":
            activateTargetApp(raiseWindow: true)
            postKeyTap(KeyCodeMapper.kVKLeftArrow, flags: [.maskCommand])

        case "rotate_right":
            activateTargetApp(raiseWindow: true)
            postKeyTap(KeyCodeMapper.kVKRightArrow, flags: [.maskCommand])

        case "lock":
            activateTargetApp(raiseWindow: true)
            postKeyTap(KeyCodeMapper.kVKANSI_L, flags: [.maskCommand])

        case "appearance_dark", "dark":
            guard let udid, !udid.isEmpty else {
                packetWriter.sendError(CaptureErrorPayload(
                    code: "SIMULATOR_UDID_REQUIRED",
                    message: "切换深色外观需要已解析的模拟器 UDID。",
                    recoverable: true
                ))
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = SimctlClient.setAppearance(udid: udid, appearance: "dark")
                if !ok {
                    packetWriter.sendError(CaptureErrorPayload(
                        code: "SIMCTL_ACTION_FAILED",
                        message: "执行 simctl ui appearance dark 失败。",
                        recoverable: true
                    ))
                }
            }

        case "appearance_light", "light":
            guard let udid, !udid.isEmpty else {
                packetWriter.sendError(CaptureErrorPayload(
                    code: "SIMULATOR_UDID_REQUIRED",
                    message: "切换浅色外观需要已解析的模拟器 UDID。",
                    recoverable: true
                ))
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = SimctlClient.setAppearance(udid: udid, appearance: "light")
                if !ok {
                    packetWriter.sendError(CaptureErrorPayload(
                        code: "SIMCTL_ACTION_FAILED",
                        message: "执行 simctl ui appearance light 失败。",
                        recoverable: true
                    ))
                }
            }

        case "open_url":
            guard let udid, !udid.isEmpty else {
                packetWriter.sendError(CaptureErrorPayload(
                    code: "SIMULATOR_UDID_REQUIRED",
                    message: "打开 URL 需要已解析的模拟器 UDID。",
                    recoverable: true
                ))
                return
            }
            guard let urlStr = cmd.url?.trimmingCharacters(in: .whitespacesAndNewlines), !urlStr.isEmpty else {
                packetWriter.sendError(CaptureErrorPayload(
                    code: "INVALID_URL",
                    message: "open_url 缺少 url 参数。",
                    recoverable: true
                ))
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = SimctlClient.openURL(udid: udid, url: urlStr)
                if !ok {
                    packetWriter.sendError(CaptureErrorPayload(
                        code: "SIMCTL_ACTION_FAILED",
                        message: "执行 simctl openurl 失败：\(urlStr)",
                        recoverable: true
                    ))
                }
            }

        default:
            CaptureLog.warn("Unknown sim_action: \(rawAction)")
        }
    }
}
