import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import WallpaperMacCore

struct WorkshopPropertyEditor: View {
    @ObservedObject var model: LibraryViewModel
    let item: WallpaperItem
    let isVisible: Bool

    @State private var definitions: [WorkshopPropertyDefinition] = []
    @State private var defaults: [String: WorkshopJSONValue] = [:]
    @State private var baseline: [String: WorkshopJSONValue] = [:]
    @State private var values: [String: WorkshopJSONValue] = [:]
    @State private var selectedFiles: [String: URL] = [:]
    @State private var search = ""
    @State private var isLoading = true
    @State private var activeItemID: UUID?
    @State private var savingItemIDs: Set<UUID> = []
    @State private var configurationMessage: String?
    @State private var isLivePreviewVisible = false
    @AppStorage(SettingsKey.workshopBrowseLanguage)
    private var workshopLanguageRawValue = WorkshopBrowseLanguage.system.rawValue

    private var workshopLanguage: WorkshopBrowseLanguage {
        (WorkshopBrowseLanguage(rawValue: workshopLanguageRawValue) ?? .system).resolved()
    }

    private var isSaving: Bool {
        savingItemIDs.contains(item.id)
    }

    private var supportsProperties: Bool { item.type == .web || item.type == .scene }

    private var hasChanges: Bool {
        values != baseline || !selectedFiles.isEmpty
    }

    private var visibleDefinitions: [WorkshopPropertyDefinition] {
        let currentValues = defaults.merging(values) { _, current in current }
        let applicable = definitions.filter {
            WorkshopPropertyCondition.matches($0.condition, values: currentValues)
        }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return applicable }
        return applicable.filter {
            propertyDisplayName($0).localizedCaseInsensitiveContains(query)
                || $0.key.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        Group {
            if supportsProperties, isLoading, isVisible {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text("正在读取壁纸配置…")
                        .font(AppTheme.Typography.caption)
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if supportsProperties, !definitions.isEmpty {
                editorContent
            } else if supportsProperties {
                VStack(alignment: .leading, spacing: 6) {
                    Text("当前壁纸配置")
                        .font(AppTheme.Typography.section)
                        .foregroundStyle(AppTheme.Palette.text)
                    Text(configurationMessage ?? "此壁纸没有可编辑的配置项。")
                        .font(AppTheme.Typography.caption)
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // Monitoring subscribes to pointer updates. Keep it off when the
            // configuration tab is hidden, even though the draft stays alive.
            if isVisible, item.type == .scene { SceneInteractionPermissionView() }
        }
        .task(id: isVisible) {
            guard isVisible, isLoading else { return }
            await loadDefinitions(for: item)
        }
        .onChange(of: item.workshopProperties) { newProperties in
            guard let newProperties else { return }
            baseline = newProperties
            values = newProperties
            selectedFiles.removeAll()
        }
    }

    private var editorContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("当前壁纸配置")
                    .font(AppTheme.Typography.section)
                    .foregroundStyle(AppTheme.Palette.text)
                Text("\(visibleDefinitions.filter(\.isEditable).count)")
                    .font(AppTheme.Typography.micro)
                    .foregroundStyle(AppTheme.Palette.textTertiary)
                Spacer(minLength: 4)
                Button("恢复初始值", action: resetDraft)
                    .buttonStyle(.plain)
                    .font(AppTheme.Typography.caption)
                    .disabled(values == defaults && selectedFiles.isEmpty)
                if item.type == .web { Button {
                    isLivePreviewVisible.toggle()
                } label: {
                    Label("实时预览", systemImage: "play.rectangle")
                }
                .buttonStyle(QuietButtonStyle(compact: true))
                .disabled(!selectedFiles.isEmpty)
                .help(selectedFiles.isEmpty ? "在独立静音网页中预览当前配置" : "先应用所选文件，再打开实时预览")
                }
            }

            if item.type == .web, isVisible, isLivePreviewVisible {
                WorkshopPropertyPreview(item: item, definitions: definitions, values: values)
                    .id(item.id)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: AppTheme.Metrics.cardCorner, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: AppTheme.Metrics.cardCorner, style: .continuous)
                            .stroke(AppTheme.Palette.hairline, lineWidth: 1)
                    }
                    .accessibilityLabel("网页配置实时预览")
            }

