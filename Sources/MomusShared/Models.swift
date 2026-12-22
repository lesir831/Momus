// Sources/MomusShared/Models.swift
import Foundation

// MARK: - Core Enums

public enum TaskStatus: String, Codable, Sendable, CaseIterable {
    case pendingReview = "pending_review"
    case changesRequested = "changes_requested"
    case approved = "approved"
    case archived = "archived"
}

public enum ArtifactKind: String, Codable, Sendable, CaseIterable {
    case iosSimulator = "ios_simulator"
    case macosApp = "macos_app"
    case webSource = "web_source"
    case webUrl = "web_url"
    case image = "image"
    case video = "video"
    case markdown = "markdown"
    case file = "file"
}

public enum ArtifactSource: String, Codable, Sendable {
    case agent = "agent"
    case user = "user" // Displayed in Web UI as 「我上传」
}

public enum FeedbackDecision: String, Codable, Sendable {
    case changesRequested = "changes_requested"
    case approved = "approved"
    case comment = "comment"
}

public enum DeliveryState: String, Codable, Sendable {
    case pending = "pending"
    case deliveredWait = "delivered_wait"
    case deliveredPull = "delivered_pull"
    case dispatchedSession = "dispatched_session"
    case dispatchFailed = "dispatch_failed"
    case manualCopy = "manual_copy"
}

// MARK: - Domain Records

public struct TaskRecord: Codable, Sendable, Identifiable {
    public let id: String
    public var taskName: String
    public var agentName: String
    public var sessionId: String
    public var projectName: String
    public var projectPath: String
    public var status: TaskStatus
    public var currentRound: Int
    public var note: String?
    public var createdAt: String
    public var updatedAt: String
    public var artifactCount: Int?
    public var userUploadCount: Int?
    public var feedbackCount: Int?

    public init(
        id: String,
        taskName: String,
        agentName: String,
        sessionId: String,
        projectName: String,
        projectPath: String,
        status: TaskStatus = .pendingReview,
        currentRound: Int = 1,
        note: String? = nil,
        createdAt: String,
        updatedAt: String,
        artifactCount: Int? = nil,
        userUploadCount: Int? = nil,
        feedbackCount: Int? = nil
    ) {
        self.id = id
        self.taskName = taskName
        self.agentName = agentName
        self.sessionId = sessionId
        self.projectName = projectName
        self.projectPath = projectPath
        self.status = status
        self.currentRound = currentRound
        self.note = note
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.artifactCount = artifactCount
        self.userUploadCount = userUploadCount
        self.feedbackCount = feedbackCount
    }
}

public struct ArtifactMetadata: Codable, Sendable {
    // Live target fields (macos_app / ios_simulator)
    public var appName: String?
    public var bundleId: String?
    public var windowTitle: String?
    public var pid: Int32?
    public var windowId: UInt32?
    public var simulatorUdid: String?
    public var simulatorName: String?
    public var simulatorRuntime: String?

    // Web preview fields (web_source / web_url)
    public var sourceDir: String?
    public var entryFile: String?
    public var startCommand: String?
    public var targetUrl: String?
    public var expectedPort: UInt16?

    // Media / generic fields
    public var width: Int?
    public var height: Int?
    public var durationSeconds: Double?
    public var originalPath: String?

    public init(
        appName: String? = nil,
        bundleId: String? = nil,
        windowTitle: String? = nil,
        pid: Int32? = nil,
        windowId: UInt32? = nil,
        simulatorUdid: String? = nil,
        simulatorName: String? = nil,
        simulatorRuntime: String? = nil,
        sourceDir: String? = nil,
        entryFile: String? = nil,
        startCommand: String? = nil,
        targetUrl: String? = nil,
        expectedPort: UInt16? = nil,
        width: Int? = nil,
        height: Int? = nil,
        durationSeconds: Double? = nil,
        originalPath: String? = nil
    ) {
        self.appName = appName
        self.bundleId = bundleId
        self.windowTitle = windowTitle
        self.pid = pid
        self.windowId = windowId
        self.simulatorUdid = simulatorUdid
        self.simulatorName = simulatorName
        self.simulatorRuntime = simulatorRuntime
        self.sourceDir = sourceDir
        self.entryFile = entryFile
        self.startCommand = startCommand
        self.targetUrl = targetUrl
        self.expectedPort = expectedPort
        self.width = width
        self.height = height
        self.durationSeconds = durationSeconds
        self.originalPath = originalPath
    }
}

