import Foundation

/// JSON values found in Wallpaper Engine preset property payloads.
public indirect enum WorkshopJSONValue: Codable, Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([WorkshopJSONValue])
    case object([String: WorkshopJSONValue])

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() {
            self = .null
        } else if let bool = try? value.decode(Bool.self) {
            self = .bool(bool)
        } else if let number = try? value.decode(Double.self) {
            self = .number(number)
        } else if let string = try? value.decode(String.self) {
            self = .string(string)
        } else if let array = try? value.decode([WorkshopJSONValue].self) {
            self = .array(array)
        } else if let object = try? value.decode([String: WorkshopJSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .bool(let bool): try value.encode(bool)
        case .number(let number): try value.encode(number)
        case .string(let string): try value.encode(string)
        case .array(let array): try value.encode(array)
        case .object(let object): try value.encode(object)
        }
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public var scalarString: String? {
        switch self {
        case .bool(let value): return value ? "true" : "false"
        case .number(let value): return value.isFinite ? String(value) : nil
        case .string(let value): return value
        case .null, .array, .object: return nil
        }
    }
}

public struct WorkshopPropertyOption: Codable, Equatable, Sendable {
    public let label: String
    public let value: WorkshopJSONValue
    public let condition: String?

    public init(label: String, value: WorkshopJSONValue, condition: String? = nil) {
        self.label = label
        self.value = value
        self.condition = condition
    }
}

public struct WorkshopPropertyDefinition: Codable, Equatable, Sendable, Identifiable {
    public let key: String
    public let type: String
    public let text: String?
    public let condition: String?
    public let defaultValue: WorkshopJSONValue?
    public let minimum: Double?
    public let maximum: Double?
    public let step: Double?
    public let fraction: Bool
    public let precision: Int?
    public let options: [WorkshopPropertyOption]
    public let fileType: String?
    public let directoryMode: String?
    public let order: Double?
    public let index: Double?

    public var id: String { key }

    public var displayName: String {
        WorkshopPropertyText.plainText(text) ?? key
    }

    public var normalizedType: String { type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }

    public var isEditable: Bool {
        ["bool", "slider", "combo", "color", "file", "directory", "textinput"].contains(normalizedType)
    }

    public init(
        key: String,
        type: String,
        text: String? = nil,
        condition: String? = nil,
        defaultValue: WorkshopJSONValue? = nil,
        minimum: Double? = nil,
        maximum: Double? = nil,
        step: Double? = nil,
        fraction: Bool = false,
        precision: Int? = nil,
        options: [WorkshopPropertyOption] = [],
        fileType: String? = nil,
        directoryMode: String? = nil,
        order: Double? = nil,
        index: Double? = nil
    ) {
        self.key = key
        self.type = type
        self.text = text
        self.condition = condition
        self.defaultValue = defaultValue
        self.minimum = minimum
        self.maximum = maximum
        self.step = step
        self.fraction = fraction
        self.precision = precision
        self.options = options
        self.fileType = fileType
        self.directoryMode = directoryMode
        self.order = order
        self.index = index
    }
}

/// File extensions accepted by Wallpaper Engine web property selectors.
/// `video` properties also accept common audio formats because projects often
/// use that field for custom music and OGG is classified as audio by macOS.
public enum WorkshopPropertyFileTypes {
    public static let imageExtensions = ["jpg", "jpeg", "png", "pnga", "bmp", "gif", "svg", "webp"]
    public static let videoExtensions = ["webm", "ogg", "ogv", "mp4", "m4v", "mov"]
    public static let audioExtensions = ["mp3", "wav", "m4a", "aac", "flac", "aiff", "caf", "opus"]

    public static func extensions(for fileType: String?) -> [String] {
        switch fileType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "image":
            return imageExtensions
        case "video":
            return videoExtensions + audioExtensions.filter { !videoExtensions.contains($0) }
        case "audio":
            return audioExtensions
        default:
            return imageExtensions + videoExtensions + audioExtensions
        }
    }

    public static func supports(extension fileExtension: String, fileType: String?) -> Bool {
        extensions(for: fileType).contains(fileExtension.lowercased())
    }
}

