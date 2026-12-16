// Sources/MomusManagement/ServiceManager.swift
import Darwin
import Foundation
import MomusShared

public enum MomusManagementVersion {
    public static let value = MomusConstants.version
}

public struct ManagementError: LocalizedError, Sendable, Equatable {
    public let errorDescription: String?

    public init(_ message: String) {
        self.errorDescription = message
    }
}

public struct ServiceStatus: Codable, Sendable, Equatable {
    public var label: String
    public var plistPath: String
    public var daemonPath: String?
    public var installed: Bool
    public var loaded: Bool

    public init(
        label: String = MomusConstants.launchAgentLabel,
        plistPath: String,
        daemonPath: String?,
        installed: Bool,
        loaded: Bool
    ) {
        self.label = label
        self.plistPath = plistPath
        self.daemonPath = daemonPath
        self.installed = installed
        self.loaded = loaded
    }
}

/// Manages the per-user LaunchAgent (`net.lesir.momus`) using pure Foundation + Darwin.
/// Intentionally avoids AppKit/CoreGraphics/ApplicationServices to keep MomusDaemon ultra-lightweight.
public struct ServiceManager: Sendable {
    public typealias Runner = @Sendable ([String]) throws -> Int32

    public let daemon: URL
    public let plist: URL
    public let template: URL
    private let run: Runner
    private let retryDelaysMicroseconds: [useconds_t]

    public var domain: String { "gui/\(getuid())" }
    public var job: String { domain + "/" + MomusConstants.launchAgentLabel }

    public init(
        home: URL,
        daemon: URL,
        resources: URL,
        retryDelaysMicroseconds: [useconds_t] = [200_000, 500_000, 900_000],
        runner: Runner? = nil
    ) {
        self.daemon = daemon
        self.plist = home.appendingPathComponent("Library/LaunchAgents/" + MomusConstants.launchAgentPlistFileName)
        self.template = resources.appendingPathComponent(MomusConstants.launchAgentPlistFileName)
        self.retryDelaysMicroseconds = retryDelaysMicroseconds
        self.run = runner ?? { args in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            task.arguments = args
            task.standardInput = FileHandle.nullDevice
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus
        }
    }

    public var isLoaded: Bool {
        (try? run(["print", job])) == 0
    }

    public var installedDaemon: String? {
        (try? read(plist)["ProgramArguments"] as? [String])?.first
    }

    public func status() -> ServiceStatus {
        let daemonPath = installedDaemon
        return ServiceStatus(
            label: MomusConstants.launchAgentLabel,
            plistPath: plist.path,
            daemonPath: daemonPath,
            installed: daemonPath != nil,
            loaded: isLoaded
        )
    }

    private func read(_ url: URL) throws -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              dict["Label"] as? String == MomusConstants.launchAgentLabel,
              dict["LimitLoadToSessionType"] as? String == "Aqua",
              let path = (dict["ProgramArguments"] as? [String])?.first,
              URL(fileURLWithPath: path).lastPathComponent == "MomusDaemon" else {
            throw ManagementError("请检查自启动配置 \(url.path)")
        }
        return dict
    }

    public func register() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: plist.path) {
            guard installedDaemon == daemon.path else {
                throw ManagementError("已存在其他服务配置，请先检查 \(plist.path)")
            }
            return
        }
        guard fm.isExecutableFile(atPath: daemon.path) else {
            throw ManagementError("找不到 Momus 后台服务程序（\(daemon.path)），请先构建或重新安装。")
        }
        var dict = try read(template)
        dict["ProgramArguments"] = [daemon.path]
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        try fm.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: plist, options: .atomic)
    }

    public func start() throws {
        let fm = FileManager.default
        guard let path = installedDaemon, fm.isExecutableFile(atPath: path) else {
            throw ManagementError("尚未安装有效的自启动服务，请运行 momus install 或 momus service install。")
        }
        if isLoaded {
            guard try run(["kickstart", job]) == 0 else {
                throw ManagementError("唤起 Momus 后台服务失败，请检查登录项设置。")
            }
            return
        }
        var status = try run(["bootstrap", domain, plist.path])
        for delay in retryDelaysMicroseconds where status == 5 || status == 37 {
            if delay > 0 {
                usleep(delay)
            }
            status = try run(["bootstrap", domain, plist.path])
        }
        guard status == 0 || isLoaded else {
            throw ManagementError("启动失败（launchctl \(status)）。请检查当前 Mac 登录会话和系统设置中的后台运行权限。")
        }
    }

    public func stop(prepare: () throws -> Void = {}) throws {
        guard isLoaded else { return }
        guard installedDaemon != nil else {
            throw ManagementError("已加载服务的配置异常，请检查 \(plist.path)")
        }
        try prepare()
        guard try run(["bootout", job]) == 0 else {
            throw ManagementError("无法停止 Momus 后台服务。")
        }
    }

    public func restart(prepare: () throws -> Void = {}) throws {
        let fm = FileManager.default
        guard let path = installedDaemon, fm.isExecutableFile(atPath: path) else {
            throw ManagementError("尚未安装有效的自启动服务，请先运行 momus service install。")
        }
        if isLoaded {
            try stop(prepare: prepare)
        }
        try start()
    }

    public func restartSelf(prepare: () throws -> Void = {}) throws {
        let fm = FileManager.default
        guard let path = installedDaemon, fm.isExecutableFile(atPath: path) else {
            throw ManagementError("尚未安装有效的自启动服务，请先启用登录自启。")
        }
        try prepare()
        if isLoaded {
            guard try run(["kickstart", "-k", job]) == 0 else {
                throw ManagementError("重启 Momus 后台服务失败，请检查系统登录项设置。")
            }
            return
        }
        try start()
    }

    public func unregister(prepare: () throws -> Void = {}) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: plist.path) {
            _ = try read(plist)
        }
        try stop(prepare: prepare)
        if installedDaemon != nil {
            try fm.removeItem(at: plist)
        }
    }
}