public struct ArtifactRecord: Codable, Sendable, Identifiable {
    public let id: String
    public let taskId: String
    public var round: Int
    public var kind: ArtifactKind
    public var source: ArtifactSource
    public var title: String
    public var filename: String?
    public var mimeType: String?
    public var sizeBytes: Int64
    public var storagePath: String?
    public var metadata: ArtifactMetadata
    public var createdAt: String

    public init(
        id: String,
        taskId: String,
        round: Int,
        kind: ArtifactKind,
        source: ArtifactSource,
        title: String,
        filename: String? = nil,
        mimeType: String? = nil,
        sizeBytes: Int64 = 0,
        storagePath: String? = nil,
        metadata: ArtifactMetadata = ArtifactMetadata(),
        createdAt: String
    ) {
        self.id = id
        self.taskId = taskId
        self.round = round
        self.kind = kind
        self.source = source
        self.title = title
        self.filename = filename
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.storagePath = storagePath
        self.metadata = metadata
        self.createdAt = createdAt
    }
}

/// Compact reference to an auxiliary DOM element (used in multi-element selection).
public struct AnnotationElementRef: Codable, Sendable {
    public var displayName: String?
    public var cssSelector: String?
    public var domPath: String?
    public var componentStack: [String]?
    public var sourceFile: String?
    public var sourceLine: Int?

    public init(
        displayName: String? = nil,
        cssSelector: String? = nil,
        domPath: String? = nil,
        componentStack: [String]? = nil,
        sourceFile: String? = nil,
        sourceLine: Int? = nil
    ) {
        self.displayName = displayName
        self.cssSelector = cssSelector
        self.domPath = domPath
        self.componentStack = componentStack
        self.sourceFile = sourceFile
        self.sourceLine = sourceLine
    }
}

/// Structured DOM / component / style target metadata for Web element, text & area annotations.
public struct AnnotationElementTarget: Codable, Sendable {
    public var tagName: String?
    public var displayName: String?
    public var cssSelector: String?
    public var domPath: String?
    public var xpath: String?
    public var idAttr: String?
    public var classes: [String]?
    public var attributes: [String: String]?
    public var textExcerpt: String?
    public var outerHtmlSnippet: String?
    public var componentStack: [String]?
    public var sourceFile: String?
    public var sourceLine: Int?
    public var sourceColumn: Int?
    public var computedStyles: [String: String]?
    public var rectPx: [Double]? // [x, y, width, height] in viewport CSS pixels
    public var pagePath: String?
    public var viewport: String?
    public var containedSelectors: [String]?
    public var relatedTargets: [AnnotationElementRef]?

    public init(
        tagName: String? = nil,
        displayName: String? = nil,
        cssSelector: String? = nil,
        domPath: String? = nil,
        xpath: String? = nil,
        idAttr: String? = nil,
        classes: [String]? = nil,
        attributes: [String: String]? = nil,
        textExcerpt: String? = nil,
        outerHtmlSnippet: String? = nil,
        componentStack: [String]? = nil,
        sourceFile: String? = nil,
        sourceLine: Int? = nil,
        sourceColumn: Int? = nil,
        computedStyles: [String: String]? = nil,
        rectPx: [Double]? = nil,
        pagePath: String? = nil,
        viewport: String? = nil,
        containedSelectors: [String]? = nil,
        relatedTargets: [AnnotationElementRef]? = nil
    ) {
        self.tagName = tagName
        self.displayName = displayName
        self.cssSelector = cssSelector
        self.domPath = domPath
        self.xpath = xpath
        self.idAttr = idAttr
        self.classes = classes
        self.attributes = attributes
        self.textExcerpt = textExcerpt
        self.outerHtmlSnippet = outerHtmlSnippet
        self.componentStack = componentStack
        self.sourceFile = sourceFile
        self.sourceLine = sourceLine
        self.sourceColumn = sourceColumn
        self.computedStyles = computedStyles
        self.rectPx = rectPx
        self.pagePath = pagePath
        self.viewport = viewport
        self.containedSelectors = containedSelectors
        self.relatedTargets = relatedTargets
    }
}

/// W3C-inspired text quote, offset, source line range, and suggested-change anchor for Markdown / Code / Text / Web Text / PDF.
public struct AnnotationTextTarget: Codable, Sendable {
    public var quote: String?
    public var prefix: String?
    public var suffix: String?
    public var startOffset: Int?
    public var endOffset: Int?
    public var startLine: Int?
    public var endLine: Int?
    public var headingPath: String?
    public var codeSnippet: String?
    public var suggestedReplacement: String?
    public var filePath: String?
    public var pageNumber: Int?

