import Foundation
import WallpaperMacCore

func testScenePropertyUpdateEmitsOnlyChangedJSONFragments() throws {
    let old: [String: WorkshopJSONValue] = [
        "speed": .number(1.0),
        "tint": .string("1 1 1"),
        "enabled": .bool(false),
        "unused": .string("same"),
    ]
    let new: [String: WorkshopJSONValue] = [
        "speed": .number(2.5),
        "tint": .string("0.2 0.4 0.6"),
        "enabled": .bool(false),
        "unused": .string("same"),
        "label": .string("你好 \"Scene\""),
    ]
    let batch = ScenePropertyUpdate.changedValues(from: old, to: new)
    try expect(batch, equals: new.filter { ["speed", "tint", "label"].contains($0.key) },
               "a single update contains the changed properties with native JSON types")
    let changes = ScenePropertyUpdate.changedJSONFragments(from: old, to: new)
    try expect(Set(changes.keys), equals: ["speed", "tint", "label"], "only changed keys are emitted")
    try expect(changes["speed"], equals: "2.5", "numbers encode as bare JSON numbers")
    try expect(changes["tint"], equals: "\"0.2 0.4 0.6\"", "colors encode as JSON strings")
    try expect(changes["label"], equals: "\"你好 \\\"Scene\\\"\"", "strings are JSON-escaped for FFI")
    try expect(ScenePropertyUpdate.changedJSONFragments(from: new, to: new).isEmpty, "identical values emit no updates")
}

func testScenePropertyUpdateDetectsFileBackedChanges() throws {
    let definitions = [
        WorkshopPropertyDefinition(key: "image", type: "scenetexture", text: "Image", defaultValue: .string("")),
        WorkshopPropertyDefinition(key: "folder", type: "directory", text: "Folder", defaultValue: .string("")),
        WorkshopPropertyDefinition(key: "speed", type: "slider", text: "Speed", defaultValue: .number(1)),
    ]
    let base: [String: WorkshopJSONValue] = ["image": .string("a.png"), "folder": .string(""), "speed": .number(1)]
    let scalarOnly: [String: WorkshopJSONValue] = ["image": .string("a.png"), "folder": .string(""), "speed": .number(2)]
    let textureChanged: [String: WorkshopJSONValue] = ["image": .string("b.png"), "folder": .string(""), "speed": .number(2)]

    try expect(
        !ScenePropertyUpdate.hasFileChanges(from: base, to: scalarOnly, definitions: definitions, selectedFiles: [:]),
        "scalar-only edits can update live"
    )
    try expect(
        ScenePropertyUpdate.hasFileChanges(from: base, to: textureChanged, definitions: definitions, selectedFiles: [:]),
        "scenetexture edits require a reload"
    )
    try expect(
        ScenePropertyUpdate.hasFileChanges(
            from: base, to: base, definitions: definitions,
            selectedFiles: ["image": URL(fileURLWithPath: "/tmp/new.png")]
        ),
        "staged file selections require a reload"
    )
}