public enum WorkshopPropertyValues {
    /// Resolves project defaults, persisted reset values, and user selections
    /// into the complete value map used by both the editor and web runtime.
    public static func merging(
        manifestValues: [String: WorkshopJSONValue],
        storedDefaults: [String: WorkshopJSONValue] = [:],
        userValues: [String: WorkshopJSONValue] = [:],
        definitions: [WorkshopPropertyDefinition]
    ) -> [String: WorkshopJSONValue] {
        var values = manifestValues
        for (key, value) in storedDefaults { values[key] = value }
        for (key, value) in userValues { values[key] = value }

        for definition in definitions where values[definition.key] == nil || values[definition.key]?.isNull == true {
            if let defaultValue = definition.defaultValue, !defaultValue.isNull {
                values[definition.key] = defaultValue
                continue
            }
            switch definition.normalizedType {
            case "bool": values[definition.key] = .bool(false)
            case "slider": values[definition.key] = .number(definition.minimum.flatMap { $0.isFinite ? $0 : nil } ?? 0)
            case "combo": values[definition.key] = definition.options.first?.value ?? .null
            case "color": values[definition.key] = .string("1 1 1")
            case "file", "directory", "textinput": values[definition.key] = .string("")
            default: values[definition.key] = .null
            }
        }
        return values
    }
}

public enum WorkshopPropertyText {
    public static func plainText(
        _ value: String?,
        language: WorkshopBrowseLanguage = .system
    ) -> String? {
        guard let value else { return nil }
        var result = value
        result = result.replacingOccurrences(
            of: #"(?i)<br\s*/?>|</(p|div|h[1-6]|li)>"#,
            with: " ",
            options: .regularExpression
        )
        result = result.replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
        for (entity, replacement) in [
            ("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"),
            ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'")
        ] {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        let compact = result.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !compact.isEmpty else { return nil }
        switch (compact.lowercased(), language.resolved()) {
        case ("ui_browse_properties_scheme_color", .simplifiedChinese): return "主题色"
        case ("ui_browse_properties_scheme_color", .english): return "Scheme color"
        default: return compact
        }
    }
}

/// The `project.json` at the root of every Wallpaper Engine workshop item.
/// This is the authoritative type check after download; tags only pre-filter.
public struct WorkshopProjectManifest: Equatable, Sendable, Codable {
    public let title: String?
    public let description: String?
    /// Raw `type` field: "video" | "web" | "scene" | "application".
    public let rawType: String?
    /// Entry file relative to the project root (`Aurora.mp4`, `index.html`).
    public let file: String?
    public let preview: String?
    public let tags: [String]?
    /// Workshop presets name the required web project using this top-level id.
    public let dependencyID: String?
    /// Defaults from `general.properties`, overlaid with non-null `preset` values.
    public let propertyValues: [String: WorkshopJSONValue]
    public let propertyTypes: [String: String]
    public let propertyDefinitions: [WorkshopPropertyDefinition]

    private struct Wire: Decodable {
        let title: String?
        let description: String?
        let type: String?
        let file: String?
        let preview: String?
        let tags: WorkshopJSONValue?
        let dependency: WorkshopJSONValue?
        let preset: [String: WorkshopJSONValue]?
        let general: General?

        struct General: Decodable {
            let properties: [String: WorkshopJSONValue]?
        }

        struct Property {
            let value: WorkshopJSONValue?
            let type: String?
            let text: String?
            let condition: String?
            let min: Double?
            let max: Double?
            let step: Double?
            let fraction: Bool?
            let precision: Int?
            let options: WorkshopJSONValue?
            let fileType: String?
            let mode: String?
            let order: Double?
            let index: Double?

            init?(json: WorkshopJSONValue) {
                guard case .object(let fields) = json else { return nil }
                value = fields["value"]
                type = Self.string(fields["type"])
                text = Self.string(fields["text"])
                condition = Self.string(fields["condition"])
                min = Self.number(fields["min"])
                max = Self.number(fields["max"])
                step = Self.number(fields["step"])
                fraction = Self.boolean(fields["fraction"])
                precision = Self.number(fields["precision"]).flatMap { Int(exactly: $0) }
                options = fields["options"]
                fileType = Self.string(fields["fileType"])
                mode = Self.string(fields["mode"])
                order = Self.number(fields["order"])
                index = Self.number(fields["index"])
            }

