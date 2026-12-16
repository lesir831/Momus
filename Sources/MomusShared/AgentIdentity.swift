// Sources/MomusShared/AgentIdentity.swift
import Darwin
import Foundation

/// Canonical agent identity detection, session ID resolution, project name resolution,
/// and single-line task description validation (aligned with GMS v1.0.1 conventions).
public enum AgentIdentity {
    public static let maxTaskCharacters = MomusConstants.maxTaskNameCharacters

    private static let canonicalByAlias: [String: String] = [
        // Claude Code / Claude
        "claude-code": "Claude Code",
        "claude_code": "Claude Code",
        "claudecode": "Claude Code",
        "claude-cli": "Claude Code",
        "claude": "Claude Code",
        "claude-desktop": "Claude",
        "claude-ai": "Claude",

        // OpenAI Codex
        "codex": "Codex",
        "codex-cli": "Codex",
        "codex_cli": "Codex",
        "codex-cli-rs": "Codex",
        "codex_cli_rs": "Codex",
        "codex-exec": "Codex",
        "codex_exec": "Codex",
        "codex-mcp-client": "Codex",
        "openai-codex": "Codex",

        // Antigravity (agy)
        "agy": "agy",
        "antigravity": "agy",
        "antigravity-cli": "agy",
        "antigravity-agent": "agy",
        "google-antigravity": "agy",

        // Gemini CLI
        "gemini": "Gemini CLI",
        "gemini-cli": "Gemini CLI",
        "gemini_cli": "Gemini CLI",

        // Other popular AI coding & desktop agents
        "cursor": "Cursor",
        "cursor-agent": "Cursor",
        "cursor-cli": "Cursor",
        "cursor-vscode": "Cursor",
        "windsurf": "Windsurf",
        "codeium-windsurf": "Windsurf",
        "opencode": "opencode",
        "open-code": "opencode",
        "cline": "Cline",
        "roo-code": "Cline",
        "roo-cline": "Cline",
        "copilot": "GitHub Copilot",
        "github-copilot": "GitHub Copilot",
        "copilot-cli": "GitHub Copilot",
        "goose": "Goose",
        "goose-cli": "Goose",
        "aider": "Aider",
        "zed": "Zed",
        "vscode": "VS Code",
        "visual-studio-code": "VS Code",
        "openclaw": "OpenClaw",
    ]

    /// Normalizes a raw `--agent` value, environment tag, or historical token into a clean
    /// display name (e.g. `codex/thread-123` -> `Codex`, `claude-code` -> `Claude Code`,
    /// `antigravity` -> `agy`). Returns `nil` for empty, placeholder (`-`), control chars, or PID fallbacks.
    public static func canonicalDisplayName(for raw: String?) -> String? {
        guard let raw else { return nil }
        guard raw.rangeOfCharacter(from: .controlCharacters) == nil,
              raw.rangeOfCharacter(from: .newlines) == nil else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "-", trimmed.utf8.count <= 256 else { return nil }

        if trimmed.contains("（PID ") && trimmed.hasSuffix("）") {
            return nil
        }

        let lowerFull = trimmed.lowercased()
        if let mapped = canonicalByAlias[lowerFull] {
            return mapped
        }

        if let separatorIdx = lowerFull.firstIndex(where: { $0 == "/" || $0 == ":" || $0 == "@" }) {
            let prefix = String(lowerFull[..<separatorIdx]).trimmingCharacters(in: .whitespaces)
            if let mapped = canonicalByAlias[prefix] {
                return mapped
            }
            let normalizedPrefix = prefix.replacingOccurrences(of: " ", with: "-")
            if let mapped = canonicalByAlias[normalizedPrefix] {
                return mapped
            }
        }

        let hyphenated = lowerFull
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: "-")
        if let mapped = canonicalByAlias[hyphenated] {
            return mapped
        }

