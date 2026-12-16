// Sources/MomusServer/MomusServerOptions.swift
import Foundation
import MomusShared

public struct MomusServerOptions: Sendable {
    public var host: String
    public var port: UInt16
    public var dataDirectory: URL
    public var webDirectory: URL?
    public var captureBinaryURL: URL?
    public var authToken: String?
    public var autoDispatchFeedback: Bool

    public init(
        host: String = MomusConstants.defaultHost,
        port: UInt16 = MomusConstants.defaultPort,
        dataDirectory: URL = MomusConstants.defaultDataDirectory(),
        webDirectory: URL? = nil,
        captureBinaryURL: URL? = nil,
        authToken: String? = nil,
        autoDispatchFeedback: Bool = true
    ) {
        self.host = host
        self.port = port
        self.dataDirectory = dataDirectory
        self.webDirectory = webDirectory
        self.captureBinaryURL = captureBinaryURL
        self.authToken = authToken
        self.autoDispatchFeedback = autoDispatchFeedback
    }
}

public protocol MomusServerRunnerProtocol: AnyObject, Sendable {
    var actualPort: UInt16 { get }
    func start() throws
    func stop()
    func runUntilSignal() throws
}