            private static func string(_ value: WorkshopJSONValue?) -> String? {
                guard case .string(let string)? = value else { return nil }
                return string
            }

            private static func number(_ value: WorkshopJSONValue?) -> Double? {
                guard case .number(let number)? = value, number.isFinite else { return nil }
                return number
            }

            private static func boolean(_ value: WorkshopJSONValue?) -> Bool? {
                switch value {
                case .bool(let boolean)?: return boolean
                case .number(let number)?: return number.isFinite ? number != 0 : nil
                default: return nil
                }
            }
        }
    }

    public init(
        title: String? = nil,
        description: String? = nil,
        rawType: String? = nil,
        file: String? = nil,
        preview: String? = nil,
        tags: [String]? = nil,
        dependencyID: String? = nil,
        propertyValues: [String: WorkshopJSONValue] = [:],
        propertyTypes: [String: String] = [:],
        propertyDefinitions: [WorkshopPropertyDefinition] = []
    ) {
        self.title = title
        self.description = description
        self.rawType = rawType
        self.file = file
        self.preview = preview
        self.tags = tags.map(WallpaperTagFilter.normalized)
        self.dependencyID = dependencyID
        self.propertyValues = propertyValues
        self.propertyTypes = propertyTypes
        self.propertyDefinitions = propertyDefinitions
    }

    public var kind: WorkshopKind {
        // Authors write "Web", "VIDEO", "Application"; Steam's own wire
        // format is capitalized. Compare case-insensitively.
        switch rawType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "video": return .video
        case "web": return .web
        case "scene": return .scene
        case "application": return .application
        default: return .unknown
        }
    }

    public static func parse(data: Data) throws -> WorkshopProjectManifest {
        // Wallpaper Engine authors hand-edit project.json; tolerate trailing
        // commas, // and /* */ comments, BOM, and unknown keys. Missing fields
        // simply stay nil.
        let wire: Wire
        do {
            wire = try JSONDecoder().decode(Wire.self, from: data)
        } catch {
            guard let sanitized = Self.lenientJSONData(data) else { throw error }
            wire = try JSONDecoder().decode(Wire.self, from: sanitized)
        }
        let properties = (wire.general?.properties ?? [:]).compactMapValues { Wire.Property(json: $0) }
        var propertyValues = properties.compactMapValues(\.value)
        for (key, value) in wire.preset ?? [:] where !value.isNull {
            propertyValues[key] = value
        }
        let dependencyID: String?
        switch wire.dependency {
        case .string(let value): dependencyID = value.trimmingCharacters(in: .whitespacesAndNewlines)
        case .number(let value):
            // JSON numbers are decoded as Double. A malformed or hostile
            // dependency value can be outside Int64's range, so never use a
            // trapping integer conversion here. `exactly:` also rejects
            // fractional and rounded values instead of changing the ID.
            dependencyID = Int64(exactly: value).map(String.init)
        default: dependencyID = nil
        }
        let propertyDefinitions = properties.compactMap { key, property -> WorkshopPropertyDefinition? in
            guard let type = property.type?.trimmedOrNil else { return nil }
            return WorkshopPropertyDefinition(
                key: key,
                type: type,
                text: property.text,
                condition: property.condition?.trimmedOrNil,
                defaultValue: property.value,
                minimum: property.min,
                maximum: property.max,
                step: property.step,
                fraction: property.fraction ?? false,
                precision: property.precision,
                options: Self.parseOptions(property.options),
                fileType: property.fileType?.trimmedOrNil,
                directoryMode: property.mode?.trimmedOrNil?.lowercased(),
                order: property.order,
                index: property.index
            )
        }.sorted { lhs, rhs in
            let lhsOrder = lhs.order ?? lhs.index ?? .greatestFiniteMagnitude
            let rhsOrder = rhs.order ?? rhs.index ?? .greatestFiniteMagnitude
            if lhsOrder != rhsOrder { return lhsOrder < rhsOrder }
            return lhs.key.localizedStandardCompare(rhs.key) == .orderedAscending
        }
        let tags: [String]?
        if case .array(let values)? = wire.tags {
            tags = WallpaperTagFilter.normalized(values.compactMap { value in
                guard case .string(let tag) = value else { return nil }
                return tag
            })
        } else {
            tags = nil
        }
        return WorkshopProjectManifest(
            title: wire.title?.trimmedOrNil,
            description: wire.description?.trimmedOrNil,
            rawType: wire.type?.trimmedOrNil,
            file: wire.file?.trimmedOrNil,
            preview: wire.preview?.trimmedOrNil,
            tags: tags,
            dependencyID: dependencyID?.isEmpty == true ? nil : dependencyID,
            propertyValues: propertyValues,
            propertyTypes: properties.compactMapValues(\.type),
            propertyDefinitions: propertyDefinitions
        )
    }

