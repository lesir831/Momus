// Sources/MomusCapture/TargetDiscovery.swift
import AppKit
import CoreGraphics
import Foundation
import MomusShared

struct DiscoveredWindow: Sendable {
    let windowId: UInt32
    let pid: Int32
    let ownerName: String
    let appName: String
    let bundleId: String?
    let title: String
    let bounds: CGRect
    let isOnScreen: Bool

    var isSimulatorApp: Bool {
        if let bid = bundleId?.lowercased(), bid == "com.apple.iphonesimulator" {
            return true
        }
        let ownerLower = ownerName.lowercased()
        let appLower = appName.lowercased()
        return ownerLower == "simulator" || appLower == "simulator" || appName == "模拟器"
    }
}

struct ResolvedCaptureTarget: Sendable {
    var kind: ArtifactKind
    var windowId: UInt32?
    var pid: Int32?
    var appName: String
    var bundleId: String?
    var windowTitle: String?
    var windowBounds: CGRect?
    var simulatorUdid: String?
    var simulatorName: String?
    var simulatorRuntime: String?
}

enum TargetDiscovery {
    private static let excludedOwnerNames: Set<String> = [
        "window server",
        "windowserver",
        "dock",
        "control center",
        "controlcenter",
        "wallpaper",
        "notification center",
        "notificationcenter",
        "spotlight",
        "systemuiserver",
        "windowmanager",
        "universalcontrol",
        "airplayuiagent",
        "coreservicesuiagent",
        "loginwindow",
        "screensaverengine",
        "textinputmenuagent",
        "axvisualsupportagent",
        "autofill",
        "cursoruiviewservice",
        "osduihelper",
        "siri",
        "screencaptureui",
        "momuscapture",
        "momusdaemon",
    ]

    private static let excludedBundleIds: Set<String> = [
        "com.apple.dock",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.windowmanager",
        "com.apple.wallpaper.agent",
        "com.apple.systemuiserver",
        "com.apple.spotlight",
        "com.apple.loginwindow",
        "com.apple.siri",
        "com.apple.coreservices.uiagent",
        "com.apple.screencaptureui",
        "com.apple.universalcontrol",
    ]

    private static let minimumWindowDimension: CGFloat = 50.0

    // MARK: - Window Enumeration