            if definitions.count >= 8 {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                    TextField("搜索配置", text: $search)
                        .textFieldStyle(.plain)
                }
                .font(AppTheme.Typography.caption)
                .padding(.horizontal, 9)
                .frame(height: 30)
                .background(AppTheme.Palette.raised, in: RoundedRectangle(cornerRadius: 5))
            }

            VStack(alignment: .leading, spacing: 13) {
                ForEach(visibleDefinitions) { definition in
                    propertyControl(definition)
                    if definition.id != visibleDefinitions.last?.id {
                        ThemeHairline()
                    }
                }
            }

            if definitions.isEmpty {
                Text("没有可调整的配置项。")
                    .font(AppTheme.Typography.caption)
                    .foregroundStyle(AppTheme.Palette.textSecondary)
            } else {
                HStack {
                    if hasChanges {
                        Text("更改尚未应用")
                            .font(AppTheme.Typography.micro)
                            .foregroundStyle(AppTheme.Palette.warning)
                    }
                    Spacer()
                    Button {
                        applyChanges()
                    } label: {
                        Label(isSaving ? "应用中…" : "应用配置", systemImage: "checkmark")
                    }
                    .buttonStyle(AccentActionButtonStyle(compact: true))
                    .disabled(!hasChanges || isSaving)
                }
                Label(
                    model.playbackDisplayIDs(for: item).isEmpty
                        ? "配置会保存到当前壁纸，应用到显示器后即可查看效果。"
                        : item.type == .scene
                            ? "普通场景配置会即时生效；文件配置会重新加载场景。"
                            : "应用配置会保存并重新加载当前网页壁纸。",
                    systemImage: "arrow.clockwise"
                )
                .font(AppTheme.Typography.micro)
                .foregroundStyle(AppTheme.Palette.textTertiary)
            }
        }
        .padding(.vertical, 2)
        .disabled(isSaving)
    }

    @ViewBuilder
    private func propertyControl(_ definition: WorkshopPropertyDefinition) -> some View {
        let binding = valueBinding(for: definition)
        switch definition.normalizedType {
        case "bool":
            Toggle(isOn: Binding(
                get: { boolValue(binding.wrappedValue) },
                set: { binding.wrappedValue = .bool($0) }
            )) {
                propertyLabel(definition)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .accessibilityLabel(propertyDisplayName(definition))

        case "slider":
            let range = sliderRange(for: definition)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    propertyLabel(definition)
                    Spacer(minLength: 4)
                    Text(formattedNumber(numberValue(binding.wrappedValue), definition: definition))
                        .font(AppTheme.Typography.mono(10))
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                        .monospacedDigit()
                }
                if let range {
                    Slider(
                        value: Binding(
                            get: { min(range.upperBound, max(range.lowerBound, numberValue(binding.wrappedValue))) },
                            set: { binding.wrappedValue = .number($0) }
                        ),
                        in: range,
                        step: sliderStep(for: definition, range: range)
                    )
                    .controlSize(.small)
                    .accessibilityLabel(propertyDisplayName(definition))
                } else {
                    unsupportedValue("配置范围无效")
                }
            }

        case "combo":
            let options = availableOptions(for: definition, selected: binding.wrappedValue)
            VStack(alignment: .leading, spacing: 5) {
                propertyLabel(definition)
                if options.isEmpty {
                    unsupportedValue("没有可选项")
                } else {
                    Picker(definition.displayName, selection: binding) {
                        ForEach(options, id: \.value) { option in
                            Text(WorkshopPropertyText.plainText(option.label, language: workshopLanguage) ?? option.label)
                                .tag(option.value)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .accessibilityLabel(propertyDisplayName(definition))
                }
            }

        case "color":
            HStack(spacing: 8) {
                propertyLabel(definition)
                Spacer(minLength: 4)
                ColorPicker(
                    definition.displayName,
                    selection: Binding(
                        get: { WorkshopPropertyColorCodec.color(from: binding.wrappedValue) ?? .white },
                        set: { binding.wrappedValue = WorkshopPropertyColorCodec.value($0, preserving: binding.wrappedValue) }
                    ),
                    supportsOpacity: false
                )
                .labelsHidden()
                .controlSize(.small)
            }

        case "file", "directory", "scenetexture":
            let isDirectory = definition.normalizedType == "directory"
            VStack(alignment: .leading, spacing: 5) {
                propertyLabel(definition)
                HStack(spacing: 8) {
                    Text(selectedFiles[definition.key]?.lastPathComponent ?? resourceName(binding.wrappedValue) ?? "未选择文件")
                        .font(AppTheme.Typography.caption)
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button {
                        chooseFile(for: definition)
                    } label: {
                        Label(isDirectory ? "选择文件夹" : "选择文件", systemImage: "folder")
                    }
                    .buttonStyle(.plain)
                    .font(AppTheme.Typography.caption)
                    .disabled(item.storageMode != .managedCopy || isSaving)
                    if selectedFiles[definition.key] != nil || stringValue(binding.wrappedValue).nonEmpty != nil {
                        Button {
                            selectedFiles[definition.key] = nil
                            binding.wrappedValue = .string("")
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(AppTheme.Palette.textTertiary)
                        }
                        .buttonStyle(.plain)
                        .help(isDirectory ? "清除文件夹" : "清除文件")
                        .disabled(isSaving)
                    }
                }
                if item.storageMode != .managedCopy {
                    Text("请先将壁纸复制到应用资料库，再配置文件。")
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                } else if isDirectory {
                    Text(definition.directoryMode == "fetchall"
                        ? "选择时会复制文件夹；壁纸接收其中的文件列表。"
                        : "选择时会复制文件夹；壁纸按需选取其中的文件。")
                        .font(AppTheme.Typography.micro)
                        .foregroundStyle(AppTheme.Palette.textTertiary)
                }
            }

        case "textinput":
            VStack(alignment: .leading, spacing: 5) {
                propertyLabel(definition)
                TextField("输入文本", text: Binding(
                    get: { stringValue(binding.wrappedValue) },
                    set: { binding.wrappedValue = .string($0) }
                ))
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .accessibilityLabel(propertyDisplayName(definition))
            }

        case "text":
            VStack(alignment: .leading, spacing: 4) {
                propertyLabel(definition)
                if let text = WorkshopPropertyText.plainText(definition.text), text != definition.displayName {
                    Text(text)
                        .font(AppTheme.Typography.caption)
                        .foregroundStyle(AppTheme.Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

        default:
            HStack(alignment: .top, spacing: 6) {
                propertyLabel(definition)
                Spacer(minLength: 4)
                Text("暂不支持")
                    .font(AppTheme.Typography.micro)
                    .foregroundStyle(AppTheme.Palette.textTertiary)
            }
        }
    }

    private func propertyLabel(_ definition: WorkshopPropertyDefinition) -> some View {
        Text(propertyDisplayName(definition))
            .font(AppTheme.Typography.bodyMedium)
            .foregroundStyle(AppTheme.Palette.text)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func propertyDisplayName(_ definition: WorkshopPropertyDefinition) -> String {
        WorkshopPropertyText.plainText(definition.text, language: workshopLanguage) ?? definition.key
    }

    private func availableOptions(
        for definition: WorkshopPropertyDefinition,
        selected: WorkshopJSONValue
    ) -> [WorkshopPropertyOption] {
        let currentValues = defaults.merging(values) { _, current in current }
        let available = definition.options.filter {
            WorkshopPropertyCondition.matches($0.condition, values: currentValues)
        }
        guard !available.contains(where: { $0.value == selected }),
              let current = definition.options.first(where: { $0.value == selected }) else {
            return available
        }
        let label = WorkshopPropertyText.plainText(current.label, language: workshopLanguage) ?? current.label
        return [WorkshopPropertyOption(label: "当前值：\(label)", value: current.value)] + available
    }

    private func unsupportedValue(_ message: String) -> some View {
        Text(message)
            .font(AppTheme.Typography.micro)
            .foregroundStyle(AppTheme.Palette.textTertiary)
    }

    private func valueBinding(for definition: WorkshopPropertyDefinition) -> Binding<WorkshopJSONValue> {
        Binding(
            get: { values[definition.key] ?? defaults[definition.key] ?? definition.defaultValue ?? .null },
            set: { values[definition.key] = $0 }
        )
    }

    private func boolValue(_ value: WorkshopJSONValue) -> Bool {
        switch value {
        case .bool(let bool): return bool
        case .number(let number): return number != 0
        case .string(let string): return ["true", "1", "yes"].contains(string.lowercased())
        default: return false
        }
    }

    private func numberValue(_ value: WorkshopJSONValue) -> Double {
        switch value {
        case .number(let number): return number.isFinite ? number : 0
        case .string(let string): return Double(string) ?? 0
        case .bool(let bool): return bool ? 1 : 0
        default: return 0
        }
    }

    private func stringValue(_ value: WorkshopJSONValue) -> String {
        value.scalarString ?? ""
    }

    private func sliderRange(for definition: WorkshopPropertyDefinition) -> ClosedRange<Double>? {
        guard let minimum = definition.minimum, let maximum = definition.maximum,
              minimum.isFinite, maximum.isFinite, minimum < maximum else { return nil }
        return minimum...maximum
    }

    private func sliderStep(for definition: WorkshopPropertyDefinition, range: ClosedRange<Double>) -> Double {
        if let step = definition.step, step.isFinite, step > 0 { return step }
        return definition.fraction ? max((range.upperBound - range.lowerBound) / 100, 0.001) : 1
    }

    private func formattedNumber(_ value: Double, definition: WorkshopPropertyDefinition) -> String {
        let precision = min(6, max(0, definition.precision ?? (definition.fraction ? 2 : 0)))
        return String(format: "%.*f", precision, value)
    }

    private func loadDefinitions(for item: WallpaperItem) async {
        activeItemID = item.id
        isLoading = true
        configurationMessage = nil
        search = ""
        selectedFiles.removeAll()
        guard supportsProperties else { isLoading = false; return }
        let source = item.sourceURL
        guard source.isFileURL else {
            configurationMessage = "远程网页没有可编辑的项目配置。"
            isLoading = false
            return
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory) else {
            definitions = []
            defaults = [:]
            baseline = item.workshopProperties ?? [:]
            values = baseline
            configurationMessage = "壁纸项目文件不可用，无法读取配置。"
            isLoading = false
            return
        }
        let root = isDirectory.boolValue ? source : source.deletingLastPathComponent()
        let manifestURL = root.appendingPathComponent("project.json")
        let manifest = await Task.detached(priority: .utility) {
            try? WorkshopProjectManifest.parse(at: manifestURL)
        }.value
        guard !Task.isCancelled else { return }
        definitions = manifest?.propertyDefinitions ?? []
        guard manifest != nil else {
            defaults = [:]
            baseline = item.workshopProperties ?? [:]
            values = baseline
            configurationMessage = "无法读取项目文件中的 project.json。"
            isLoading = false
            return
        }
        let resolvedDefaults = WorkshopPropertyValues.merging(
            manifestValues: manifest?.propertyValues ?? [:],
            storedDefaults: item.workshopPropertyDefaults ?? [:],
            definitions: definitions
        )
        defaults = resolvedDefaults
        baseline = resolvedDefaults.merging(item.workshopProperties ?? [:]) { _, current in current }
        values = baseline
        if definitions.isEmpty {
            configurationMessage = "项目没有声明可编辑的 general.properties 配置。"
        }
        isLoading = false
    }

    private func resetDraft() {
        values = defaults
        selectedFiles.removeAll()
    }

    private func applyChanges() {
        let targetItem = item
        let targetValues = values
        let targetDefaults = defaults
        let targetSelectedFiles = selectedFiles
        let targetDefinitions = definitions
        Task { @MainActor in
            guard savingItemIDs.insert(targetItem.id).inserted else { return }
            defer { _ = savingItemIDs.remove(targetItem.id) }
            do {
                let updated = try await model.applyWorkshopProperties(
                    for: targetItem,
                    values: targetValues,
                    defaults: targetDefaults,
                    selectedFiles: targetSelectedFiles,
                    definitions: targetDefinitions
                )
                guard activeItemID == targetItem.id else { return }
                baseline = updated.workshopProperties ?? values
                values = baseline
                selectedFiles.removeAll()
            } catch {
                model.lastError = error.localizedDescription
            }
        }
    }

    private func chooseFile(for definition: WorkshopPropertyDefinition) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = definition.normalizedType != "directory"
        panel.canChooseDirectories = definition.normalizedType == "directory"
        panel.allowsMultipleSelection = false
        if definition.normalizedType != "directory" {
            let contentTypes = WorkshopPropertyFileTypes.extensions(for: definition.effectiveFileType)
                .compactMap { UTType(filenameExtension: $0) }
            panel.allowedContentTypes = contentTypes.isEmpty ? [.data] : contentTypes
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        selectedFiles[definition.key] = url
        values[definition.key] = .string(url.lastPathComponent)
    }

    private func resourceName(_ value: WorkshopJSONValue) -> String? {
        guard let path = value.scalarString, !path.isEmpty else { return nil }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.isEmpty ? path : name
    }
}

private struct WorkshopPropertyPreview: NSViewRepresentable {
    let item: WallpaperItem
    let definitions: [WorkshopPropertyDefinition]
    let values: [String: WorkshopJSONValue]

    private var comboOptions: [String: [PreviewComboOption]] {
        Dictionary(
            definitions.filter { $0.normalizedType == "combo" }.map { definition in
                (
                    definition.key,
                    definition.options.map {
                        PreviewComboOption(
                            value: $0.value,
                            label: WorkshopPropertyText.plainText($0.label) ?? $0.label
                        )
                    }
                )
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private struct PreviewComboOption: Encodable, Equatable {
        let value: WorkshopJSONValue
        let label: String
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: WebWallpaperAudioScript.source(initiallyMuted: true, messageToken: UUID().uuidString),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )

        let entry = item.entryURL ?? item.sourceURL
        let root = projectRoot(for: item)
        let servedEntry = LocalWallpaperServer.shared.url(forItem: item)
        let manifest = root.flatMap { try? WorkshopProjectManifest.parse(at: $0.appendingPathComponent("project.json")) }
        let effectiveValues = WorkshopPropertyValues.merging(
            manifestValues: manifest?.propertyValues ?? [:],
            storedDefaults: item.workshopPropertyDefaults ?? [:],
            userValues: values,
            definitions: definitions
        )
        let servedBaseURL: URL? = servedEntry.flatMap { entryURL in
            guard var components = URLComponents(url: entryURL, resolvingAgainstBaseURL: false) else { return nil }
            components.path = "/w/\(item.id.uuidString)/"
            components.query = nil
            components.fragment = nil
            return components.url
        }
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: WallpaperPropertyScript.source(
                    values: effectiveValues,
                    definitions: definitions,
                    projectRoot: root,
                    servedBaseURL: servedBaseURL,
                    initiallyPaused: true
                ),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        webView.setValue(false, forKey: "drawsBackground")
        context.coordinator.allowedHost = (servedEntry ?? entry).host

        if let servedEntry {
            webView.load(URLRequest(url: servedEntry))
        } else if entry.isFileURL, let root {
            webView.loadFileURL(entry, allowingReadAccessTo: root)
        } else if WebWallpaperURL.isValid(entry) {
            webView.load(URLRequest(url: entry))
        }
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let optionsData = try? JSONEncoder().encode(comboOptions)
        let optionsLiteral = optionsData.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        context.coordinator.update(values, comboOptionsLiteral: optionsLiteral, in: webView)
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    private func projectRoot(for item: WallpaperItem) -> URL? {
        guard item.sourceURL.isFileURL else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: item.sourceURL.path, isDirectory: &isDirectory) else { return nil }
        return (isDirectory.boolValue ? item.sourceURL : item.sourceURL.deletingLastPathComponent())
            .standardizedFileURL.resolvingSymlinksInPath()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var allowedHost: String?
        private var isPageReady = false
        private var pendingValues: [String: WorkshopJSONValue]?
        private var pendingComboOptionsLiteral = "{}"
        private var lastValues: [String: WorkshopJSONValue]?

        func update(
            _ values: [String: WorkshopJSONValue],
            comboOptionsLiteral: String,
            in webView: WKWebView
        ) {
            guard values != lastValues || comboOptionsLiteral != pendingComboOptionsLiteral else { return }
            lastValues = values
            pendingValues = values
            pendingComboOptionsLiteral = comboOptionsLiteral
            applyPendingValues(in: webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isPageReady = true
            applyPendingValues(in: webView)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let targetFrame = navigationAction.targetFrame else {
                decisionHandler(.cancel)
                return
            }
            guard targetFrame.isMainFrame else {
                decisionHandler(.allow)
                return
            }
            decisionHandler(navigationAction.request.url?.host == allowedHost ? .allow : .cancel)
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            nil
        }

        private func applyPendingValues(in webView: WKWebView) {
            guard isPageReady, let pendingValues,
                  let data = try? JSONEncoder().encode(pendingValues),
                  let literal = String(data: data, encoding: .utf8),
                  !pendingComboOptionsLiteral.isEmpty else { return }
            let script = """
            (() => {
              const next = \(literal);
              const comboOptions = \(pendingComboOptionsLiteral);
              const properties = window.wallpaperProperty || {};
              for (const [key, value] of Object.entries(next)) {
                if (properties[key]) properties[key].value = value;
                else properties[key] = { value };
                const options = comboOptions[key] || [];
                const selected = options.find(option => JSON.stringify(option.value) === JSON.stringify(value));
                if (selected) properties[key].text = selected.label;
              }
              window.wallpaperProperty = properties;
              const listener = window.wallpaperPropertyListener;
              if (listener && typeof listener.applyUserProperties === "function") {
                listener.applyUserProperties(properties);
              }
            })();
            """
            webView.evaluateJavaScript(script) { result, error in
                if let error {
                    NSLog("WallpaperMac workshop preview property update failed: %@", error.localizedDescription)
                }
            }
        }
    }
}

private enum WorkshopPropertyColorCodec {
    static func color(from value: WorkshopJSONValue) -> Color? {
        guard case .string(let raw) = value else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") {
            var hex = String(text.dropFirst())
            if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
            guard hex.count == 6, let number = UInt32(hex, radix: 16) else { return nil }
            return Color(
                red: Double((number >> 16) & 0xff) / 255,
                green: Double((number >> 8) & 0xff) / 255,
                blue: Double(number & 0xff) / 255
            )
        }
        let components = text.split(whereSeparator: \.isWhitespace).compactMap { Double($0) }
        guard components.count >= 3, components.prefix(3).allSatisfy(\.isFinite) else { return nil }
        let scale = components.prefix(3).max().map { $0 > 1 ? 255.0 : 1.0 } ?? 1
        return Color(
            red: min(1, max(0, components[0] / scale)),
            green: min(1, max(0, components[1] / scale)),
            blue: min(1, max(0, components[2] / scale))
        )
    }

    static func value(_ color: Color, preserving previous: WorkshopJSONValue) -> WorkshopJSONValue {
        guard let nsColor = NSColor(color).usingColorSpace(.deviceRGB) else {
            return .string("1 1 1")
        }
        if case .string(let old) = previous,
           old.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#") {
            let red = Int((nsColor.redComponent * 255).rounded())
            let green = Int((nsColor.greenComponent * 255).rounded())
            let blue = Int((nsColor.blueComponent * 255).rounded())
            return .string(String(format: "#%02X%02X%02X", red, green, blue))
        }
        return .string(String(
            format: "%.6f %.6f %.6f",
            nsColor.redComponent,
            nsColor.greenComponent,
            nsColor.blueComponent
        ))
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