    private static func parseOptions(_ value: WorkshopJSONValue?) -> [WorkshopPropertyOption] {
        func make(_ object: [String: WorkshopJSONValue], fallbackKey: String?) -> WorkshopPropertyOption? {
            let optionValue = object["value"] ?? fallbackKey.map(WorkshopJSONValue.string)
            guard let optionValue else { return nil }
            let label = (object["label"] ?? object["text"])?.scalarString
                ?? fallbackKey
                ?? optionValue.scalarString
                ?? ""
            let condition = object["condition"]?.scalarString
            return WorkshopPropertyOption(
                label: label,
                value: optionValue,
                condition: condition
            )
        }

        switch value {
        case .array(let entries):
            return entries.compactMap { entry in
                if case .object(let object) = entry { return make(object, fallbackKey: nil) }
                if let scalar = entry.scalarString {
                    return WorkshopPropertyOption(label: scalar, value: entry)
                }
                return nil
            }
        case .object(let entries):
            return entries.keys.sorted().compactMap { key in
                switch entries[key] {
                case .object(let object): return make(object, fallbackKey: key)
                case .string(let label)?:
                    return WorkshopPropertyOption(label: label, value: .string(key))
                case let entry?:
                    return WorkshopPropertyOption(label: key, value: entry)
                case nil:
                    return nil
                }
            }
        default:
            return []
        }
    }

    /// Strips a UTF-8 BOM, `//`/`/* */` comments, and trailing commas so
    /// hand-authored manifests still parse with the standard decoder.
    static func lenientJSONData(_ data: Data) -> Data? {
        var text = String(decoding: data, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        var out = ""
        out.reserveCapacity(text.utf8.count)
        var index = text.startIndex
        var inString = false
        var inLineComment = false
        var inBlockComment = false
        while index < text.endIndex {
            let char = text[index]
            let nextIndex = text.index(after: index)
            let next = nextIndex < text.endIndex ? text[nextIndex] : nil
            if inLineComment {
                if char == "\n" { inLineComment = false; out.append(char) }
                index = nextIndex
                continue
            }
            if inBlockComment {
                if char == "*", next == "/" {
                    inBlockComment = false
                    index = text.index(after: nextIndex)
                    continue
                }
                index = nextIndex
                continue
            }
            if inString {
                out.append(char)
                if char == "\\" {
                    if let next { out.append(next); index = text.index(after: nextIndex); continue }
                } else if char == "\"" {
                    inString = false
                }
                index = nextIndex
                continue
            }
            if char == "\"" {
                inString = true
                out.append(char)
                index = nextIndex
                continue
            }
            if char == "/", next == "/" {
                inLineComment = true
                index = text.index(after: nextIndex)
                continue
            }
            if char == "/", next == "*" {
                inBlockComment = true
                index = text.index(after: nextIndex)
                continue
            }
            if char == ",", next == "}" || next == "]" {
                // Trailing comma: skip the comma, keep the closing brace.
                index = nextIndex
                continue
            }
            out.append(char)
            index = nextIndex
        }
        // Only hand back a rewritten payload when it now parses as JSON;
        // a partially truncated file must still fail closed.
        guard (try? JSONSerialization.jsonObject(with: Data(out.utf8))) != nil else {
            return nil
        }
        return Data(out.utf8)
    }

    public static func parse(at url: URL) throws -> WorkshopProjectManifest {
        let data = try Data(contentsOf: url)
        return try parse(data: data)
    }
}

private extension String {
    /// Trims whitespace/newlines and returns nil for empty values so an
    /// empty `"file": ""` behaves like an absent field.
    var trimmedOrNil: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// What the importer should do with a downloaded workshop folder.
public enum WorkshopImportPlan: Equatable, Sendable {
    /// Copy the single video file into the library as a managed asset.
    case video(sourceURL: URL, title: String)
    /// Copy the project directory as a web wallpaper with the given entry.
    case webProject(directory: URL, entryFile: String, title: String)
    /// A preset applies property values to a separately downloaded web project.
    case webPreset(
        directory: URL,
        entryFile: String,
        title: String,
        properties: [String: WorkshopJSONValue],
        dependencyItemID: String,
        stagingItemIDs: [String]
    )
    case unsupported(WorkshopUnsupportedReason)