    public init(
        quote: String? = nil,
        prefix: String? = nil,
        suffix: String? = nil,
        startOffset: Int? = nil,
        endOffset: Int? = nil,
        startLine: Int? = nil,
        endLine: Int? = nil,
        headingPath: String? = nil,
        codeSnippet: String? = nil,
        suggestedReplacement: String? = nil,
        filePath: String? = nil,
        pageNumber: Int? = nil
    ) {
        self.quote = quote
        self.prefix = prefix
        self.suffix = suffix
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.startLine = startLine
        self.endLine = endLine
        self.headingPath = headingPath
        self.codeSnippet = codeSnippet
        self.suggestedReplacement = suggestedReplacement
        self.filePath = filePath
        self.pageNumber = pageNumber
    }
}

/// Timecode / time-range anchor for Video and Audio annotations (Frame.io / Loom style).
public struct AnnotationTimeTarget: Codable, Sendable {
    public var startSeconds: Double
    public var endSeconds: Double?
    public var formatted: String?

    public init(
        startSeconds: Double,
        endSeconds: Double? = nil,
        formatted: String? = nil
    ) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.formatted = formatted
    }
}

public struct AnnotationShape: Codable, Sendable {
    /// Canvas types: "circle", "rect", "arrow", "pen", "pin", "text"
    /// Multi-modal semantic types: "web_element", "web_elements", "web_text", "web_area",
    /// "text_highlight", "code_line", "video_timestamp", "pdf_page"
    public var type: String
    public var color: String
    public var x: Double?
    public var y: Double?
    public var width: Double?
    public var height: Double?
    public var x2: Double?
    public var y2: Double?
    public var points: [[Double]]?
    public var label: String?
    public var index: Int?
    public var category: String? // Optional intent tag: "style", "copy", "layout", "interaction", "bug", "suggestion"
    public var element: AnnotationElementTarget?
    public var textAnchor: AnnotationTextTarget?
    public var timeAnchor: AnnotationTimeTarget?

    public init(
        type: String,
        color: String = "#ef4444",
        x: Double? = nil,
        y: Double? = nil,
        width: Double? = nil,
        height: Double? = nil,
        x2: Double? = nil,
        y2: Double? = nil,
        points: [[Double]]? = nil,
        label: String? = nil,
        index: Int? = nil,
        category: String? = nil,
        element: AnnotationElementTarget? = nil,
        textAnchor: AnnotationTextTarget? = nil,
        timeAnchor: AnnotationTimeTarget? = nil
    ) {
        self.type = type
        self.color = color
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.x2 = x2
        self.y2 = y2
        self.points = points
        self.label = label
        self.index = index
        self.category = category
        self.element = element
        self.textAnchor = textAnchor
        self.timeAnchor = timeAnchor
    }
}

public struct FeedbackRecord: Codable, Sendable, Identifiable {
    public let id: String
    public let taskId: String
    public var round: Int
    public var artifactId: String?
    public var decision: FeedbackDecision
    public var comment: String
    public var annotations: [AnnotationShape]
    public var annotatedImagePath: String?
    public var rawImagePath: String?
    public var attachedArtifactIds: [String]
    public var contextNote: String? // e.g. video timestamp or web route
    public var annotationMode: String? // e.g. "web_dom", "text_highlight", "code_line", "video_timeline", "pdf_page", "image_pin", "screenshot"
    public var deliveryState: DeliveryState
    public var deliveryDetail: String?
    public var createdAt: String

    public init(
        id: String,
        taskId: String,
        round: Int,
        artifactId: String? = nil,
        decision: FeedbackDecision,
        comment: String,
        annotations: [AnnotationShape] = [],
        annotatedImagePath: String? = nil,
        rawImagePath: String? = nil,
        attachedArtifactIds: [String] = [],
        contextNote: String? = nil,
        annotationMode: String? = nil,
        deliveryState: DeliveryState = .pending,
        deliveryDetail: String? = nil,
        createdAt: String
    ) {
        self.id = id
        self.taskId = taskId
        self.round = round
        self.artifactId = artifactId
        self.decision = decision
        self.comment = comment
        self.annotations = annotations
        self.annotatedImagePath = annotatedImagePath
        self.rawImagePath = rawImagePath
        self.attachedArtifactIds = attachedArtifactIds
        self.contextNote = contextNote
        self.annotationMode = annotationMode
        self.deliveryState = deliveryState
        self.deliveryDetail = deliveryDetail
        self.createdAt = createdAt
    }
}

