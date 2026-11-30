import Foundation
import Network

/// Builds HTTP response bytes and streams files back over an `NWConnection`.
/// Everything here is defensive: any file or connection error maps to a
/// completed (possibly truncated) response and a closed connection, never a
/// thrown error out of the server's event handlers (plan §3.6 crash domain).
enum StaticFileResponder {
    static let streamChunkBytes = 64 * 1024

    // MARK: - Response headers

    static func successHeaders(contentType: String, length: Int64, isHead: Bool) -> Data {
        var text = "HTTP/1.1 200 OK\r\n"
        text += "Content-Type: \(contentType)\r\n"
        text += "Content-Length: \(length)\r\n"
        text += "Cache-Control: no-store\r\n" // edited wallpapers must not serve stale bytes
        text += "Connection: close\r\n\r\n"
        return Data(text.utf8)
    }

    static func errorResponse(status: Int, reason: String) -> Data {
        let body = "\(status) \(reason)"
        var text = "HTTP/1.1 \(status) \(reason)\r\n"
        text += "Content-Type: text/plain; charset=utf-8\r\n"
        text += "Content-Length: \(body.utf8.count)\r\n"
        text += "Cache-Control: no-store\r\n"
        text += "Connection: close\r\n\r\n"
        text += body
        return Data(text.utf8)
    }

    /// Same shape as `errorResponse` but without a body — used when the
    /// request was rejected before we could trust any of it (431 flood).
    static func emptyError(status: Int, reason: String) -> Data {
        var text = "HTTP/1.1 \(status) \(reason)\r\n"
        text += "Content-Length: 0\r\n"
        text += "Connection: close\r\n\r\n"
        return Data(text.utf8)
    }

    // MARK: - Streaming

    /// Sends `headers` then the file body in bounded chunks, honoring
    /// NWConnection backpressure via the send-completion callback chain.
    /// `HEAD` sends headers only. Calls `onDone` exactly once.
    static func streamFile(
        at fileURL: URL,
        headers: Data,
        isHead: Bool,
        connection: NWConnection,
        queue: DispatchQueue,
        onProgress: @escaping () -> Void = {},
        onDone: @escaping (Bool) -> Void
    ) {
        connection.send(content: headers, completion: .contentProcessed { error in
            guard error == nil else {
                onDone(false)
                return
            }
            onProgress()
            guard !isHead else {
                onDone(true)
                return
            }
            streamBody(
                at: fileURL,
                connection: connection,
                queue: queue,
                onProgress: onProgress,
                onDone: onDone
            )
        })
    }

    private static func streamBody(
        at fileURL: URL,
        connection: NWConnection,
        queue: DispatchQueue,
        onProgress: @escaping () -> Void,
        onDone: @escaping (Bool) -> Void
    ) {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            onDone(false)
            return
        }
        func cleanup(_ ok: Bool) {
            try? handle.close()
            onDone(ok)
        }
        func pump() {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: streamChunkBytes)
            } catch {
                cleanup(false)
                return
            }
            guard let chunk, !chunk.isEmpty else {
                cleanup(true) // clean EOF
                return
            }
            connection.send(content: chunk, completion: .contentProcessed { error in
                // Continue the pump on the connection's queue so reads and
                // sends stay serial per connection (backpressure honored).
                queue.async {
                    if error != nil {
                        cleanup(false)
                    } else {
                        onProgress()
                        pump()
                    }
                }
            })
        }
        queue.async { pump() }
    }
}
