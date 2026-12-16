// Sources/MomusServer/HTTPCodec.swift
import Darwin
import Foundation
import MomusShared

struct HTTPRequestHead: Sendable {
    let method: String
    let rawTarget: String
    let rawPath: String
    let path: String
    let queryString: String
    let queryItems: [String: String]
    let httpVersion: String
    let headers: [String: String]
    let rawHeaders: [(String, String)]
    let cookies: [String: String]
    let contentLength: Int64?
    let isChunked: Bool

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    var isWebSocketUpgrade: Bool {
        guard let upgrade = header("upgrade")?.lowercased(), upgrade == "websocket" else {
            return false
        }
        guard let conn = header("connection")?.lowercased(), conn.contains("upgrade") else {
            return false
        }
        return true
    }

    static func parse(from block: Data) throws -> HTTPRequestHead {
        let text = String(decoding: block, as: UTF8.self)
        let lines = text.components(separatedBy: "\n").map { line -> String in
            line.hasSuffix("\r") ? String(line.dropLast()) : line
        }
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            throw SocketError.malformedHTTP("Empty request line")
        }
        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2 else {
            throw SocketError.malformedHTTP("Invalid request line: \(requestLine)")
        }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let httpVersion = parts.count >= 3 ? String(parts[2]) : "HTTP/1.1"

        let rawPath: String
        let queryString: String
        if let qIdx = rawTarget.firstIndex(of: "?") {
            rawPath = String(rawTarget[..<qIdx])
            queryString = String(rawTarget[rawTarget.index(after: qIdx)...])
        } else {
            rawPath = rawTarget
            queryString = ""
        }

        let decodedPath = rawPath.removingPercentEncoding ?? rawPath
        let queryItems = parseQueryString(queryString)

        var headers: [String: String] = [:]
        var rawHeaders: [(String, String)] = []
        var cookieValues: [String] = []
        for line in lines.dropFirst() {
            guard !line.isEmpty else { continue }
            guard let colonIdx = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            let val = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            let lower = key.lowercased()
            rawHeaders.append((key, val))
            if lower == "cookie" {
                cookieValues.append(val)
                headers[lower] = cookieValues.joined(separator: "; ")
            } else if let existing = headers[lower] {
                headers[lower] = existing + ", " + val
            } else {
                headers[lower] = val
            }
        }

        var cookies: [String: String] = [:]
        for cookieHeader in cookieValues {
            for pair in cookieHeader.split(separator: ";") {
                let trimmed = pair.trimmingCharacters(in: .whitespaces)
                guard let eq = trimmed.firstIndex(of: "=") else { continue }
                let k = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
                let v = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                if !k.isEmpty {
                    cookies[k] = v
                }
            }
        }

        let contentLength = headers["content-length"].flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) }
        let isChunked = headers["transfer-encoding"]?.lowercased().contains("chunked") == true

        return HTTPRequestHead(
            method: method,
            rawTarget: rawTarget,
            rawPath: rawPath,
            path: decodedPath,
            queryString: queryString,
            queryItems: queryItems,
            httpVersion: httpVersion,
            headers: headers,
            rawHeaders: rawHeaders,
            cookies: cookies,
            contentLength: contentLength,
            isChunked: isChunked
        )
    }

    static func parseQueryString(_ query: String) -> [String: String] {
        guard !query.isEmpty else { return [:] }
        var result: [String: String] = [:]
        for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
            if let eq = pair.firstIndex(of: "=") {
                let rawKey = String(pair[..<eq]).replacingOccurrences(of: "+", with: " ")
                let rawVal = String(pair[pair.index(after: eq)...]).replacingOccurrences(of: "+", with: " ")
                let k = rawKey.removingPercentEncoding ?? rawKey
                let v = rawVal.removingPercentEncoding ?? rawVal
                result[k] = v
            } else {
                let rawKey = String(pair).replacingOccurrences(of: "+", with: " ")
                let k = rawKey.removingPercentEncoding ?? rawKey
                result[k] = ""
            }
        }
        return result
    }
}

