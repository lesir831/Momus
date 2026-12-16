// Sources/MomusServer/EventHub.swift
import Darwin
import Foundation
import MomusShared

/// Global SSE hub for `/api/events` and per-task feedback wait channel for `/api/tasks/:taskId/wait`.
final class EventHub: @unchecked Sendable {
    private final class SSEClient: @unchecked Sendable {
        let id: String
        let fd: Int32
        private let writeLock = NSLock()
        private var closed = false
        var disconnectSource: DispatchSourceRead?

        init(fd: Int32) {
            self.id = UUID().uuidString
            self.fd = fd
        }

        func writeRaw(_ data: Data) -> Bool {
            writeLock.lock()
            defer { writeLock.unlock() }
            guard !closed else { return false }
            do {
                try POSIXSocket.writeAll(fd: fd, data: data)
                return true
            } catch {
                closed = true
                return false
            }
        }

        func close() {
            writeLock.lock()
            if closed {
                writeLock.unlock()
                return
            }
            closed = true
            let src = disconnectSource
            disconnectSource = nil
            writeLock.unlock()

            if let src {
                src.cancel()
            } else {
                Darwin.shutdown(fd, SHUT_RDWR)
                Darwin.close(fd)
            }
        }
    }

    final class WaitSubscriber: @unchecked Sendable {
        let id: String
        let taskId: String
        let afterRound: Int?
        private let lock = NSLock()
        private let semaphore = DispatchSemaphore(value: 0)
        private var deliveredPayload: FeedbackDeliveryPayload?
        private var cancelled = false

        init(taskId: String, afterRound: Int?) {
            self.id = UUID().uuidString
            self.taskId = taskId
            self.afterRound = afterRound
        }

        func deliver(_ payload: FeedbackDeliveryPayload) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !cancelled, deliveredPayload == nil else { return false }
            if let afterRound, payload.feedback.round < afterRound {
                return false
            }
            deliveredPayload = payload
            semaphore.signal()
            return true
        }

        func cancel() {
            lock.lock()
            let wasCancelled = cancelled
            cancelled = true
            lock.unlock()
            if !wasCancelled {
                semaphore.signal()
            }
        }

