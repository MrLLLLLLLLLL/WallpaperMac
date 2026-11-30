import Foundation

/// Extension → `Content-Type` table for the local wallpaper server.
/// Unknown extensions fall back to `application/octet-stream` so browsers
/// never sniff a type we did not intend to serve.
public enum MIMETypeTable {
    public static func contentType(forPathExtension ext: String) -> String {
        table[ext.lowercased()] ?? "application/octet-stream"
    }

    public static func contentType(forFileURL url: URL) -> String {
        contentType(forPathExtension: url.pathExtension)
    }

    private static let table: [String: String] = [
        // Documents / web
        "html": "text/html; charset=utf-8",
        "htm": "text/html; charset=utf-8",
        "css": "text/css; charset=utf-8",
        "js": "text/javascript; charset=utf-8",
        "mjs": "text/javascript; charset=utf-8",
        "json": "application/json; charset=utf-8",
        "map": "application/json; charset=utf-8",
        "txt": "text/plain; charset=utf-8",
        "xml": "application/xml; charset=utf-8",
        "svg": "image/svg+xml",
        "webmanifest": "application/manifest+json",
        // Images
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "gif": "image/gif",
        "webp": "image/webp",
        "avif": "image/avif",
        "bmp": "image/bmp",
        "ico": "image/x-icon",
        "heic": "image/heic",
        // Video
        "mp4": "video/mp4",
        "m4v": "video/x-m4v",
        "webm": "video/webm",
        "mov": "video/quicktime",
        "mkv": "video/x-matroska",
        "avi": "video/x-msvideo",
        // Audio
        "mp3": "audio/mpeg",
        "wav": "audio/wav",
        "ogg": "audio/ogg",
        "oga": "audio/ogg",
        "m4a": "audio/mp4",
        "flac": "audio/flac",
        "aac": "audio/aac",
        "opus": "audio/opus",
        // Fonts
        "woff": "font/woff",
        "woff2": "font/woff2",
        "ttf": "font/ttf",
        "otf": "font/otf",
        "eot": "application/vnd.ms-fontobject",
        // Binary blobs wallpapers occasionally ship
        "wasm": "application/wasm",
        "bin": "application/octet-stream",
        "dat": "application/octet-stream",
        "pdf": "application/pdf",
    ]
}