/// Streams an HTTP request body (Content-Length or Transfer-Encoding: chunked) in bounded <=64 KB slices.
final class HTTPBodyStream {
    private let reader: SocketReader
    private let head: HTTPRequestHead
    private let maxBytes: Int64
    private var totalRead: Int64 = 0
    private var fixedRemaining: Int64
    private var chunkRemaining: Int64 = 0
    private var chunkedFinished: Bool = false
    private var sentContinue: Bool = false

    init(reader: SocketReader, head: HTTPRequestHead, maxBytes: Int64) {
        self.reader = reader
        self.head = head
        self.maxBytes = maxBytes
        self.fixedRemaining = head.contentLength ?? 0
    }

    private func sendContinueIfNeeded() throws {
        guard !sentContinue else { return }
        sentContinue = true
        if head.header("expect")?.lowercased().contains("100-continue") == true {
            try POSIXSocket.writeAll(fd: reader.fd, string: "HTTP/1.1 100 Continue\r\n\r\n")
        }
    }

    /// Reads the next chunk (up to 64 KB). Returns empty Data when body is completely read.
    func nextChunk(maxChunkSize: Int = MomusConstants.streamChunkSize) throws -> Data {
        try sendContinueIfNeeded()

        if head.isChunked {
            if chunkedFinished { return Data() }
            if chunkRemaining == 0 {
                let sizeLine = try reader.readLine(maxBytes: 1024)
                let sizeToken = sizeLine.split(separator: ";", maxSplits: 1).first.map(String.init) ?? sizeLine
                guard let parsed = Int64(sizeToken.trimmingCharacters(in: .whitespaces), radix: 16), parsed >= 0 else {
                    throw SocketError.malformedHTTP("Invalid chunk size: \(sizeLine)")
                }
                if parsed == 0 {
                    // Drain trailer lines until blank line
                    while true {
                        let trailer = try reader.readLine(maxBytes: 8192)
                        if trailer.isEmpty { break }
                    }
                    chunkedFinished = true
                    return Data()
                }
                chunkRemaining = parsed
            }
            let want = Int(min(Int64(maxChunkSize), chunkRemaining))
            let chunk = try reader.readChunk(maxBytes: want)
            if chunk.isEmpty {
                throw SocketError.eof
            }
            chunkRemaining -= Int64(chunk.count)
            totalRead += Int64(chunk.count)
            if totalRead > maxBytes {
                throw SocketError.bodyTooLarge
            }
            if chunkRemaining == 0 {
                // Consume trailing CRLF after chunk payload
                _ = try reader.readLine(maxBytes: 16)
            }
            return chunk
        } else {
            guard fixedRemaining > 0 else { return Data() }
            let want = Int(min(Int64(maxChunkSize), fixedRemaining))
            let chunk = try reader.readChunk(maxBytes: want)
            if chunk.isEmpty {
                throw SocketError.eof
            }
            fixedRemaining -= Int64(chunk.count)
            totalRead += Int64(chunk.count)
            if totalRead > maxBytes {
                throw SocketError.bodyTooLarge
            }
            return chunk
        }
    }

    func readAllToData() throws -> Data {
        var out = Data()
        if !head.isChunked, let cl = head.contentLength, cl > 0 {
            if cl > maxBytes { throw SocketError.bodyTooLarge }
            out.reserveCapacity(Int(min(cl, 4 * 1024 * 1024)))
        }
        while true {
            let chunk = try nextChunk()
            if chunk.isEmpty { break }
            out.append(chunk)
        }
        return out
    }

    func streamAllToFile(fd: Int32) throws -> Int64 {
        var written: Int64 = 0
        while true {
            let chunk = try nextChunk()
            if chunk.isEmpty { break }
            try chunk.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                try POSIXSocket.writeFileAll(fd: fd, pointer: base, count: chunk.count)
            }
            written += Int64(chunk.count)
        }
        return written
    }
}

// MARK: - Streaming Multipart/Form-Data Parser

struct MultipartUploadResult {
    var fields: [String: String]
    var uploadedFileURL: URL?
    var uploadedFilename: String?
    var uploadedContentType: String?
    var uploadedSizeBytes: Int64
}