    public var isSupported: Bool {
        switch self {
        case .video, .webProject, .webPreset: return true
        case .unsupported: return false
        }
    }

    /// Workshop title when it should replace the importer's filename-based name.
    public var titleOverride: String? {
        switch self {
        case .video(_, let title), .webProject(_, _, let title), .webPreset(_, _, let title, _, _, _):
            return title.isEmpty ? nil : title
        case .unsupported:
            return nil
        }
    }

    public var stagingItemIDs: [String] {
        if case .webPreset(_, _, _, _, _, let itemIDs) = self { return itemIDs }
        return []
    }
}

public enum WorkshopImportPlanner {
    /// Plans the import for a downloaded workshop item directory.
    /// `manifest` is read from `<directory>/project.json` when not supplied.
    public static func plan(
        directory: URL,
        manifest: WorkshopProjectManifest? = nil,
        fileManager: FileManager = .default
    ) -> WorkshopImportPlan {
        let resolvedManifest: WorkshopProjectManifest
        if let manifest {
            resolvedManifest = manifest
        } else {
            let manifestURL = directory.appendingPathComponent("project.json")
            if fileManager.fileExists(atPath: manifestURL.path),
               let parsed = try? WorkshopProjectManifest.parse(at: manifestURL) {
                resolvedManifest = parsed
            } else {
                // No (or unparseable) project.json: infer from content so a
                // lone video or a conventional web project still imports.
                return inferPlan(for: directory, fileManager: fileManager)
            }
        }

        let title = (resolvedManifest.title?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? directory.lastPathComponent

        if let dependencyID = resolvedManifest.dependencyID {
            return .unsupported(.presetRequiresDependency(dependencyID))
        }

        switch resolvedManifest.kind {
        case .scene:
            return .unsupported(.scene)
        case .application:
            return .unsupported(.application)
        case .unknown:
            return .unsupported(.unknownType(resolvedManifest.rawType))
        case .video:
            let declared = resolvedManifest.file
            let file = resolveVideoEntry(manifest: resolvedManifest, directory: directory, fileManager: fileManager)
            guard let file else {
                // No `file` and no video on disk at all.
                return .unsupported(.missingEntryFile("project.json 中的 file 字段"))
            }
            let source = resolveEntry(file, in: directory)
            guard fileManager.fileExists(atPath: source.path) else {
                // Prefer the declared name in the error so the user sees
                // exactly which path project.json pointed at.
                return .unsupported(.entryFileMissingOnDisk(declared ?? file))
            }
            guard WallpaperType.detect(from: source, fileManager: fileManager) == .video else {
                return .unsupported(.unknownType(resolvedManifest.rawType))
            }
            return .video(sourceURL: source, title: title)
        case .web:
            let file = resolveWebEntry(manifest: resolvedManifest, directory: directory, fileManager: fileManager)
            guard let file else {
                return .unsupported(.missingEntryFile("project.json 中的 file 字段"))
            }
            let entry = resolveEntry(file, in: directory)
            guard fileManager.fileExists(atPath: entry.path) else {
                return .unsupported(.entryFileMissingOnDisk(file))
            }
            guard WallpaperType.detect(from: directory, fileManager: fileManager) == .web else {
                return .unsupported(.unknownType(resolvedManifest.rawType))
            }
            return .webProject(directory: directory, entryFile: file, title: title)
        }
    }

    /// Plans an import for a folder without a usable project.json: a lone
    /// video file, or a directory containing HTML, imports by convention.
    /// Anything else stays rejected as unknown.
    private static func inferPlan(
        for directory: URL,
        fileManager: FileManager = .default
    ) -> WorkshopImportPlan {
        let title = directory.lastPathComponent
        if let video = firstVideoFile(in: directory, fileManager: fileManager),
           let source = Optional(resolveEntry(video, in: directory)),
           fileManager.fileExists(atPath: source.path) {
            return .video(sourceURL: source, title: title)
        }
        if WallpaperType.detect(from: directory, fileManager: fileManager) == .web,
           let html = firstHTMLFile(in: directory, fileManager: fileManager) {
            return .webProject(directory: directory, entryFile: html, title: title)
        }
        return .unsupported(.unknownType(nil))
    }

    /// `file` for a video project: the declared path when it exists on disk,
    /// otherwise the first video file in the tree (case- and `./`-tolerant).
    private static func resolveVideoEntry(
        manifest: WorkshopProjectManifest,
        directory: URL,
        fileManager: FileManager = .default
    ) -> String? {
        if let declared = manifest.file, !declared.isEmpty {
            let resolved = resolveEntry(declared, in: directory)
            if fileManager.fileExists(atPath: resolved.path) {
                return declared
            }
            // Declared entry missing: only fall back to a discovered video
            // when the folder actually contains one, so the caller can still
            // report `entryFileMissingOnDisk` for a true typo in `file`.
            // Prefer an existing video on disk; if none, return the declared
            // name so the caller reports `entryFileMissingOnDisk(declared)`.
            return firstVideoFile(in: directory, fileManager: fileManager) ?? declared
        }
        return firstVideoFile(in: directory, fileManager: fileManager)
    }

    /// `file` for a web project: the declared path when it exists on disk,
    /// otherwise common entry names or the first HTML in the tree, otherwise
    /// the declared path (so the caller can report `entryFileMissingOnDisk`).
    private static func resolveWebEntry(
        manifest: WorkshopProjectManifest,
        directory: URL,
        fileManager: FileManager = .default
    ) -> String? {
        if let declared = manifest.file, !declared.isEmpty {
            let resolved = resolveEntry(declared, in: directory)
            if fileManager.fileExists(atPath: resolved.path) {
                return declared
            }
        }
        for candidate in ["index.html", "main.html", "index.htm", "default.html", "wallpaper.html"] {
            let resolved = resolveEntry(candidate, in: directory)
            if fileManager.fileExists(atPath: resolved.path) {
                return candidate
            }
        }
        if let discovered = firstHTMLFile(in: directory, fileManager: fileManager) {
            return discovered
        }
        // Nothing on disk: keep the declared name so the error names the
        // path project.json actually pointed at.
        return manifest.file
    }

    private static func firstVideoFile(in directory: URL, fileManager: FileManager) -> String? {
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "webm", "avi", "mkv"]
        var found: [String] = []
        for case let candidate as URL in enumerator {
            guard (try? candidate.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true,
                  videoExtensions.contains(candidate.pathExtension.lowercased()) else { continue }
            let relative = relativePath(of: candidate, to: directory)
            found.append(relative)
        }
        return found.sorted().first
    }

    private static func firstHTMLFile(in directory: URL, fileManager: FileManager) -> String? {
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        var found: [String] = []
        for case let candidate as URL in enumerator {
            guard (try? candidate.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true,
                  ["html", "htm"].contains(candidate.pathExtension.lowercased()) else { continue }
            found.append(relativePath(of: candidate, to: directory))
        }
        return found.sorted().first
    }

    private static func relativePath(of url: URL, to base: URL) -> String {
        let basePath = base.standardizedFileURL.path
        let fullPath = url.standardizedFileURL.path
        guard fullPath.hasPrefix(basePath + "/") else { return url.lastPathComponent }
        return String(fullPath.dropFirst(basePath.count + 1))
    }

    /// Entry paths in project.json are relative and may use backslashes from
    /// Windows-authored projects (`.\index.html`, `pages\home.html`). They are
    /// matched case-insensitively on disk because workshop content is authored
    /// on case-insensitive Windows volumes. Reject traversal outside the
    /// project root, including escapes via symlinks inside the project.
    public static func resolveEntry(_ file: String, in directory: URL) -> URL {
        let rawNormalized = file.replacingOccurrences(of: "\\", with: "/")
        // Explicit `..` segments are never legitimate in a workshop manifest;
        // reject them before any trimming so `./../../etc/passwd` cannot be
        // laundered into a root-relative path.
        guard !rawNormalized.split(separator: "/").contains("..") else {
            return directory.appendingPathComponent(".invalid-entry")
        }
        let normalized = rawNormalized
            .trimmingCharacters(in: CharacterSet(charactersIn: "./"))
            // Collapse duplicate separators so "pages//home.html" still maps.
            .replacingOccurrences(of: "//", with: "/")
        guard !normalized.isEmpty else {
            return directory.appendingPathComponent(".invalid-entry")
        }
        let root = directory.standardizedFileURL.resolvingSymlinksInPath().path
        let candidate = directory.appendingPathComponent(normalized).standardizedFileURL
        let resolved = candidate.resolvingSymlinksInPath()
        let resolvedPath = resolved.path
        if resolvedPath == root || resolvedPath.hasPrefix(root + "/") {
            return candidate
        }
        // Case-insensitive fallback: walk each path component and resolve it
        // against the real directory listing, so "Index.HTML" finds
        // "index.html" without ever leaving the project root. Every resolved
        // path is re-checked after symlink resolution so a link inside the
        // project cannot smuggle an outside file back in.
        var current = directory.standardizedFileURL.resolvingSymlinksInPath()
        for component in normalized.split(separator: "/") {
            let child = current.appendingPathComponent(String(component))
            if fileManagerExists(child) { current = child.standardizedFileURL; continue }
            let match = try? FileManager.default.contentsOfDirectory(atPath: current.path)
                .first { $0.caseInsensitiveCompare(String(component)) == .orderedSame }
            guard let match else {
                // Unresolvable component: point at a path that cannot exist so
                // the existence check fails closed.
                return directory.appendingPathComponent(".invalid-entry")
            }
            current = current.appendingPathComponent(match).standardizedFileURL
        }
        let caseResolvedPath = current.resolvingSymlinksInPath().path
        if caseResolvedPath == root || caseResolvedPath.hasPrefix(root + "/") {
            return current
        }
        return directory.appendingPathComponent(".invalid-entry")
    }

    /// Finds the image used as a web project's preview. The manifest's
    /// `preview` path wins; conventional root-level `preview.*` files are a
    /// fallback for projects whose manifest omits or misstates it.
    public static func previewImageURL(
        in directory: URL,
        fileManager: FileManager = .default
    ) -> URL? {
        let root = directory.standardizedFileURL.resolvingSymlinksInPath().path
        guard (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            return nil
        }

        var candidates: [String] = []
        let manifestURL = resolveEntry("project.json", in: directory)
        if fileManager.fileExists(atPath: manifestURL.path),
           let manifest = try? WorkshopProjectManifest.parse(at: manifestURL),
           let preview = manifest.preview {
            candidates.append(preview)
        }

        let imageExtensions = ["jpg", "jpeg", "png", "webp", "gif", "bmp", "tif", "tiff"]
        candidates.append(contentsOf: imageExtensions.map { "preview.\($0)" })

        var checked = Set<String>()
        for candidate in candidates where checked.insert(candidate.lowercased()).inserted {
            guard imageExtensions.contains(URL(fileURLWithPath: candidate).pathExtension.lowercased()) else {
                continue
            }
            let resolved = resolveEntry(candidate, in: directory).resolvingSymlinksInPath().standardizedFileURL
            let path = resolved.path
            guard path.hasPrefix(root + "/"),
                  fileManager.fileExists(atPath: path),
                  fileManager.isReadableFile(atPath: path),
                  (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  ImageDimensions.pixelSize(at: resolved) != nil else {
                continue
            }
            return resolved
        }
        return nil
    }

    private static func fileManagerExists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }
}
