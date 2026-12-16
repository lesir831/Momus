// Sources/MomusManagement/Doctor.swift
import Foundation
import MomusShared

public enum PermissionGrantState: String, Codable, Sendable {
    case granted
    case denied
    case unavailable
    case unknown

    public var label: String {
        switch self {
        case .granted: return "已授权"
        case .denied: return "未授权"
        case .unavailable: return "不可用"
        case .unknown: return "未知"
        }
    }
}

public struct TCCPermissionStatus: Codable, Sendable, Equatable {
    public var screenRecording: PermissionGrantState
    public var accessibility: PermissionGrantState
    public var notes: [String]

    public init(
        screenRecording: PermissionGrantState = .unknown,
        accessibility: PermissionGrantState = .unknown,
        notes: [String] = []
    ) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.notes = notes
    }

    public var liveControlReady: Bool {
        screenRecording == .granted && accessibility == .granted
    }
}

public struct DoctorReport: Codable, Sendable {
    public var ok: Bool
    public var version: String
    public var bundleId: String
    public var serverUrl: String
    public var dataDirectory: String
    public var daemonOnline: Bool
    public var daemonError: String?
    public var health: HealthResponse?
    public var memoryFootprintMB: Double?
    public var memoryResidentMB: Double?
    public var launchAgent: ServiceStatus
    public var permissions: TCCPermissionStatus
    public var liveControlReady: Bool
    public var skills: [SkillInfo]
    public var recommendations: [String]

    public init(
        ok: Bool,
        version: String = MomusConstants.version,
        bundleId: String = MomusConstants.bundleIdentifier,
        serverUrl: String,
        dataDirectory: String,
        daemonOnline: Bool,
        daemonError: String? = nil,
        health: HealthResponse? = nil,
        memoryFootprintMB: Double? = nil,
        memoryResidentMB: Double? = nil,
        launchAgent: ServiceStatus,
        permissions: TCCPermissionStatus,
        liveControlReady: Bool,
        skills: [SkillInfo],
        recommendations: [String]
    ) {
        self.ok = ok
        self.version = version
        self.bundleId = bundleId
        self.serverUrl = serverUrl
        self.dataDirectory = dataDirectory
        self.daemonOnline = daemonOnline
        self.daemonError = daemonError
        self.health = health
        self.memoryFootprintMB = memoryFootprintMB
        self.memoryResidentMB = memoryResidentMB
        self.launchAgent = launchAgent
        self.permissions = permissions
        self.liveControlReady = liveControlReady
        self.skills = skills
        self.recommendations = recommendations
    }
}

/// Evaluates daemon health, LaunchAgent registration, TCC hints, and Skill state
/// using pure Foundation models (no CoreGraphics/ApplicationServices linked into MomusManagement).
public enum DoctorEvaluator {
    public static func buildReport(
        serverUrl: String,
        dataDirectory: URL,
        health: HealthResponse?,
        daemonError: String?,
        launchAgent: ServiceStatus,
        permissions: TCCPermissionStatus,
        skills: [SkillInfo]
    ) -> DoctorReport {
        let online = health != nil
        let footprintMB = health.map { bytesToMB($0.memory.physicalFootprintBytes) }
        let residentMB = health.map { bytesToMB($0.memory.residentBytes) }

        var recommendations: [String] = []
        if !online {
            if launchAgent.installed {
                recommendations.append("后台服务当前离线，可运行 `momus service start` 启动，或检查 `/tmp/net.lesir.momus.err.log`。")
            } else {
                recommendations.append("后台服务当前离线，可运行 `momus serve` 前台启动，或运行 `scripts/build_bundle.sh && scripts/install_local.sh` 安装开机自启服务。")
            }
        }

        if permissions.screenRecording == .denied {
            recommendations.append("未检测到「屏幕录制」权限：macOS 应用实时画面流需在 系统设置 → 隐私与安全性 → 录屏与系统录音 中勾选 Momus（\(MomusConstants.bundleIdentifier)）。注：iOS 模拟器仍会自动回退至 simctl 画面流。")
        }
        if permissions.accessibility == .denied {
            recommendations.append("未检测到「辅助功能」权限：网页端远程点击/键盘输入操控 macOS 应用与 iOS 模拟器需在 系统设置 → 隐私与安全性 → 辅助功能 中勾选 Momus（\(MomusConstants.bundleIdentifier)）。")
        }

        let outdatedSkills = skills.filter { $0.state == .outdated }
        if !outdatedSkills.isEmpty {
            recommendations.append("发现 \(outdatedSkills.count) 份可更新的 Agent Skill，可运行 `momus skill sync` 更新。")
        }
        let modifiedSkills = skills.filter { $0.state == .modified }
        if !modifiedSkills.isEmpty {
            let names = modifiedSkills.map { $0.target.name }.joined(separator: "、")
            recommendations.append("以下 Agent Skill 目录存在自定义修改（未覆盖）：\(names)。")
        }

        if let h = health,
           h.activeCaptureWorkers == 0,
           h.activeWebPreviews == 0,
           let mb = footprintMB,
           mb > 30.0 {
            recommendations.append(String(format: "当前空闲常驻物理内存偏高（%.1f MB），建议排查或重启后台服务。", mb))
        }

        return DoctorReport(
            ok: online,
            serverUrl: serverUrl,
            dataDirectory: dataDirectory.path,
            daemonOnline: online,
            daemonError: daemonError,
            health: health,
            memoryFootprintMB: footprintMB,
            memoryResidentMB: residentMB,
            launchAgent: launchAgent,
            permissions: permissions,
            liveControlReady: permissions.liveControlReady,
            skills: skills,
            recommendations: recommendations
        )
    }

    private static func bytesToMB(_ bytes: UInt64) -> Double {
        let mb = Double(bytes) / (1024.0 * 1024.0)
        return (mb * 100.0).rounded() / 100.0
    }
}