enum MultipartStreamParser {
    static func extractBoundary(from contentType: String) -> String? {
        for segment in contentType.split(separator: ";") {
            let trimmed = segment.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("boundary=") {
                var val = String(trimmed.dropFirst("boundary=".count)).trimmingCharacters(in: .whitespaces)
                if val.hasPrefix("\"") && val.hasSuffix("\"") && val.count >= 2 {
                    val = String(val.dropFirst().dropLast())
                }
                return val.isEmpty ? nil : val
            }
        }
        return nil
    }

    /// Streams `multipart/form-data` directly from `bodyStream` to disk in 64 KB chunks without buffering the file in RAM.
    static func parse(
        bodyStream: HTTPBodyStream,
        boundary: String,
        openFile: (_ filename: String, _ contentType: String?) throws -> (url: URL, fd: Int32)
    ) throws -> MultipartUploadResult {
        let initialDelimiter = Array("--\(boundary)".utf8)
        let partDelimiter = Array("\r\n--\(boundary)".utf8)
        let headerTerminator: [UInt8] = [0x0D, 0x0A, 0x0D, 0x0A]

        var buf: [UInt8] = []
        var eof = false

        func ensureBytes(_ minCount: Int) throws -> Bool {
            while buf.count < minCount && !eof {
                let chunk = try bodyStream.nextChunk()
                if chunk.isEmpty {
                    eof = true
                    break
                }
                buf.append(contentsOf: chunk)
            }
            return buf.count >= minCount
        }

        func findSubsequence(_ needle: [UInt8], in haystack: [UInt8], startingAt start: Int = 0) -> Int? {
            let n = needle.count
            guard n > 0, haystack.count >= start + n else { return nil }
            let lastStart = haystack.count - n
            let firstByte = needle[0]
            var i = start
            while i <= lastStart {
                if haystack[i] == firstByte {
                    var matched = true
                    var j = 1
                    while j < n {
                        if haystack[i + j] != needle[j] {
                            matched = false
                            break
                        }
                        j += 1
                    }
                    if matched { return i }
                }
                i += 1
            }
            return nil
        }

        // 1. Seek to first `--<boundary>`
        while true {
            if let idx = findSubsequence(initialDelimiter, in: buf) {
                buf.removeFirst(idx + initialDelimiter.count)
                break
            }
            // Discard preamble safely while preserving overlap
            if buf.count > initialDelimiter.count {
                buf.removeFirst(buf.count - initialDelimiter.count)
            }
            let chunk = try bodyStream.nextChunk()
            if chunk.isEmpty {
                throw SocketError.malformedHTTP("Multipart boundary not found")
            }
            buf.append(contentsOf: chunk)
        }

        var fields: [String: String] = [:]
        var uploadedFileURL: URL?
        var uploadedFilename: String?
        var uploadedContentType: String?
        var uploadedSizeBytes: Int64 = 0

        while true {
            // Check boundary terminator: `--` means end, `\r\n` means next part
            guard try ensureBytes(2) else { break }
            if buf[0] == 0x2D && buf[1] == 0x2D {
                // Closing `--<boundary>--`
                break
            }
            if buf[0] == 0x0D && buf[1] == 0x0A {
                buf.removeFirst(2)
            } else if buf[0] == 0x0A {
                buf.removeFirst(1)
            }

            // 2. Read part headers up to `\r\n\r\n`
            var headerBlock: [UInt8]?
            while headerBlock == nil {
                if let idx = findSubsequence(headerTerminator, in: buf) {
                    headerBlock = Array(buf[0..<idx])
                    buf.removeFirst(idx + 4)
                    break
                }
                if buf.count > 32_768 {
                    throw SocketError.headerTooLarge
                }
                let chunk = try bodyStream.nextChunk()
                if chunk.isEmpty {
                    throw SocketError.malformedHTTP("Incomplete multipart headers")
                }
                buf.append(contentsOf: chunk)
            }

            let partHeadersText = String(decoding: headerBlock ?? [], as: UTF8.self)
            var disposition = ""
            var partContentType: String?
            for line in partHeadersText.components(separatedBy: "\r\n") {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let k = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let v = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                if k == "content-disposition" {
                    disposition = v
                } else if k == "content-type" {
                    partContentType = v
                }
            }

            let fieldName = extractDispositionParam("name", from: disposition) ?? ""
            let partFilename = extractDispositionParam("filename*", from: disposition).flatMap(decodeRFC5987)
                ?? extractDispositionParam("filename", from: disposition)

            let isFilePart = (partFilename != nil) || (uploadedFileURL == nil && (fieldName == "file" || fieldName == "upload" || fieldName == "attachment"))

            if isFilePart && uploadedFileURL == nil {
                let effectiveName = (partFilename?.isEmpty == false ? partFilename! : "upload.bin")
                let opened = try openFile(effectiveName, partContentType)
                let fileFd = opened.fd
                uploadedFileURL = opened.url
                uploadedFilename = effectiveName
                uploadedContentType = partContentType
                defer { Darwin.close(fileFd) }

                let keepTail = partDelimiter.count - 1
                while true {
                    if let delimIdx = findSubsequence(partDelimiter, in: buf) {
                        if delimIdx > 0 {
                            try buf.withUnsafeBytes { raw in
                                try POSIXSocket.writeFileAll(fd: fileFd, pointer: raw.baseAddress!, count: delimIdx)
                            }
                            uploadedSizeBytes += Int64(delimIdx)
                        }
                        buf.removeFirst(delimIdx + partDelimiter.count)
                        break
                    }
                    if buf.count > keepTail {
                        let safeCount = buf.count - keepTail
                        try buf.withUnsafeBytes { raw in
                            try POSIXSocket.writeFileAll(fd: fileFd, pointer: raw.baseAddress!, count: safeCount)
                        }
                        uploadedSizeBytes += Int64(safeCount)
                        buf.removeFirst(safeCount)
                    }
                    let chunk = try bodyStream.nextChunk()
                    if chunk.isEmpty {
                        throw SocketError.malformedHTTP("Unexpected EOF inside multipart file part")
                    }
                    buf.append(contentsOf: chunk)
                }
            } else {
                // Text field or extra part (bounded to 64 KB in RAM; extra bytes discarded)
                var valueBytes: [UInt8] = []
                let keepTail = partDelimiter.count - 1
                let maxFieldBytes = 64 * 1024
                while true {
                    if let delimIdx = findSubsequence(partDelimiter, in: buf) {
                        if delimIdx > 0 && valueBytes.count < maxFieldBytes {
                            let take = min(delimIdx, maxFieldBytes - valueBytes.count)
                            valueBytes.append(contentsOf: buf[0..<take])
                        }
                        buf.removeFirst(delimIdx + partDelimiter.count)
                        break
                    }
                    if buf.count > keepTail {
                        let safeCount = buf.count - keepTail
                        if valueBytes.count < maxFieldBytes {
                            let take = min(safeCount, maxFieldBytes - valueBytes.count)
                            valueBytes.append(contentsOf: buf[0..<take])
                        }
                        buf.removeFirst(safeCount)
                    }
                    let chunk = try bodyStream.nextChunk()
                    if chunk.isEmpty {
                        throw SocketError.malformedHTTP("Unexpected EOF inside multipart field")
                    }
                    buf.append(contentsOf: chunk)
                }
                if !fieldName.isEmpty {
                    fields[fieldName] = String(decoding: valueBytes, as: UTF8.self)
                }
            }
        }

        return MultipartUploadResult(
            fields: fields,
            uploadedFileURL: uploadedFileURL,
            uploadedFilename: uploadedFilename,
            uploadedContentType: uploadedContentType,
            uploadedSizeBytes: uploadedSizeBytes
        )
    }