public struct TaskDetailResponse: Codable, Sendable {
    public var task: TaskRecord
    public var artifacts: [ArtifactRecord]
    public var feedback: [FeedbackRecord]
    public var reviewUrl: String?

    public init(task: TaskRecord, artifacts: [ArtifactRecord], feedback: [FeedbackRecord], reviewUrl: String? = nil) {
        self.task = task
        self.artifacts = artifacts
        self.feedback = feedback
        self.reviewUrl = reviewUrl
    }
}

// MARK: - API Request / Response Payloads

public struct CreateTaskRequest: Codable, Sendable {
    public var taskName: String
    public var agentName: String
    public var sessionId: String
    public var projectName: String
    public var projectPath: String
    public var note: String?

    public init(
        taskName: String,
        agentName: String,
        sessionId: String,
        projectName: String,
        projectPath: String,
        note: String? = nil
    ) {
        self.taskName = taskName
        self.agentName = agentName
        self.sessionId = sessionId
        self.projectName = projectName
        self.projectPath = projectPath
        self.note = note
    }
}

public struct NewRoundRequest: Codable, Sendable {
    public var note: String?
    public var sessionId: String?
    public var agentName: String?

    public init(note: String? = nil, sessionId: String? = nil, agentName: String? = nil) {
        self.note = note
        self.sessionId = sessionId
        self.agentName = agentName
    }
}

public struct CreateArtifactRequest: Codable, Sendable {
    public var round: Int?
    public var kind: ArtifactKind
    public var source: ArtifactSource?
    public var title: String
    public var filename: String?
    public var mimeType: String?
    public var localPath: String? // Optional: server copies/references local file path when submitted by local CLI
    public var metadata: ArtifactMetadata?

    public init(
        round: Int? = nil,
        kind: ArtifactKind,
        source: ArtifactSource? = .agent,
        title: String,
        filename: String? = nil,
        mimeType: String? = nil,
        localPath: String? = nil,
        metadata: ArtifactMetadata? = nil
    ) {
        self.round = round
        self.kind = kind
        self.source = source
        self.title = title
        self.filename = filename
        self.mimeType = mimeType
        self.localPath = localPath
        self.metadata = metadata
    }
}

public struct CreateFeedbackRequest: Codable, Sendable {
    public var round: Int?
    public var artifactId: String?
    public var decision: FeedbackDecision
    public var comment: String
    public var annotations: [AnnotationShape]?
    public var annotatedImageBase64: String?
    public var rawImageBase64: String?
    public var attachedArtifactIds: [String]?
    public var contextNote: String?
    public var annotationMode: String?

    public init(
        round: Int? = nil,
        artifactId: String? = nil,
        decision: FeedbackDecision,
        comment: String,
        annotations: [AnnotationShape]? = nil,
        annotatedImageBase64: String? = nil,
        rawImageBase64: String? = nil,
        attachedArtifactIds: [String]? = nil,
        contextNote: String? = nil,
        annotationMode: String? = nil
    ) {
        self.round = round
        self.artifactId = artifactId
        self.decision = decision
        self.comment = comment
        self.annotations = annotations
        self.annotatedImageBase64 = annotatedImageBase64
        self.rawImageBase64 = rawImageBase64
        self.attachedArtifactIds = attachedArtifactIds
        self.contextNote = contextNote
        self.annotationMode = annotationMode
    }
}

public struct FeedbackDeliveryPayload: Codable, Sendable {
    public var task: TaskRecord
    public var feedback: FeedbackRecord
    public var targetArtifact: ArtifactRecord?
    public var userUploads: [ArtifactRecord]
    public var promptSummary: String

    public init(
        task: TaskRecord,
        feedback: FeedbackRecord,
        targetArtifact: ArtifactRecord?,
        userUploads: [ArtifactRecord],
        promptSummary: String
    ) {
        self.task = task
        self.feedback = feedback
        self.targetArtifact = targetArtifact
        self.userUploads = userUploads
        self.promptSummary = promptSummary
    }
}

// MARK: - Live Targets & Capture Worker IPC Protocol

