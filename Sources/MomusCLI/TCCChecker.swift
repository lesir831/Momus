// Sources/MomusCLI/TCCChecker.swift
import Darwin
import Foundation
import MomusManagement
import MomusShared

/// Dynamically probes macOS Screen Recording and Accessibility TCC status via `dlopen`/`dlsym`.
/// Kept exclusively inside `MomusCLI` (never inside `MomusManagement` or `MomusDaemon`)
/// so the resident daemon never links CoreGraphics or ApplicationServices.
enum TCCChecker {
    private typealias BoolNoArgFunc = @convention(c) () -> Bool

    static func check() -> TCCPermissionStatus {
        let screen = checkScreenRecording()
        let accessibility = checkAccessibility()

        var notes: [String] = []
        let exePath = (Bundle.main.executableURL?.resolvingSymlinksInPath().path)
            ?? CommandLine.arguments.first ?? ""
        if !exePath.contains("/Momus.app/Contents/MacOS/") {
            notes.append("当前 CLI 运行于开发构建路径（非 Momus.app 包内），TCC 结果反映当前终端宿主的授权状态；实际实时画面捕获与操控由 Momus.app（\(MomusConstants.bundleIdentifier)）发起。")
        }
        return TCCPermissionStatus(
            screenRecording: screen,
            accessibility: accessibility,
            notes: notes
        )
    }

    private static func checkScreenRecording() -> PermissionGrantState {
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY) else {
            return .unavailable
        }
        defer { dlclose(handle) }
        guard let sym = dlsym(handle, "CGPreflightScreenCaptureAccess") else {
            return .unavailable
        }
        let fn = unsafeBitCast(sym, to: BoolNoArgFunc.self)
        return fn() ? .granted : .denied
    }

    private static func checkAccessibility() -> PermissionGrantState {
        guard let handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY) else {
            return .unavailable
        }
        defer { dlclose(handle) }
        guard let sym = dlsym(handle, "AXIsProcessTrusted") else {
            return .unavailable
        }
        let fn = unsafeBitCast(sym, to: BoolNoArgFunc.self)
        return fn() ? .granted : .denied
    }
}