    private static func extractDispositionParam(_ param: String, from disposition: String) -> String? {
        let lowerParam = param.lowercased() + "="
        for segment in disposition.split(separator: ";") {
            let trimmed = segment.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix(lowerParam) {
                var val = String(trimmed.dropFirst(lowerParam.count)).trimmingCharacters(in: .whitespaces)
                if val.hasPrefix("\"") && val.hasSuffix("\"") && val.count >= 2 {
                    val = String(val.dropFirst().dropLast())
                }
                return val
            }
        }
        return nil
    }

    private static func decodeRFC5987(_ raw: String) -> String? {
        // Format: UTF-8''encoded%20name.png
        if let range = raw.range(of: "''") {
            let encoded = String(raw[range.upperBound...])
            return encoded.removingPercentEncoding ?? encoded
        }
        return raw.removingPercentEncoding ?? raw
    }
}

// MARK: - HTTP Range Parsing (RFC 7233)

enum HTTPByteRangeResult {
    case none
    case valid(start: Int64, end: Int64)
    case unsatisfiable
}

enum HTTPByteRangeParser {
    static func parse(header: String?, fileSize: Int64) -> HTTPByteRangeResult {
        guard let header = header?.trimmingCharacters(in: .whitespacesAndNewlines), !header.isEmpty else {
            return .none
        }
        guard header.lowercased().hasPrefix("bytes=") else {
            return .none
        }
        guard fileSize > 0 else {
            return .unsatisfiable
        }
        let spec = String(header.dropFirst("bytes=".count))
            .split(separator: ",", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard let dash = spec.firstIndex(of: "-") else {
            return .unsatisfiable
        }
        let startPart = String(spec[..<dash]).trimmingCharacters(in: .whitespaces)
        let endPart = String(spec[spec.index(after: dash)...]).trimmingCharacters(in: .whitespaces)

        if startPart.isEmpty {
            // Suffix range: bytes=-500
            guard let suffix = Int64(endPart), suffix > 0 else {
                return .unsatisfiable
            }
            let start = max(0, fileSize - suffix)
            return .valid(start: start, end: fileSize - 1)
        }

        guard let start = Int64(startPart), start >= 0 else {
            return .unsatisfiable
        }
        if start >= fileSize {
            return .unsatisfiable
        }
        if endPart.isEmpty {
            return .valid(start: start, end: fileSize - 1)
        }
        guard let requestedEnd = Int64(endPart), requestedEnd >= start else {
            return .unsatisfiable
        }
        let end = min(requestedEnd, fileSize - 1)
        return .valid(start: start, end: end)
    }
}

// MARK: - HTTP Response Writer

enum HTTPStatusText {
    static func reasonPhrase(for code: Int) -> String {
        switch code {
        case 100: return "Continue"
        case 101: return "Switching Protocols"
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 206: return "Partial Content"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 304: return "Not Modified"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 416: return "Range Not Satisfiable"
        case 422: return "Unprocessable Entity"
        case 500: return "Internal Server Error"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        default: return "OK"
        }
    }
}

struct HTTPResponseWriter {
    let fd: Int32