        return trimmed
    }

    /// Detects the calling agent using explicit overrides, environment fingerprints,
    /// ancestor process inspection, and finally a clean terminal fallback.
    public static func resolveAgent(
        explicit: String?,
        environment: [String: String],
        parentPID: Int32,
        ancestorDescriptions: ((Int32) -> [String])? = nil
    ) -> String {
        if let explicit, let normalized = canonicalDisplayName(for: explicit) {
            return normalized
        }
        if let envAgent = firstNonEmpty(environment["MOMUS_AGENT"], environment["GMS_AGENT"]),
           let normalized = canonicalDisplayName(for: envAgent) {
            return normalized
        }
        let envCandidates = detectAllFromEnvironment(environment)
        if envCandidates.count == 1, let only = envCandidates.first {
            return only
        }
        let ancestors = ancestorDescriptions?(parentPID) ?? collectAncestorProcessHints(startingAt: parentPID)
        if let detectedFromProcess = detectFromAncestors(ancestors) {
            return detectedFromProcess
        }
        if let firstEnv = envCandidates.first {
            return firstEnv
        }
        if environment["SSH_CONNECTION"] != nil || environment["SSH_CLIENT"] != nil || environment["SSH_TTY"] != nil {
            return "SSH 终端"
        }
        return "本地终端"
    }

    /// Resolves the agent's session/conversation/thread identifier for reverse feedback routing.
    /// Priority: explicit `--session-id` -> `MOMUS_SESSION_ID` -> agent-matched environment variables -> any known agent session env var.
    public static func resolveSessionId(
        explicit: String?,
        agentName: String,
        environment: [String: String]
    ) -> String? {
        if let explicit, let valid = normalizeSessionId(explicit) {
            return valid
        }
        if let envOverride = normalizeSessionId(environment["MOMUS_SESSION_ID"]) {
            return envOverride
        }

        let agentSpecificKeys: [String]
        switch agentName {
        case "agy":
            agentSpecificKeys = ["ANTIGRAVITY_CONVERSATION_ID", "ANTIGRAVITY_ROOT_CONVERSATION_ID"]
        case "Claude Code", "Claude":
            agentSpecificKeys = ["CLAUDE_CODE_SESSION_ID", "CLAUDE_SESSION_ID"]
        case "Codex":
            agentSpecificKeys = ["CODEX_THREAD_ID", "CODEX_SESSION_ID"]
        case "Gemini CLI":
            agentSpecificKeys = ["GEMINI_SESSION_ID"]
        case "Cursor":
            agentSpecificKeys = ["CURSOR_SESSION_ID", "CURSOR_TRACE_ID"]
        case "opencode":
            agentSpecificKeys = ["OPENCODE_SESSION_ID"]
        case "Cline":
            agentSpecificKeys = ["CLINE_TASK_ID"]
        case "Goose":
            agentSpecificKeys = ["GOOSE_SESSION_ID"]
        default:
            agentSpecificKeys = []
        }

        for key in agentSpecificKeys {
            if let valid = normalizeSessionId(environment[key]) {
                return valid
            }
        }

        let fallbackKeys = [
            "ANTIGRAVITY_CONVERSATION_ID",
            "CLAUDE_CODE_SESSION_ID",
            "CLAUDE_SESSION_ID",
            "CODEX_THREAD_ID",
            "CODEX_SESSION_ID",
            "GEMINI_SESSION_ID",
            "OPENCODE_SESSION_ID",
            "CLINE_TASK_ID",
            "GOOSE_SESSION_ID",
            "CURSOR_SESSION_ID",
            "CURSOR_TRACE_ID",
        ]
        for key in fallbackKeys {
            if let valid = normalizeSessionId(environment[key]) {
                return valid
            }
        }
        return nil
    }

    public static func normalizeSessionId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        guard raw.rangeOfCharacter(from: .controlCharacters) == nil,
              raw.rangeOfCharacter(from: .newlines) == nil else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != "-",
              trimmed.utf8.count <= MomusConstants.maxSessionIdUTF8Bytes else {
            return nil
        }
        return trimmed
    }

    /// Resolves human-readable project name and canonical project path.
    public static func resolveProject(
        explicitName: String?,
        cwd: String,
        environment: [String: String]
    ) -> (name: String, path: String)? {
        let resolvedPath = URL(fileURLWithPath: cwd).standardizedFileURL.path
        let gitRoot = findGitRepositoryRoot(startingAt: resolvedPath)
        let projectPath = gitRoot ?? resolvedPath

        if let explicitName {
            guard let normalized = normalizeProjectName(explicitName) else { return nil }
            return (normalized, projectPath)
        }
        if let envProject = normalizeProjectName(environment["MOMUS_PROJECT"]) {
            return (envProject, projectPath)
        }
        let inferred = URL(fileURLWithPath: projectPath).lastPathComponent
        guard let normalized = normalizeProjectName(inferred) else { return nil }
        return (normalized, projectPath)
    }

    public static func normalizeProjectName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        guard raw.rangeOfCharacter(from: .controlCharacters) == nil,
              raw.rangeOfCharacter(from: .newlines) == nil else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != "-",
              trimmed != "/",
              trimmed.count <= MomusConstants.maxProjectNameCharacters,
              trimmed.utf8.count <= 256 else {
            return nil
        }
        return trimmed
    }

    /// Walks parent directories looking for `.git` (fast pure filesystem check, no subprocess spawn).
    public static func findGitRepositoryRoot(startingAt path: String) -> String? {
        let fm = FileManager.default
        var current = URL(fileURLWithPath: path).standardizedFileURL
        for _ in 0..<32 {
            let dotGit = current.appendingPathComponent(".git").path
            if fm.fileExists(atPath: dotGit) {
                return current.path
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }

    /// Normalizes and validates a human-readable single-line task description.
    public static func normalizeTaskDescription(_ raw: String?) -> String? {
        guard let raw else { return nil }
        guard raw.rangeOfCharacter(from: .controlCharacters) == nil,
              raw.rangeOfCharacter(from: .newlines) == nil else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != "-",
              trimmed.count <= maxTaskCharacters,
              trimmed.utf8.count <= MomusConstants.maxTaskNameUTF8Bytes else {
            return nil
        }
        return trimmed
    }

    private static func firstNonEmpty(_ values: String?...) -> String? {
        for value in values {
            guard let value else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    public static func detectFromEnvironment(_ env: [String: String]) -> String? {
        detectAllFromEnvironment(env).first
    }

    private static func detectAllFromEnvironment(_ env: [String: String]) -> [String] {
        func hasNonEmpty(_ key: String) -> Bool {
            guard let v = env[key] else { return false }
            return !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        func hasPrefix(_ prefix: String) -> Bool {
            env.keys.contains { $0.hasPrefix(prefix) && hasNonEmpty($0) }
        }

        var matches: [String] = []

        if hasNonEmpty("ANTIGRAVITY_AGENT")
            || hasNonEmpty("ANTIGRAVITY_CONVERSATION_ID")
            || hasNonEmpty("ANTIGRAVITY_CLI_ALIAS")
            || hasNonEmpty("ANTIGRAVITY_LS_VERSION")
            || hasPrefix("ANTIGRAVITY_")
            || hasPrefix("AGY_") {
            matches.append("agy")
        }

        if hasNonEmpty("CLAUDECODE")
            || hasNonEmpty("CLAUDE_CODE_SESSION_ID")
            || hasNonEmpty("CLAUDE_CODE_ENTRYPOINT")
            || hasPrefix("CLAUDE_CODE_") {
            matches.append("Claude Code")
        }

        if hasNonEmpty("CODEX_THREAD_ID")
            || hasNonEmpty("CODEX_SESSION_ID")
            || hasNonEmpty("CODEX_SANDBOX")
            || hasNonEmpty("CODEX_SANDBOX_NETWORK_DISABLED")
            || hasNonEmpty("CODEX_CI")
            || hasNonEmpty("CODEX_MANAGED_BY_NPM")
            || hasNonEmpty("CODEX_INTERNAL_ORIGINATOR_OVERRIDE") {
            matches.append("Codex")
        }

        if hasNonEmpty("GEMINI_CLI")
            || hasNonEmpty("GEMINI_SESSION_ID")
            || hasNonEmpty("GEMINI_CLI_SYSTEM_SETTINGS_PATH") {
            matches.append("Gemini CLI")
        }

        if hasNonEmpty("CURSOR_AGENT")
            || hasNonEmpty("CURSOR_TRACE_ID")
            || hasNonEmpty("CURSOR_CLI") {
            matches.append("Cursor")
        }

        if hasNonEmpty("WINDSURF_AGENT") || hasNonEmpty("CODEIUM_EDITOR_APP_ROOT") {
            matches.append("Windsurf")
        }

        if hasNonEmpty("OPENCODE") || hasNonEmpty("OPENCODE_SESSION_ID") {
            matches.append("opencode")
        }

        if hasNonEmpty("CLINE_TASK_ID") {
            matches.append("Cline")
        }

        if hasNonEmpty("GOOSE_SESSION_ID") || hasNonEmpty("GOOSE_PROVIDER") {
            matches.append("Goose")
        }

        if hasNonEmpty("AIDER_MODEL") {
            matches.append("Aider")
        }

        if hasNonEmpty("COPILOT_CLI") || hasNonEmpty("GH_COPILOT") {
            matches.append("GitHub Copilot")
        }

        return matches
    }

    public static func detectFromAncestors(_ hints: [String]) -> String? {
        for rawHint in hints {
            let hint = rawHint.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hint.isEmpty else { continue }
            let lower = hint.lowercased()
            let base = URL(fileURLWithPath: lower).lastPathComponent

            if base == "agy" || base == "antigravity" || lower.contains("/antigravity.app/") || lower.contains("antigravity-cli") {
                return "agy"
            }
            if base == "claude" || base == "claude-code" || base == "claude.js"
                || lower.contains("/@anthropic-ai/claude-code") || lower.contains("/claude-code/") {
                return "Claude Code"
            }
            if lower.contains("/claude.app/") {
                return "Claude"
            }
            if base == "codex" || base == "codex-cli" || base == "codex.js"
                || lower.contains("/@openai/codex") || lower.contains("/codex/") || lower.contains("/codex.app/") {
                return "Codex"
            }
            if base == "gemini" || base == "gemini-cli" || base == "gemini.js"
                || lower.contains("/@google/gemini-cli") || lower.contains("/gemini-cli/") {
                return "Gemini CLI"
            }
            if base == "cursor-agent" || lower.contains("/cursor.app/") {
                return "Cursor"
            }
            if base == "windsurf" || lower.contains("/windsurf.app/") {
                return "Windsurf"
            }
            if base == "opencode" || lower.contains("/opencode/") {
                return "opencode"
            }
            if base == "goose" {
                return "Goose"
            }
            if base == "aider" {
                return "Aider"
            }
            if base == "openclaw" || lower.contains("/openclaw/") {
                return "OpenClaw"
            }
        }
        return nil
    }

    // MARK: - macOS Process Ancestry Walk

    private static let scriptRuntimeExecutables: Set<String> = [
        "node", "bun", "deno", "python", "python3", "ruby", "electron", "tsx", "npx", "uv",
    ]

    private static func collectAncestorProcessHints(startingAt startPID: Int32) -> [String] {
        var hints: [String] = []
        var pid = startPID
        var visited: Set<Int32> = []
        for _ in 0..<16 {
            guard pid > 1, !visited.contains(pid) else { break }
            visited.insert(pid)

            let execPath = executablePath(for: pid)
            if let execPath, !execPath.isEmpty {
                hints.append(execPath)
            }
            if let args = commandLineTokens(for: pid), !args.isEmpty {
                hints.append(args[0])
                let execBase = execPath.map { URL(fileURLWithPath: $0).lastPathComponent.lowercased() } ?? ""
                if scriptRuntimeExecutables.contains(execBase), args.count > 1 {
                    hints.append(args[1])
                }
            }

            guard let parent = parentPID(of: pid), parent > 1 else { break }
            pid = parent
        }
        return hints
    }

    private static func parentPID(of pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let written = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard written == size else { return nil }
        return Int32(info.pbi_ppid)
    }

    private static func executablePath(for pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func commandLineTokens(for pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        var data = [UInt8](repeating: 0, count: min(size, 16_384))
        var actualSize = data.count
        guard sysctl(&mib, 3, &data, &actualSize, nil, 0) == 0,
              actualSize > MemoryLayout<Int32>.size else {
            return nil
        }

        let argc: Int32 = data.withUnsafeBytes { raw in
            raw.loadUnaligned(as: Int32.self)
        }
        guard argc > 0 else { return nil }

        var cursor = MemoryLayout<Int32>.size
        while cursor < actualSize && data[cursor] != 0 { cursor += 1 }
        while cursor < actualSize && data[cursor] == 0 { cursor += 1 }

        var tokens: [String] = []
        let limit = min(Int(argc), 3)
        for _ in 0..<limit {
            guard cursor < actualSize else { break }
            let start = cursor
            while cursor < actualSize && data[cursor] != 0 { cursor += 1 }
            if cursor > start {
                tokens.append(String(decoding: data[start..<cursor], as: UTF8.self))
            }
            cursor += 1
        }
        return tokens
    }
}
