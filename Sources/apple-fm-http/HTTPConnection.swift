import Darwin
import Foundation

struct HTTPFailure: Error {
    let status: String
    let code: String
    let message: String

    static let badRequest = Self(status: "400 Bad Request", code: "invalid_request", message: "Invalid HTTP request.")
    static let tooLarge = Self(status: "413 Content Too Large", code: "request_too_large", message: "Request exceeds the size limit.")

    var response: HTTPResponse {
        HTTPResponse(status: status, json: ["error": ["code": code, "message": message]])
    }
}

struct HTTPResponse {
    var status = "200 OK"
    let json: [String: Any]

    func send(to socket: Int32) {
        guard let body = try? JSONSerialization.data(withJSONObject: json) else { return }
        var response = Data("""
        HTTP/1.1 \(status)\r
        Content-Type: application/json\r
        Content-Length: \(body.count)\r
        Connection: close\r
        \r

        """.utf8)
        response.append(body)
        response.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.send(socket, base + sent, bytes.count - sent, 0)
                guard count > 0 else { return }
                sent += count
            }
        }
    }
}

struct HTTPRequest {
    let method: Substring
    let path: Substring
    let body: Data

    // One HTTP/1.1 request per connection. T3's JSON fetch uses a fixed-length body.
    init(socket: Int32, authority: String) throws {
        let separator = Data([13, 10, 13, 10])
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        func receive() throws {
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let milliseconds = remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000
            guard milliseconds > 0, waitForInput(socket, milliseconds: Int32(milliseconds)) else {
                throw HTTPFailure(status: "408 Request Timeout", code: "request_timeout", message: "Request took too long to arrive.")
            }
            let count = Darwin.read(socket, &chunk, chunk.count)
            guard count > 0 else { throw HTTPFailure.badRequest }
            buffer.append(contentsOf: chunk.prefix(count))
        }

        while buffer.range(of: separator) == nil {
            guard buffer.count < 8192 else { throw HTTPFailure.tooLarge }
            try receive()
        }
        guard let boundary = buffer.range(of: separator), boundary.lowerBound <= 8192,
              let head = String(data: buffer[..<boundary.lowerBound], encoding: .utf8) else {
            throw HTTPFailure.badRequest
        }
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, requestLine[2] == "HTTP/1.1" else { throw HTTPFailure.badRequest }
        method = requestLine[0]
        path = requestLine[1]

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let field = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard field.count == 2, !field[0].isEmpty else { throw HTTPFailure.badRequest }
            let key = field[0].lowercased()
            guard headers[key] == nil else { throw HTTPFailure.badRequest }
            headers[key] = field[1].trimmingCharacters(in: .whitespaces)
        }
        // Local processes can call this endpoint, but browser origins and non-loopback Host names cannot.
        guard headers["host"] == authority, headers["origin"] == nil else {
            throw HTTPFailure(status: "403 Forbidden", code: "loopback_only", message: "Use the local loopback address from a local HTTP client.")
        }
        guard headers["transfer-encoding"] == nil,
              let length = Int(headers["content-length"] ?? "0"), length >= 0 else {
            throw HTTPFailure.badRequest
        }
        guard length <= 256 * 1024 else { throw HTTPFailure.tooLarge }
        if method == "POST" {
            let mediaType = headers["content-type"]?.split(separator: ";").first?.lowercased()
            guard mediaType == "application/json", length > 0 else { throw HTTPFailure.badRequest }
        } else if length != 0 {
            throw HTTPFailure.badRequest
        }
        let bodyEnd = boundary.upperBound + length
        while buffer.count < bodyEnd { try receive() }
        body = buffer[boundary.upperBound..<bodyEnd]
    }
}

func waitForInput(_ socket: Int32, milliseconds: Int32) -> Bool {
    var descriptor = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
    return poll(&descriptor, 1, milliseconds) > 0 && descriptor.revents & Int16(POLLIN) != 0
}