    func sendHeaderBlock(status: Int, headers: [(String, String)]) throws {
        var out = "HTTP/1.1 \(status) \(HTTPStatusText.reasonPhrase(for: status))\r\n"
        for (k, v) in headers {
            out += "\(k): \(v)\r\n"
        }
        out += "\r\n"
        try POSIXSocket.writeAll(fd: fd, string: out)
    }

    func sendBytes(
        _ data: Data,
        status: Int = 200,
        contentType: String = "application/octet-stream",
        extraHeaders: [(String, String)] = [],
        headOnly: Bool = false
    ) throws {
        var headers: [(String, String)] = [
            ("Content-Type", contentType),
            ("Content-Length", "\(data.count)"),
            ("Connection", "close"),
            ("Access-Control-Allow-Origin", "*"),
        ]
        headers.append(contentsOf: extraHeaders)
        try sendHeaderBlock(status: status, headers: headers)
        if !headOnly && !data.isEmpty {
            try POSIXSocket.writeAll(fd: fd, data: data)
        }
    }

    func sendJSON<T: Encodable>(
        _ value: T,
        status: Int = 200,
        extraHeaders: [(String, String)] = []
    ) throws {
        let encoder = JSONEncoder()
        let data = try encoder.encode(value)
        var headers = extraHeaders
        headers.append(("Cache-Control", "no-store"))
        try sendBytes(data, status: status, contentType: "application/json; charset=utf-8", extraHeaders: headers)
    }

