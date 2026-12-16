// Sources/MomusCapture/CaptureLogging.swift
import Darwin
import Foundation

/// Stderr-only logger for `MomusCapture`.
/// Stdout is strictly reserved for machine-readable output (JSON, PNG bytes, or `MMF1` binary frames).
enum CaptureLog {
    private static let lock = NSLock()

    static func info(_ message: String) {
        writeLine(level: "INFO", message: message)
    }

    static func warn(_ message: String) {
        writeLine(level: "WARN", message: message)
    }

    static func error(_ message: String) {
        writeLine(level: "ERROR", message: message)
    }

    private static func writeLine(level: String, message: String) {
        let line = "[MomusCapture][\(level)] \(message)\n"
        lock.lock()
        defer { lock.unlock() }
        line.withCString { cstr in
            var remaining = strlen(cstr)
            var ptr = UnsafeRawPointer(cstr)
            while remaining > 0 {
                let written = Darwin.write(STDERR_FILENO, ptr, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    break
                }
                remaining -= written
                ptr = ptr.advanced(by: written)
            }
        }
    }
}
