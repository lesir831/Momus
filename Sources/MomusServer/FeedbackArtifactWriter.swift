// Sources/MomusServer/FeedbackArtifactWriter.swift
import Foundation
import MomusShared
import MomusStorage

/// Persists structured feedback prompt (`prompt.md`) and JSON (`feedback.json`) snapshots alongside annotated screenshots
/// so coding agents can read them via `momus wait`, `momus feedback`, or pasted prompt paths.
public final class FeedbackArtifactWriter: @unchecked Sendable {
    private let store: MomusStore

    public init(store: MomusStore) {
        self.store = store
    }

    @discardableResult
    public func writeFeedbackFiles(payload: FeedbackDeliveryPayload) -> (promptURL: URL?, jsonURL: URL?) {
        let taskId = payload.task.id
        let feedbackId = payload.feedback.id

        var promptURL: URL?
        var jsonURL: URL?

        if let url = try? store.allocateFeedbackFilePath(taskId: taskId, feedbackId: feedbackId, suffix: "prompt.md") {
            do {
                try Data(payload.promptSummary.utf8).write(to: url, options: .atomic)
                promptURL = url
            } catch {}
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let jsonData = try? encoder.encode(payload) {
            if let perIdUrl = try? store.allocateFeedbackFilePath(taskId: taskId, feedbackId: feedbackId, suffix: "feedback.json") {
                try? jsonData.write(to: perIdUrl, options: .atomic)
                jsonURL = perIdUrl
                let latestUrl = perIdUrl.deletingLastPathComponent().appendingPathComponent("feedback.json", isDirectory: false)
                try? jsonData.write(to: latestUrl, options: .atomic)
            }
        }
        return (promptURL, jsonURL)
    }
}
