import Foundation

/// Pure diffing for live Wallpaper Engine Scene property updates. Keeping this in Core lets
/// regression tests verify that scalar edits stay live while file-backed edits trigger a reload.
public enum ScenePropertyUpdate {
    /// Whether a file-backed property (`file`, `directory`, `scenetexture`) changed or new files
    /// were staged. Those require rebuilding the renderer so new bytes are read from disk.
    public static func hasFileChanges(
        from old: [String: WorkshopJSONValue],
        to new: [String: WorkshopJSONValue],
        definitions: [WorkshopPropertyDefinition],
        selectedFiles: [String: URL]
    ) -> Bool {
        if !selectedFiles.isEmpty { return true }
        return definitions.contains { definition in
            ["file", "directory", "scenetexture"].contains(definition.normalizedType)
                && old[definition.key] != new[definition.key]
        }
    }

    /// A single payload lets the renderer rebuild its scene only once per edit.
    public static func changedValues(
        from old: [String: WorkshopJSONValue],
        to new: [String: WorkshopJSONValue]
    ) -> [String: WorkshopJSONValue] {
        new.filter { old[$0.key] != $0.value }
    }

    /// Encodes only the values that changed between `old` and `new` as JSON fragments suitable
    /// for `Renderer.applyProperty(name:valueJson:)`.
    public static func changedJSONFragments(
        from old: [String: WorkshopJSONValue],
        to new: [String: WorkshopJSONValue]
    ) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in changedValues(from: old, to: new) {
            guard let data = try? JSONEncoder().encode(value),
                  let json = String(data: data, encoding: .utf8) else { continue }
            result[key] = json
        }
        return result
    }
}