        func wait(intervalSeconds: Double) -> (payload: FeedbackDeliveryPayload?, cancelled: Bool) {
            let result = semaphore.wait(timeout: .now() + intervalSeconds)
            lock.lock()
            defer { lock.unlock() }
            if let payload = deliveredPayload {
                return (payload, false)
            }
            if cancelled {
                return (nil, true)
            }
            if result == .success {
                return (deliveredPayload, cancelled)
            }
            return (nil, false)
        }
    }

    private let lock = NSLock()
    private var sseClients: [String: SSEClient] = [:]
    private var waiters: [String: [String: WaitSubscriber]] = [:]
    private let ioQueue = DispatchQueue(label: "net.lesir.momus.eventhub", qos: .utility)
    private var keepaliveTimer: DispatchSourceTimer?
    private let onIdleChange: (@Sendable () -> Void)?

    init(onIdleChange: (@Sendable () -> Void)? = nil) {
        self.onIdleChange = onIdleChange
        startKeepaliveTimer()
    }

    deinit {
        stopAll()
    }

    var activeSseClientCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sseClients.count
    }

    var activeWaiterCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return waiters.values.reduce(0) { $0 + $1.count }
    }

    func hasActiveWaiter(taskId: String, round: Int? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let taskWaiters = waiters[taskId], !taskWaiters.isEmpty else { return false }
        guard let round else { return true }
        return taskWaiters.values.contains { sub in
            sub.afterRound == nil || round >= sub.afterRound!
        }
    }

    /// Takes ownership of `fd`, sends SSE headers, and registers the client for live broadcasts.
    func attachSSEClient(fd: Int32) {
        POSIXSocket.setTimeouts(fd, readSeconds: 0, writeSeconds: 5)
        let header =
            "HTTP/1.1 200 OK\r\n" +
            "Content-Type: text/event-stream; charset=utf-8\r\n" +
            "Cache-Control: no-cache, no-transform\r\n" +
            "Connection: keep-alive\r\n" +
            "X-Accel-Buffering: no\r\n" +
            "Access-Control-Allow-Origin: *\r\n\r\n" +
            ": connected\n\n"
        do {
            try POSIXSocket.writeAll(fd: fd, string: header)
        } catch {
            Darwin.close(fd)
            return
        }

        let client = SSEClient(fd: fd)
        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        readSource.setEventHandler { [weak self, weak client] in
            guard let self, let client else { return }
            var probe: UInt8 = 0
            let n = Darwin.recv(client.fd, &probe, 1, MSG_PEEK | MSG_DONTWAIT)
            if n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                self.removeSSEClient(id: client.id)
            } else if n > 0 {
                // Drain any unexpected bytes sent by client
                var sink = [UInt8](repeating: 0, count: 256)
                _ = Darwin.recv(client.fd, &sink, sink.count, MSG_DONTWAIT)
            }
        }
        readSource.setCancelHandler {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        client.disconnectSource = readSource

        lock.lock()
        sseClients[client.id] = client
        lock.unlock()

        readSource.resume()
    }

    private func removeSSEClient(id: String) {
        lock.lock()
        let client = sseClients.removeValue(forKey: id)
        let nowEmpty = sseClients.isEmpty
        lock.unlock()
        client?.close()
        if nowEmpty {
            onIdleChange?()
        }
    }

    func broadcast<T: Encodable>(event: String, payload: T) {
        guard let jsonData = try? JSONEncoder().encode(payload) else { return }
        let jsonString = String(decoding: jsonData, as: UTF8.self)
        let frame = Data("event: \(event)\ndata: \(jsonString)\n\n".utf8)

        lock.lock()
        let targets = Array(sseClients.values)
        lock.unlock()
        guard !targets.isEmpty else { return }

        ioQueue.async { [weak self] in
            var deadIds: [String] = []
            for client in targets {
                if !client.writeRaw(frame) {
                    deadIds.append(client.id)
                }
            }
            if !deadIds.isEmpty, let self {
                for id in deadIds {
                    self.removeSSEClient(id: id)
                }
            }
        }
    }

    // MARK: - Task Waiters (`/api/tasks/:taskId/wait`)

    func registerWaiter(taskId: String, afterRound: Int?) -> WaitSubscriber {
        let sub = WaitSubscriber(taskId: taskId, afterRound: afterRound)
        lock.lock()
        var map = waiters[taskId] ?? [:]
        map[sub.id] = sub
        waiters[taskId] = map
        lock.unlock()
        return sub
    }

    func unregisterWaiter(_ sub: WaitSubscriber) {
        lock.lock()
        if var map = waiters[sub.taskId] {
            map.removeValue(forKey: sub.id)
            if map.isEmpty {
                waiters.removeValue(forKey: sub.taskId)
            } else {
                waiters[sub.taskId] = map
            }
        }
        lock.unlock()
        sub.cancel()
    }

    /// Delivers feedback to all matching active wait subscribers for `taskId`.
    /// Returns `true` if at least one active waiter accepted delivery.
    func notifyFeedback(taskId: String, payload: FeedbackDeliveryPayload) -> Bool {
        lock.lock()
        let subs = Array(waiters[taskId]?.values ?? [:].values)
        lock.unlock()

        var deliveredCount = 0
        for sub in subs {
            if sub.deliver(payload) {
                deliveredCount += 1
            }
        }
        return deliveredCount > 0
    }

    func stopAll() {
        lock.lock()
        let timer = keepaliveTimer
        keepaliveTimer = nil
        let clients = Array(sseClients.values)
        sseClients.removeAll()
        let allWaiters = waiters.values.flatMap { $0.values }
        waiters.removeAll()
        lock.unlock()

        timer?.cancel()
        for client in clients {
            client.close()
        }
        for sub in allWaiters {
            sub.cancel()
        }
    }

    private func startKeepaliveTimer() {
        let timer = DispatchSource.makeTimerSource(queue: ioQueue)
        timer.schedule(deadline: .now() + 15.0, repeating: 15.0, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let targets = Array(self.sseClients.values)
            self.lock.unlock()
            guard !targets.isEmpty else { return }
            let ping = Data(": keepalive\n\n".utf8)
            var deadIds: [String] = []
            for client in targets {
                if !client.writeRaw(ping) {
                    deadIds.append(client.id)
                }
            }
            for id in deadIds {
                self.removeSSEClient(id: id)
            }
        }
        keepaliveTimer = timer
        timer.resume()
    }
}
