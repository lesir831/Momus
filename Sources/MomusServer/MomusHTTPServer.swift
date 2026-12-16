// Sources/MomusServer/MomusHTTPServer.swift (stub - implemented by server-engine worker)
import Foundation
import MomusShared
import MomusStorage

public final class MomusHTTPServer: @unchecked Sendable {
    public let options: MomusServerOptions
    public let store: MomusStore
    public private(set) var boundPort: UInt16

    public init(options: MomusServerOptions, store: MomusStore) {
        self.options = options
        self.store = store
        self.boundPort = options.port
    }

    public func start() throws {
        // Implemented by server-engine worker
    }

    public func stop() {
        // Implemented by server-engine worker
    }

    public func runUntilSignal() throws {
        try start()
        dispatchMain()
    }
}