    static func enumerateWindows(onScreenOnly: Bool = true) -> [DiscoveredWindow] {
        let options: CGWindowListOption = onScreenOnly
            ? [.optionOnScreenOnly, .excludeDesktopElements]
            : [.optionAll, .excludeDesktopElements]

        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let selfPid = getpid()
        var appCache: [Int32: (name: String?, bundleId: String?)] = [:]
        var results: [DiscoveredWindow] = []
        results.reserveCapacity(rawList.count)

        for info in rawList {
            guard let windowIdNum = info[kCGWindowNumber as String] as? NSNumber,
                  let pidNum = info[kCGWindowOwnerPID as String] as? NSNumber else {
                continue
            }

            let pid = pidNum.int32Value
            if pid <= 0 || pid == selfPid { continue }

            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            if layer != 0 { continue }

            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            if alpha <= 0.01 { continue }

            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            if bounds.width < minimumWindowDimension || bounds.height < minimumWindowDimension {
                continue
            }

            let ownerName = (info[kCGWindowOwnerName as String] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let appInfo: (name: String?, bundleId: String?)
            if let cached = appCache[pid] {
                appInfo = cached
            } else {
                let running = NSRunningApplication(processIdentifier: pid)
                let resolved = (running?.localizedName, running?.bundleIdentifier)
                appCache[pid] = resolved
                appInfo = resolved
            }

            let bundleId = appInfo.bundleId
            let appName = (appInfo.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? appInfo.name!.trimmingCharacters(in: .whitespacesAndNewlines)
                : ownerName

            if isSystemOverlay(ownerName: ownerName, appName: appName, bundleId: bundleId) {
                continue
            }

            let title = (info[kCGWindowName as String] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let isOnScreen = (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? onScreenOnly

            results.append(DiscoveredWindow(
                windowId: windowIdNum.uint32Value,
                pid: pid,
                ownerName: ownerName.isEmpty ? appName : ownerName,
                appName: appName.isEmpty ? ownerName : appName,
                bundleId: bundleId,
                title: title,
                bounds: bounds,
                isOnScreen: isOnScreen
            ))
        }

        return results
    }

    static func isSystemOverlay(ownerName: String, appName: String, bundleId: String?) -> Bool {
        let ownerLower = ownerName.lowercased()
        let appLower = appName.lowercased()
        if excludedOwnerNames.contains(ownerLower) || excludedOwnerNames.contains(appLower) {
            return true
        }
        if let bid = bundleId?.lowercased() {
            if excludedBundleIds.contains(bid) || bid.hasPrefix("com.apple.wallpaper") {
                return true
            }
        }
        return false
    }

    /// Fast single-window bounds lookup in Quartz global display coordinates (top-left origin).
    static func currentWindowFrame(windowId: UInt32) -> CGRect? {
        guard let rawList = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowId) as? [[String: Any]],
              let info = rawList.first,
              let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsDict),
              bounds.width > 1, bounds.height > 1 else {
            return nil
        }
        return bounds
    }

    /// Computes Retina backing scale factor for the display containing `rect` via pure CoreGraphics.
    static func displayScaleFactor(for rect: CGRect) -> CGFloat {
        var displayID: CGDirectDisplayID = CGMainDisplayID()
        var matchCount: UInt32 = 0
        if CGGetDisplaysWithRect(rect, 1, &displayID, &matchCount) != .success || matchCount == 0 {
            displayID = CGMainDisplayID()
        }
        guard let mode = CGDisplayCopyDisplayMode(displayID), mode.width > 0 else {
            return 2.0
        }
        let scale = CGFloat(mode.pixelWidth) / CGFloat(mode.width)
        return scale >= 1.0 ? scale : 1.0
    }

    // MARK: - `--list-targets`

    static func listTargets() -> [LiveTargetInfo] {
        let windows = enumerateWindows(onScreenOnly: true)
        let bootedSims = SimctlClient.listBootedDevices()

        let simWindows = windows.filter { $0.isSimulatorApp }
        let appWindows = windows.filter { !$0.isSimulatorApp }

        let (simTargets, matchedSimWindowIds) = buildSimulatorTargets(
            bootedSims: bootedSims,
            simulatorWindows: simWindows
        )

        var targets: [LiveTargetInfo] = simTargets

        // Include any visible Simulator window that wasn't paired with simctl output
        // (e.g., if simctl failed or a device name couldn't be matched).
        for win in simWindows where !matchedSimWindowIds.contains(win.windowId) {
            let displayTitle = win.title.isEmpty ? "Simulator" : win.title
            targets.append(LiveTargetInfo(
                kind: .iosSimulator,
                title: displayTitle,
                appName: "Simulator",
                bundleId: win.bundleId ?? "com.apple.iphonesimulator",
                pid: win.pid,
                windowId: win.windowId,
                width: Int(win.bounds.width.rounded()),
                height: Int(win.bounds.height.rounded()),
                simulatorUdid: nil,
                simulatorName: extractSimulatorName(fromWindowTitle: win.title),
                simulatorRuntime: nil,
                state: "Window"
            ))
        }

        let macTargets: [LiveTargetInfo] = appWindows.map { win in
            let title: String
            if !win.title.isEmpty && win.title.caseInsensitiveCompare(win.appName) != .orderedSame {
                title = "\(win.appName) — \(win.title)"
            } else {
                title = win.appName
            }
            return LiveTargetInfo(
                kind: .macosApp,
                title: title,
                appName: win.appName,
                bundleId: win.bundleId,
                pid: win.pid,
                windowId: win.windowId,
                width: Int(win.bounds.width.rounded()),
                height: Int(win.bounds.height.rounded()),
                state: win.isOnScreen ? "Visible" : "Hidden"
            )
        }

        targets.append(contentsOf: macTargets)
        return targets
    }

    // MARK: - Simulator <-> Window Matching

    static func buildSimulatorTargets(
        bootedSims: [BootedSimulator],
        simulatorWindows: [DiscoveredWindow]
    ) -> (targets: [LiveTargetInfo], matchedWindowIds: Set<UInt32>) {
        var matchedWindowIds: Set<UInt32> = []
        var pairedWindowByUdid: [String: DiscoveredWindow] = [:]

        // Pass 1: exact device name match against window title prefix (e.g. "iPhone 17 Pro – iOS 26.5")
        for sim in bootedSims {
            if let win = matchWindow(for: sim, in: simulatorWindows, excluding: matchedWindowIds, strict: true) {
                pairedWindowByUdid[sim.udid] = win
                matchedWindowIds.insert(win.windowId)
            }
        }

        // Pass 2: looser substring match
        for sim in bootedSims where pairedWindowByUdid[sim.udid] == nil {
            if let win = matchWindow(for: sim, in: simulatorWindows, excluding: matchedWindowIds, strict: false) {
                pairedWindowByUdid[sim.udid] = win
                matchedWindowIds.insert(win.windowId)
            }
        }

        // Pass 3: if exactly 1 unmatched booted sim and 1 unmatched Simulator window remain, pair them
        let unmatchedSims = bootedSims.filter { pairedWindowByUdid[$0.udid] == nil }
        let unmatchedWins = simulatorWindows.filter { !matchedWindowIds.contains($0.windowId) }
        if unmatchedSims.count == 1, unmatchedWins.count == 1 {
            pairedWindowByUdid[unmatchedSims[0].udid] = unmatchedWins[0]
            matchedWindowIds.insert(unmatchedWins[0].windowId)
        }

        let targets: [LiveTargetInfo] = bootedSims.map { sim in
            let win = pairedWindowByUdid[sim.udid]
            let title = "\(sim.name) (\(sim.runtimeDisplayName))"
            return LiveTargetInfo(
                kind: .iosSimulator,
                title: title,
                appName: "Simulator",
                bundleId: win?.bundleId ?? "com.apple.iphonesimulator",
                pid: win?.pid,
                windowId: win?.windowId,
                width: win.map { Int($0.bounds.width.rounded()) },
                height: win.map { Int($0.bounds.height.rounded()) },
                simulatorUdid: sim.udid,
                simulatorName: sim.name,
                simulatorRuntime: sim.runtimeDisplayName,
                state: sim.state
            )
        }

        return (targets, matchedWindowIds)
    }

    private static func matchWindow(
        for sim: BootedSimulator,
        in windows: [DiscoveredWindow],
        excluding usedIds: Set<UInt32>,
        strict: Bool
    ) -> DiscoveredWindow? {
        let simNameLower = sim.name.lowercased()
        let candidates = windows.filter { !usedIds.contains($0.windowId) }
        if strict {
            for win in candidates {
                let extracted = extractSimulatorName(fromWindowTitle: win.title)?.lowercased()
                if extracted == simNameLower || win.title.lowercased() == simNameLower {
                    return win
                }
            }
            return nil
        } else {
            for win in candidates {
                let lowerTitle = win.title.lowercased()
                if !lowerTitle.isEmpty && (lowerTitle.contains(simNameLower) || simNameLower.contains(lowerTitle)) {
                    return win
                }
            }
            return nil
        }
    }

    static func extractSimulatorName(fromWindowTitle title: String) -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for sep in [" – ", " — ", " - "] {
            if let range = trimmed.range(of: sep) {
                let prefix = trimmed[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                if !prefix.isEmpty { return prefix }
            }
        }
        return trimmed
    }

    // MARK: - Target Resolution

    static func resolveTarget(selector: CaptureTargetSelector) -> ResolvedCaptureTarget? {
        switch selector.kind {
        case .iosSimulator:
            return resolveSimulatorTarget(selector: selector)
        default:
            return resolveMacOSAppTarget(selector: selector)
        }
    }

    private static func resolveSimulatorTarget(selector: CaptureTargetSelector) -> ResolvedCaptureTarget? {
        let onScreenWindows = enumerateWindows(onScreenOnly: true).filter { $0.isSimulatorApp }
        let allSimWindows = onScreenWindows.isEmpty
            ? enumerateWindows(onScreenOnly: false).filter { $0.isSimulatorApp }
            : onScreenWindows
        let bootedSims = SimctlClient.listBootedDevices()

        let (_, _) = buildSimulatorTargets(bootedSims: bootedSims, simulatorWindows: allSimWindows)

        // Pick booted simulator matching selector.simulatorUdid (UDID, name, or "booted")
        var selectedSim: BootedSimulator?
        if let rawQuery = selector.simulatorUdid?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawQuery.isEmpty,
           rawQuery.lowercased() != "booted",
           rawQuery.lowercased() != "default" {
            let lower = rawQuery.lowercased()
            selectedSim = bootedSims.first(where: { $0.udid.lowercased() == lower })
                ?? bootedSims.first(where: { $0.name.lowercased() == lower })
                ?? bootedSims.first(where: { $0.name.lowercased().contains(lower) })
        } else if let titleHint = selector.windowTitle?.lowercased() {
            selectedSim = bootedSims.first(where: { titleHint.contains($0.name.lowercased()) || $0.name.lowercased().contains(titleHint) })
                ?? bootedSims.first
        } else {
            // Prefer a booted simulator that currently has a visible Simulator window
            selectedSim = bootedSims.first(where: { sim in
                matchWindow(for: sim, in: onScreenWindows, excluding: [], strict: true) != nil
                    || matchWindow(for: sim, in: onScreenWindows, excluding: [], strict: false) != nil
            }) ?? bootedSims.first
        }

        // Match Simulator window
        var matchedWin: DiscoveredWindow?
        if let wid = selector.windowId {
            matchedWin = allSimWindows.first(where: { $0.windowId == wid })
        }
        if matchedWin == nil, let sim = selectedSim {
            matchedWin = matchWindow(for: sim, in: allSimWindows, excluding: [], strict: true)
                ?? matchWindow(for: sim, in: allSimWindows, excluding: [], strict: false)
            if matchedWin == nil && bootedSims.count == 1 && allSimWindows.count == 1 {
                matchedWin = allSimWindows.first
            }
        }
        if matchedWin == nil, let titleQuery = selector.windowTitle?.lowercased() {
            matchedWin = allSimWindows.first(where: { $0.title.lowercased().contains(titleQuery) })
        }
        if matchedWin == nil && selectedSim == nil {
            matchedWin = allSimWindows.max(by: { ($0.bounds.width * $0.bounds.height) < ($1.bounds.width * $1.bounds.height) })
        }

        // Allow passing an explicit UDID even if simctl list timed out
        let explicitUdid: String?
        if let raw = selector.simulatorUdid,
           UUID(uuidString: raw) != nil {
            explicitUdid = raw.uppercased()
        } else {
            explicitUdid = nil
        }

        let resolvedUdid = selectedSim?.udid ?? explicitUdid
        guard resolvedUdid != nil || matchedWin != nil else {
            return nil
        }

        return ResolvedCaptureTarget(
            kind: .iosSimulator,
            windowId: matchedWin?.windowId,
            pid: matchedWin?.pid,
            appName: "Simulator",
            bundleId: matchedWin?.bundleId ?? "com.apple.iphonesimulator",
            windowTitle: matchedWin?.title ?? selectedSim.map { "\($0.name) (\($0.runtimeDisplayName))" },
            windowBounds: matchedWin?.bounds,
            simulatorUdid: resolvedUdid,
            simulatorName: selectedSim?.name ?? matchedWin.flatMap { extractSimulatorName(fromWindowTitle: $0.title) },
            simulatorRuntime: selectedSim?.runtimeDisplayName
        )
    }

    private static func resolveMacOSAppTarget(selector: CaptureTargetSelector) -> ResolvedCaptureTarget? {
        let onScreen = enumerateWindows(onScreenOnly: true)
        if let found = matchMacOSWindow(in: onScreen, selector: selector) {
            return makeResolvedMacOSTarget(found)
        }
        let all = enumerateWindows(onScreenOnly: false)
        if let found = matchMacOSWindow(in: all, selector: selector) {
            return makeResolvedMacOSTarget(found)
        }
        return nil
    }

    private static func makeResolvedMacOSTarget(_ win: DiscoveredWindow) -> ResolvedCaptureTarget {
        ResolvedCaptureTarget(
            kind: .macosApp,
            windowId: win.windowId,
            pid: win.pid,
            appName: win.appName,
            bundleId: win.bundleId,
            windowTitle: win.title.isEmpty ? win.appName : win.title,
            windowBounds: win.bounds,
            simulatorUdid: nil,
            simulatorName: nil,
            simulatorRuntime: nil
        )
    }

    private static func matchMacOSWindow(
        in windows: [DiscoveredWindow],
        selector: CaptureTargetSelector
    ) -> DiscoveredWindow? {
        // 1. Exact windowId takes highest priority
        if let wid = selector.windowId {
            if let exact = windows.first(where: { $0.windowId == wid }) {
                return exact
            }
            // If ONLY windowId was passed and it's gone, do not fall back to a random app
            if selector.pid == nil && selector.bundleId == nil && selector.appName == nil && selector.windowTitle == nil {
                return nil
            }
        }

        var candidates = windows

        if let pid = selector.pid {
            let pidMatches = candidates.filter { $0.pid == pid }
            if !pidMatches.isEmpty {
                candidates = pidMatches
            } else if selector.bundleId == nil && selector.appName == nil && selector.windowTitle == nil {
                return nil
            }
        }

        if let bundleId = selector.bundleId?.lowercased() {
            let exact = candidates.filter { $0.bundleId?.lowercased() == bundleId }
            if !exact.isEmpty {
                candidates = exact
            } else {
                let partial = candidates.filter { $0.bundleId?.lowercased().contains(bundleId) == true }
                guard !partial.isEmpty else { return nil }
                candidates = partial
            }
        }

        if let appName = selector.appName?.lowercased() {
            let exact = candidates.filter {
                $0.appName.lowercased() == appName
                    || $0.ownerName.lowercased() == appName
                    || $0.bundleId?.lowercased() == appName
            }
            if !exact.isEmpty {
                candidates = exact
            } else {
                let partial = candidates.filter {
                    $0.appName.lowercased().contains(appName)
                        || $0.ownerName.lowercased().contains(appName)
                        || $0.bundleId?.lowercased().contains(appName) == true
                }
                guard !partial.isEmpty else { return nil }
                candidates = partial
            }
        }

        if let title = selector.windowTitle?.lowercased() {
            let exact = candidates.filter { $0.title.lowercased() == title }
            if !exact.isEmpty {
                candidates = exact
            } else {
                let partial = candidates.filter { $0.title.lowercased().contains(title) }
                if !partial.isEmpty {
                    candidates = partial
                } else if selector.appName == nil && selector.bundleId == nil && selector.pid == nil {
                    return nil
                }
            }
        }

        // Guard against matching an arbitrary window when no filter was provided
        if selector.windowId == nil && selector.pid == nil && selector.bundleId == nil
            && selector.appName == nil && selector.windowTitle == nil {
            return nil
        }

        // Prefer on-screen windows, then largest window area
        return candidates.max { lhs, rhs in
            if lhs.isOnScreen != rhs.isOnScreen {
                return !lhs.isOnScreen && rhs.isOnScreen
            }
            let lhsArea = lhs.bounds.width * lhs.bounds.height
            let rhsArea = rhs.bounds.width * rhs.bounds.height
            return lhsArea < rhsArea
        }
    }
}