public struct LiveTargetInfo: Codable, Sendable {
    public var kind: ArtifactKind // .iosSimulator or .macosApp
    public var title: String
    public var appName: String
    public var bundleId: String?
    public var pid: Int32?
    public var windowId: UInt32?
    public var width: Int?
    public var height: Int?
    public var simulatorUdid: String?
    public var simulatorName: String?
    public var simulatorRuntime: String?
    public var state: String?

    public init(
        kind: ArtifactKind,
        title: String,
        appName: String,
        bundleId: String? = nil,
        pid: Int32? = nil,
        windowId: UInt32? = nil,
        width: Int? = nil,
        height: Int? = nil,
        simulatorUdid: String? = nil,
        simulatorName: String? = nil,
        simulatorRuntime: String? = nil,
        state: String? = nil
    ) {
        self.kind = kind
        self.title = title
        self.appName = appName
        self.bundleId = bundleId
        self.pid = pid
        self.windowId = windowId
        self.width = width
        self.height = height
        self.simulatorUdid = simulatorUdid
        self.simulatorName = simulatorName
        self.simulatorRuntime = simulatorRuntime
        self.state = state
    }
}

public struct CaptureInputCommand: Codable, Sendable {
    public var type: String // "mousemove", "mousedown", "mouseup", "click", "dblclick", "rightclick", "wheel", "keydown", "keyup", "text", "shortcut", "sim_action", "snapshot", "quality", "retarget"
    public var x: Double?   // Normalized 0..1
    public var y: Double?   // Normalized 0..1
    public var deltaX: Double?
    public var deltaY: Double?
    public var button: String? // "left", "right"
    public var key: String?
    public var code: String?
    public var keyCode: UInt16?
    public var modifiers: [String]? // "meta", "ctrl", "alt", "shift"
    public var text: String?
    public var action: String? // Simulator actions: "home", "shake", "rotate_left", "rotate_right", "appearance_dark", "appearance_light", "lock", "open_url"
    public var url: String?
    public var maxWidth: Int?
    public var fps: Int?
    public var jpegQuality: Double?
    public var requestId: String?
    public var windowId: UInt32?
    public var appName: String?
    public var bundleId: String?
    public var simulatorUdid: String?

    public init(
        type: String,
        x: Double? = nil,
        y: Double? = nil,
        deltaX: Double? = nil,
        deltaY: Double? = nil,
        button: String? = nil,
        key: String? = nil,
        code: String? = nil,
        keyCode: UInt16? = nil,
        modifiers: [String]? = nil,
        text: String? = nil,
        action: String? = nil,
        url: String? = nil,
        maxWidth: Int? = nil,
        fps: Int? = nil,
        jpegQuality: Double? = nil,
        requestId: String? = nil,
        windowId: UInt32? = nil,
        appName: String? = nil,
        bundleId: String? = nil,
        simulatorUdid: String? = nil
    ) {
        self.type = type
        self.x = x
        self.y = y
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.button = button
        self.key = key
        self.code = code
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.text = text
        self.action = action
        self.url = url
        self.maxWidth = maxWidth
        self.fps = fps
        self.jpegQuality = jpegQuality
        self.requestId = requestId
        self.windowId = windowId
        self.appName = appName
        self.bundleId = bundleId
        self.simulatorUdid = simulatorUdid
    }
}

/// Framed binary packet written by `MomusCapture` to stdout and relayed by `MomusServer`:
/// Wire format:
/// [magic: 4 bytes "MMF1"][packetType: UInt8 (1=jpeg_frame, 2=png_snapshot, 3=status_json, 4=error_json)][metaLen: UInt32 BE][payloadLen: UInt32 BE][metaUTF8][payloadBytes]
public enum CapturePacketType: UInt8, Sendable {
    case jpegFrame = 1
    case pngSnapshot = 2
    case statusJson = 3
    case errorJson = 4
}

public struct CaptureFrameMeta: Codable, Sendable {
    public var width: Int
    public var height: Int
    public var seq: UInt64
    public var timestampMs: Int64
    public var windowId: UInt32?
    public var windowTitle: String?
    public var appName: String?
    public var simulatorUdid: String?
    public var captureMode: String? // "sck", "simctl", "cgwindow"
    public var requestId: String?

    public init(
        width: Int,
        height: Int,
        seq: UInt64,
        timestampMs: Int64,
        windowId: UInt32? = nil,
        windowTitle: String? = nil,
        appName: String? = nil,
        simulatorUdid: String? = nil,
        captureMode: String? = nil,
        requestId: String? = nil
    ) {
        self.width = width
        self.height = height
        self.seq = seq
        self.timestampMs = timestampMs
        self.windowId = windowId
        self.windowTitle = windowTitle
        self.appName = appName
        self.simulatorUdid = simulatorUdid
        self.captureMode = captureMode
        self.requestId = requestId
    }
}

