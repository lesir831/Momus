// Sources/MomusCapture/StdinCommandReader.swift
import Darwin
import Foundation
import MomusShared

/// Reads newline-delimited JSON `CaptureInputCommand` messages from `stdin` on a dedicated background thread.
/// Calls `onEOF` immediately when stdin closes so the ephemeral worker exits cleanly.
final class StdinCommandReader: @unchecked Sendable {
    private let fd: Int32
    private let onCommand: @Sendable (CaptureInputCommand) -> Void
    private let onEOF: @Sendable () -> Void
    private var thread: Thread?

    init(
        fileDescriptor: Int32 = STDIN_FILENO,
        onCommand: @escaping @Sendable (CaptureInputCommand) -> Void,
        onEOF: @escaping @Sendable () -> Void
    ) {
        self.fd = fileDescriptor
        self.onCommand = onCommand
        self.onEOF = onEOF
    }

    func start() {
        let readerThread = Thread { [weak self] in
            self?.runLoop()
        }
        readerThread.name = "net.lesir.momus.capture.stdin"
        readerThread.qualityOfService = .userInteractive
        self.thread = readerThread
        readerThread.start()
    }

    private func runLoop() {
        let decoder = JSONDecoder()
        var lineBuffer = Data()
        var readChunk = [UInt8](repeating: 0, count: 4096)
        let maxLineBytes = 512 * 1024

        while true {
            let n = Darwin.read(fd, &readChunk, readChunk.count)
            if n > 0 {
                var sliceStart = 0
                for i in 0..<n {
                    if readChunk[i] == 0x0A { // '\n'
                        if i > sliceStart {
                            lineBuffer.append(contentsOf: readChunk[sliceStart..<i])
                        }
                        processLine(lineBuffer, decoder: decoder)
                        lineBuffer.removeAll(keepingCapacity: true)
                        sliceStart = i + 1
                    }
                }
                if sliceStart < n {
                    lineBuffer.append(contentsOf: readChunk[sliceStart..<n])
                    if lineBuffer.count > maxLineBytes {
                        CaptureLog.warn("Dropping oversized stdin line (> \(maxLineBytes) bytes)")
                        lineBuffer.removeAll(keepingCapacity: false)
                    }
                }
            } else if n == 0 {
                // Flush trailing non-newline-terminated line if present
                if !lineBuffer.isEmpty {
                    processLine(lineBuffer, decoder: decoder)
                    lineBuffer.removeAll(keepingCapacity: false)
                }
                onEOF()
                break
            } else {
                if errno == EINTR { continue }
                CaptureLog.warn("stdin read ended with errno=\(errno)")
                onEOF()
                break
            }
        }
    }

    private func processLine(_ rawLine: Data, decoder: JSONDecoder) {
        autoreleasepool {
            var line = rawLine
            while line.last == 0x0D || line.last == 0x20 || line.last == 0x09 {
                line.removeLast()
            }
            while line.first == 0x20 || line.first == 0x09 {
                line.removeFirst()
            }
            guard !line.isEmpty else { return }

            do {
                let cmd = try decoder.decode(CaptureInputCommand.self, from: line)
                onCommand(cmd)
            } catch {
                CaptureLog.warn("Ignoring malformed stdin command JSON: \(error)")
            }
        }
    }
}
