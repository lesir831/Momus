// Sources/MomusShared/Constants.swift
import Darwin
import Foundation

public enum MomusConstants {
    public static let bundleIdentifier = "net.lesir.momus"
    public static let launchAgentLabel = "net.lesir.momus"
    public static let launchAgentPlistFileName = "net.lesir.momus.plist"
    public static let skillIdentifier = "momus-review"
    public static let appBundleName = "Momus.app"
    public static let version = "0.1.0"
    public static let defaultHost = "0.0.0.0"
    public static let defaultPort: UInt16 = 7890
    public static let maxTaskNameCharacters = 120
    public static let maxTaskNameUTF8Bytes = 256
    public static let maxProjectNameCharacters = 100
    public static let maxSessionIdUTF8Bytes = 256
    public static let streamChunkSize = 64 * 1024 // 64 KB bounded streaming chunk
    public static let maxUploadSizeBytes: Int64 = 1024 * 1024 * 1024 // 1 GB streamed to disk
    public static let captureIdleTimeoutSeconds: TimeInterval = 5.0
    public static let webPreviewIdleTimeoutSeconds: TimeInterval = 180.0

    public static func defaultDataDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let override = environment["MOMUS_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        return homeDirectory
            .appendingPathComponent("Library/Application Support/Momus", isDirectory: true)
    }

    public static func databaseURL(dataDirectory: URL) -> URL {
        dataDirectory.appendingPathComponent("momus.db", isDirectory: false)
    }

    public static func blobsDirectory(dataDirectory: URL) -> URL {
        dataDirectory.appendingPathComponent("blobs", isDirectory: true)
    }

    public static func runtimeStateURL(dataDirectory: URL) -> URL {
        dataDirectory.appendingPathComponent("runtime.json", isDirectory: false)
    }

    public static func configURL(dataDirectory: URL) -> URL {
        dataDirectory.appendingPathComponent("config.json", isDirectory: false)
    }

    public static func mimeType(forPath path: String) -> String {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        switch ext {
        // Images
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "bmp": return "image/bmp"
        case "ico": return "image/x-icon"
        case "heic": return "image/heic"
        case "avif": return "image/avif"
        // Videos
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "ogv": return "video/ogg"
        case "mkv": return "video/x-matroska"
        // Audio
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "m4a": return "audio/mp4"
        case "ogg": return "audio/ogg"
        // Markdown & Text & Web
        case "md", "markdown", "mdx": return "text/markdown; charset=utf-8"
        case "html", "htm": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs", "cjs": return "application/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "webmanifest": return "application/manifest+json; charset=utf-8"
        case "xml": return "application/xml; charset=utf-8"
        case "txt", "log", "csv", "yaml", "yml", "toml", "ini", "sh", "swift", "ts", "tsx", "jsx", "py", "rs", "go", "c", "h", "m":
            return "text/plain; charset=utf-8"
        // Documents & Archives
        case "pdf": return "application/pdf"
        case "zip": return "application/zip"
        case "gz", "tgz": return "application/gzip"
        case "tar": return "application/x-tar"
        case "dmg": return "application/x-apple-diskimage"
        case "ipa", "apk": return "application/octet-stream"
        case "wasm": return "application/wasm"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "ttf": return "font/ttf"
        default: return "application/octet-stream"
        }
    }

    public static func inferArtifactKind(forPath path: String, mimeType: String? = nil) -> ArtifactKind {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        let mime = (mimeType ?? Self.mimeType(forPath: path)).lowercased()
        if ["png", "jpg", "jpeg", "gif", "webp", "svg", "bmp", "avif", "ico"].contains(ext) || mime.hasPrefix("image/") {
            return .image
        }
        if ["mp4", "m4v", "mov", "webm", "ogv"].contains(ext) || mime.hasPrefix("video/") {
            return .video
        }
        if ["md", "markdown", "mdx"].contains(ext) || mime.hasPrefix("text/markdown") {
            return .markdown
        }
        if ["html", "htm"].contains(ext) {
            return .webSource
        }
        return .file
    }

    /// Reads current process physical footprint & RSS using Mach VM info (zero allocations).
    public static func currentMemoryStats() -> ProcessMemoryStats {
        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let vmStatus = withUnsafeMutablePointer(to: &vmInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &vmCount)
            }
        }
        let physFootprint: UInt64 = (vmStatus == KERN_SUCCESS) ? vmInfo.phys_footprint : 0
        let resident: UInt64 = (vmStatus == KERN_SUCCESS) ? vmInfo.resident_size : 0
        return ProcessMemoryStats(
            physicalFootprintBytes: physFootprint,
            residentBytes: resident,
            pid: getpid()
        )
    }

    public static func releaseIdleMemory() {
        malloc_zone_pressure_relief(nil, 0)
    }
}
