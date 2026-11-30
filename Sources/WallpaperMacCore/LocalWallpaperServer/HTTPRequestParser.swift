import Foundation

/// Minimal HTTP/1.1 request parser for the local wallpaper server.
/// Validates the request line, method, and Host header (DNS-rebinding
/// defense) in one place; the server maps `.failure` straight to a status.
public enum HTTPRequestParser {
    /// Hard cap on header bytes so a slow-loris client cannot grow the
    /// buffer without bound. Exceeding it before the terminator is seen is
    /// a 431.
    public static let maxHeaderBytes = 16 * 1024

    public enum ParseResult: Equatable, Sendable {
        /// Fully parsed and validated. `rawPath` is still percent-encoded;
        /// decoding belongs to StaticFileResolver (single point of entry).
        case ok(method: Method, rawPath: String)
        /// Terminal failure with the status the server should answer with.
        case failure(status: Int, reason: String)
        /// Need more bytes before `\r\n\r\n`.
        case incomplete

        var isSuccess: Bool {
            if case .ok = self { return true }
            return false
        }
    }

    public enum Method: Equatable, Sendable {
        case get
        case head
    }

    /// - Parameters:
    ///   - data: bytes received so far (headers only; body is irrelevant for
    ///     GET/HEAD which this server supports).
    ///   - expectedPort: the port this server actually listens on, so the
    ///     Host check binds to our endpoint and rejects rebound hostnames.
    public static func parse(_ data: Data, expectedPort: UInt16) -> ParseResult {
        guard data.count <= maxHeaderBytes else {
            return .failure(status: 431, reason: "Request Header Fields Too Large")
        }
        guard let terminator = findHeaderTerminator(in: data) else {
            return .incomplete
        }
        let head = data.prefix(upTo: terminator)
        guard let text = String(data: head, encoding: .utf8)
            ?? String(data: head, encoding: .isoLatin1) else {
            return .failure(status: 400, reason: "Bad Request")
        }
        // Normalize line endings, then split; last element after the final
        // \r\n is empty and dropped.
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .failure(status: 400, reason: "Bad Request")
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3 else {
            return .failure(status: 400, reason: "Bad Request")
        }
        let methodToken = String(parts[0])
        let rawPath = String(parts[1])
        let version = String(parts[2])
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else {
            return .failure(status: 400, reason: "Bad Request")
        }
        let method: Method
        switch methodToken {
        case "GET": method = .get
        case "HEAD": method = .head
        default:
            return .failure(status: 405, reason: "Method Not Allowed")
        }
        guard rawPath.hasPrefix("/"), !rawPath.contains(" ") else {
            return .failure(status: 400, reason: "Bad Request")
        }
        // Strip the query string: wallpapers legitimately use `?v=2` style
        // cache-busting, and the query never participates in file lookup.
        let pathOnly: String
        if let queryStart = rawPath.firstIndex(of: "?") {
            pathOnly = String(rawPath[..<queryStart])
        } else {
            pathOnly = rawPath
        }
        guard !pathOnly.isEmpty else {
            return .failure(status: 400, reason: "Bad Request")
        }

        // Host: required by HTTP/1.1 and our DNS-rebinding defense.
        var hostValue: String?
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces)
            if name.lowercased() == "host" {
                guard hostValue == nil else {
                    return .failure(status: 400, reason: "Bad Request")
                }
                hostValue = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        guard let host = hostValue, !host.isEmpty else {
            return .failure(status: 400, reason: "Bad Request")
        }
        guard isLoopbackHost(host, port: expectedPort) else {
            return .failure(status: 403, reason: "Forbidden")
        }
        guard let wallpaperID = wallpaperID(in: pathOnly),
              host.lowercased() == "\(wallpaperID.lowercased()).localhost:\(expectedPort)" else {
            return .failure(status: 403, reason: "Forbidden")
        }
        return .ok(method: method, rawPath: pathOnly)
    }

    /// Accepts only a wallpaper-scoped localhost name at the listener port.
    /// The route-specific host check in `parse` binds that name to the ID.
    public static func isLoopbackHost(_ host: String, port: UInt16) -> Bool {
        let lower = host.lowercased()
        let expected = ":\(port)"
        guard lower.hasSuffix(expected) else { return false }
        let name = String(lower.dropLast(expected.count))
        guard name.hasSuffix(".localhost") else { return false }
        let label = String(name.dropLast(".localhost".count))
        return isValidWallpaperID(label)
    }

    private static func wallpaperID(in path: String) -> String? {
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard components.count >= 2, components[0] == "w" else { return nil }
        let id = String(components[1])
        return isValidWallpaperID(id) ? id : nil
    }

    private static func isValidWallpaperID(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 64,
              value.first != "-", value.last != "-" else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
                || scalar.value == 45
        }
    }

    private static func findHeaderTerminator(in data: Data) -> Int? {
        let pattern: [UInt8] = [13, 10, 13, 10] // \r\n\r\n
        guard data.count >= pattern.count else { return nil }
        var i = 0
        while i <= data.count - pattern.count {
            if data[i] == pattern[0], data[i + 1] == pattern[1],
               data[i + 2] == pattern[2], data[i + 3] == pattern[3] {
                return i + pattern.count
            }
            i += 1
        }
        return nil
    }
}