    func sendError(_ message: String, status: Int = 400, code: String = "ERR_BAD_REQUEST") throws {
        try sendJSON(ErrorResponse(error: message, code: code), status: status)
    }

    func sendHTML(_ html: String, status: Int = 200, extraHeaders: [(String, String)] = [], headOnly: Bool = false) throws {
        try sendBytes(Data(html.utf8), status: status, contentType: "text/html; charset=utf-8", extraHeaders: extraHeaders, headOnly: headOnly)
    }

    func sendEmpty(status: Int = 204, extraHeaders: [(String, String)] = []) throws {
        var headers: [(String, String)] = [
            ("Content-Length", "0"),
            ("Connection", "close"),
            ("Access-Control-Allow-Origin", "*"),
        ]
        headers.append(contentsOf: extraHeaders)
        try sendHeaderBlock(status: status, headers: headers)
    }

    /// Streams a file from disk in 64 KB chunks with full RFC 7233 `206 Partial Content` Range support.
    func streamFile(
        atPath path: String,
        contentType: String? = nil,
        rangeHeader: String? = nil,
        downloadFilename: String? = nil,
        extraHeaders: [(String, String)] = [],
        headOnly: Bool = false
    ) throws {
        let fileFd = Darwin.open(path, O_RDONLY)
        guard fileFd >= 0 else {
            try sendError("文件不存在或无法读取", status: 404, code: "ERR_NOT_FOUND")
            return
        }
        defer { Darwin.close(fileFd) }

        var st = stat()
        guard Darwin.fstat(fileFd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            try sendError("目标不是普通文件", status: 404, code: "ERR_NOT_FOUND")
            return
        }
        let fileSize = Int64(st.st_size)
        let mime = contentType ?? MomusConstants.mimeType(forPath: path)

        var baseHeaders: [(String, String)] = [
            ("Content-Type", mime),
            ("Accept-Ranges", "bytes"),
            ("Connection", "close"),
            ("Access-Control-Allow-Origin", "*"),
        ]
        if let downloadFilename, !downloadFilename.isEmpty {
            let safeAscii = String(downloadFilename.unicodeScalars.map { scalar -> Character in
                if scalar.isASCII && scalar.value >= 0x20 && scalar.value != 0x22 && scalar.value != 0x5C {
                    return Character(scalar)
                }
                return "_"
            })
            let encoded = downloadFilename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? safeAscii
            baseHeaders.append(("Content-Disposition", "attachment; filename=\"\(safeAscii)\"; filename*=UTF-8''\(encoded)"))
        }
        baseHeaders.append(contentsOf: extraHeaders)

        switch HTTPByteRangeParser.parse(header: rangeHeader, fileSize: fileSize) {
        case .unsatisfiable:
            var headers = baseHeaders
            headers.append(("Content-Range", "bytes */\(fileSize)"))
            headers.append(("Content-Length", "0"))
            try sendHeaderBlock(status: 416, headers: headers)

        case .valid(let start, let end):
            let length = end - start + 1
            var headers = baseHeaders
            headers.append(("Content-Range", "bytes \(start)-\(end)/\(fileSize)"))
            headers.append(("Content-Length", "\(length)"))
            try sendHeaderBlock(status: 206, headers: headers)
            if !headOnly && length > 0 {
                try POSIXSocket.streamFileToSocket(fileFd: fileFd, offset: start, length: length, socketFd: fd)
            }

        case .none:
            var headers = baseHeaders
            headers.append(("Content-Length", "\(fileSize)"))
            try sendHeaderBlock(status: 200, headers: headers)
            if !headOnly && fileSize > 0 {
                try POSIXSocket.streamFileToSocket(fileFd: fileFd, offset: 0, length: fileSize, socketFd: fd)
            }
        }
    }
}
