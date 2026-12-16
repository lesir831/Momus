// Sources/MomusManagement/SkillStore.swift
import CryptoKit
import Darwin
import Foundation
import MomusShared

public enum SkillTarget: String, CaseIterable, Codable, Sendable {
    case gemini
    case codex
    case claude
    case agents

    public var name: String {
        switch self {
        case .gemini: return "Gemini / Antigravity"
        case .codex: return "Codex"
        case .claude: return "Claude Code"
        case .agents: return "Agents"
        }
    }

    public var directory: String {
        switch self {
        case .gemini: return ".gemini/config/skills"
        case .codex: return ".codex/skills"
        case .claude: return ".claude/skills"
        case .agents: return ".agents/skills"
        }
    }
}

public enum SkillState: String, Codable, Sendable {
    case absent
    case installed
    case outdated
    case modified

    public var label: String {
        switch self {
        case .absent: return "未安装"
        case .installed: return "已安装"
        case .outdated: return "可更新"
        case .modified: return "需检查"
        }
    }
}

public struct SkillInfo: Codable, Sendable, Equatable {
    public let target: SkillTarget
    public let path: String
    public let state: SkillState
    public let linked: Bool

    public init(target: SkillTarget, path: String, state: SkillState, linked: Bool) {
        self.target = target
        self.path = path
        self.state = state
        self.linked = linked
    }
}

public struct SkillSyncResult: Codable, Sendable, Equatable {
    public let updated: [SkillInfo]
    public let skippedModified: [SkillInfo]
    public let upToDate: [SkillInfo]
    public let absent: [SkillInfo]

    public init(
        updated: [SkillInfo],
        skippedModified: [SkillInfo],
        upToDate: [SkillInfo],
        absent: [SkillInfo]
    ) {
        self.updated = updated
        self.skippedModified = skippedModified
        self.upToDate = upToDate
        self.absent = absent
    }
}

/// Manages installation, SHA-256 receipt verification, safe sync, and uninstall of the
/// `momus-review` coding agent Skill across Gemini/Antigravity, Codex, Claude Code, and Agents.
/// Never overwrites user-modified skill directories or follows untrusted symlinks inside them.
public struct SkillStore: Sendable {
    public static let identifier = MomusConstants.skillIdentifier
    private static let files = ["SKILL.md"]
    private static let receipt = ".momus-checksums.json"

    public let home: URL
    public let source: URL

    public init(home: URL, source: URL) {
        self.home = home
        self.source = source
    }

    public func location(_ target: SkillTarget) -> URL {
        home.appendingPathComponent(target.directory, isDirectory: true)
            .appendingPathComponent(Self.identifier, isDirectory: true)
    }

    private func isLink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    private func hashes(_ root: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        for name in Self.files {
            let file = root.appendingPathComponent(name)
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                throw ManagementError("缺少 Skill 文件 \(name)")
            }
            let data = try Data(contentsOf: file)
            let digest = SHA256.hash(data: data)
            result[name] = digest.map { String(format: "%02x", $0) }.joined()
        }
        return result
    }

    public func info(_ target: SkillTarget) -> SkillInfo {
        let fm = FileManager.default
        let dir = location(target)
        let linked = isLink(dir)

        func make(_ state: SkillState) -> SkillInfo {
            SkillInfo(target: target, path: dir.path, state: state, linked: linked)
        }

        guard fm.fileExists(atPath: dir.path) else {
            return make(linked ? .modified : .absent)
        }

        let managedPaths = Self.files + [Self.receipt]
        guard !managedPaths.contains(where: { isLink(dir.appendingPathComponent($0)) }),
              let existing = try? hashes(dir),
              let shipped = try? hashes(source) else {
            return make(.modified)
        }

        if existing == shipped {
            return make(.installed)
        }

        let receiptData = try? Data(contentsOf: dir.appendingPathComponent(Self.receipt))
        let managed = receiptData.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
        return make(existing == managed ? .outdated : .modified)
    }

    public func listAll() -> [SkillInfo] {
        SkillTarget.allCases.map(info)
    }

    @discardableResult
    public func install(_ target: SkillTarget) throws -> SkillInfo {
        let fm = FileManager.default
        let before = info(target)
        guard before.state != .modified else {
            throw ManagementError("此目录存在自定义修改或链接异常，未覆盖。请先检查 \(before.path)")
        }
        let expected = try hashes(source)
        if before.state == .installed {
            return before
        }

        let dir = location(target).resolvingSymlinksInPath()
        guard dir != source.resolvingSymlinksInPath() else {
            throw ManagementError("目标目录指向内置 Skill 源目录。")
        }

        let receiptURL = dir.appendingPathComponent(Self.receipt)
        let targetFiles = Self.files.map { dir.appendingPathComponent($0) }
        let originals = (targetFiles + [receiptURL]).map { try? Data(contentsOf: $0) }

        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            for (name, dest) in zip(Self.files, targetFiles) {
                let srcFile = source.appendingPathComponent(name)
                try Data(contentsOf: srcFile).write(to: dest, options: .atomic)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let receiptBytes = try encoder.encode(expected)
            try receiptBytes.write(to: receiptURL, options: .atomic)

            let after = info(target)
            guard after.state == .installed else {
                throw ManagementError("未能验证已写入的 Skill 文件。")
            }
            return after
        } catch {
            for (file, old) in zip(targetFiles + [receiptURL], originals) {
                if let old {
                    try? old.write(to: file, options: .atomic)
                } else {
                    try? fm.removeItem(at: file)
                }
            }
            if before.state == .absent {
                removeEmptyDirectories(dir)
            }
            throw error
        }
    }

    public func sync() throws -> SkillSyncResult {
        var updated: [SkillInfo] = []
        var skippedModified: [SkillInfo] = []
        var upToDate: [SkillInfo] = []
        var absent: [SkillInfo] = []

        for target in SkillTarget.allCases {
            let current = info(target)
            switch current.state {
            case .outdated:
                updated.append(try install(target))
            case .modified:
                skippedModified.append(current)
            case .installed:
                upToDate.append(current)
            case .absent:
                absent.append(current)
            }
        }
        return SkillSyncResult(
            updated: updated,
            skippedModified: skippedModified,
            upToDate: upToDate,
            absent: absent
        )
    }

    public func uninstall(_ target: SkillTarget) throws {
        let fm = FileManager.default
        let current = info(target)
        guard current.state != .absent else { return }
        guard current.state != .modified else {
            throw ManagementError("发现自定义或不完整的 Skill 文件，已保留原目录：\(current.path)")
        }
        let dir = location(target)
        if current.linked {
            // Detach only the symlink for this agent without removing the underlying target.
            try fm.removeItem(at: dir)
            return
        }
        for name in Self.files + [Self.receipt] {
            let file = dir.appendingPathComponent(name)
            if fm.fileExists(atPath: file.path) {
                try fm.removeItem(at: file)
            }
        }
        removeEmptyDirectories(dir)
    }

    private func removeEmptyDirectories(_ root: URL) {
        // rmdir refuses non-empty directories, preserving any extra user files.
        _ = rmdir(root.path)
    }
}