// MARK: - System, Config & Telemetry

public struct ProcessMemoryStats: Codable, Sendable {
    public var physicalFootprintBytes: UInt64
    public var residentBytes: UInt64
    public var pid: Int32

    public init(physicalFootprintBytes: UInt64, residentBytes: UInt64, pid: Int32) {
        self.physicalFootprintBytes = physicalFootprintBytes
        self.residentBytes = residentBytes
        self.pid = pid
    }
}

public struct RuntimeState: Codable, Sendable {
    public var pid: Int32
    public var host: String
    public var port: UInt16
    public var localUrl: String
    public var lanUrls: [String]
    public var startedAt: String
    public var version: String

    public init(
        pid: Int32,
        host: String,
        port: UInt16,
        localUrl: String,
        lanUrls: [String],
        startedAt: String,
        version: String = MomusConstants.version
    ) {
        self.pid = pid
        self.host = host
        self.port = port
        self.localUrl = localUrl
        self.lanUrls = lanUrls
        self.startedAt = startedAt
        self.version = version
    }
}

public struct MomusConfig: Codable, Sendable {
    public var host: String
    public var port: UInt16
    public var authToken: String?
    public var captureIdleTimeoutSeconds: Double
    public var webPreviewIdleTimeoutSeconds: Double

    public init(
        host: String = MomusConstants.defaultHost,
        port: UInt16 = MomusConstants.defaultPort,
        authToken: String? = nil,
        captureIdleTimeoutSeconds: Double = MomusConstants.captureIdleTimeoutSeconds,
        webPreviewIdleTimeoutSeconds: Double = MomusConstants.webPreviewIdleTimeoutSeconds
    ) {
        self.host = host
        self.port = port
        self.authToken = authToken
        self.captureIdleTimeoutSeconds = captureIdleTimeoutSeconds
        self.webPreviewIdleTimeoutSeconds = webPreviewIdleTimeoutSeconds
    }
}

public struct HealthResponse: Codable, Sendable {
    public var ok: Bool
    public var version: String
    public var bundleId: String
    public var host: String
    public var port: UInt16
    public var localUrl: String
    public var lanUrls: [String]
    public var memory: ProcessMemoryStats
    public var activeCaptureWorkers: Int
    public var activeWebPreviews: Int
    public var activeSseClients: Int
    public var taskCount: Int

    public init(
        ok: Bool = true,
        version: String = MomusConstants.version,
        bundleId: String = MomusConstants.bundleIdentifier,
        host: String,
        port: UInt16,
        localUrl: String,
        lanUrls: [String],
        memory: ProcessMemoryStats,
        activeCaptureWorkers: Int,
        activeWebPreviews: Int,
        activeSseClients: Int,
        taskCount: Int
    ) {
        self.ok = ok
        self.version = version
        self.bundleId = bundleId
        self.host = host
        self.port = port
        self.localUrl = localUrl
        self.lanUrls = lanUrls
        self.memory = memory
        self.activeCaptureWorkers = activeCaptureWorkers
        self.activeWebPreviews = activeWebPreviews
        self.activeSseClients = activeSseClients
        self.taskCount = taskCount
    }
}

public struct WebPreviewInfo: Codable, Sendable {
    public var artifactId: String
    public var mode: String // "static", "process", "external_url"
    public var state: String // "ready", "starting", "stopped", "error"
    public var previewPath: String
    public var upstreamUrl: String?
    public var recentLogs: [String]
    public var errorMessage: String?

    public init(
        artifactId: String,
        mode: String,
        state: String,
        previewPath: String,
        upstreamUrl: String? = nil,
        recentLogs: [String] = [],
        errorMessage: String? = nil
    ) {
        self.artifactId = artifactId
        self.mode = mode
        self.state = state
        self.previewPath = previewPath
        self.upstreamUrl = upstreamUrl
        self.recentLogs = recentLogs
        self.errorMessage = errorMessage
    }
}

public struct ErrorResponse: Codable, Sendable {
    public var ok: Bool
    public var error: String
    public var code: String

    public init(error: String, code: String = "ERR_BAD_REQUEST") {
        self.ok = false
        self.error = error
        self.code = code
    }
}

public enum ISO8601Clock {
    public static func now() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}
