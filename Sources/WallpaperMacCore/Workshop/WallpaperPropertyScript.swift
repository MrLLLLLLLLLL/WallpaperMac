import Foundation

/// Implements the subset of Wallpaper Engine's web property runtime used by
/// Workshop projects, including file and directory properties.
public enum WallpaperPropertyScript {
    public static let nativePausedFunctionName = "__wallpaperMacSetPaused"

    public static func pausedCommand(isPaused: Bool) -> String {
        "window.\(nativePausedFunctionName) && window.\(nativePausedFunctionName)(\(isPaused ? "true" : "false"));"
    }

    private struct DirectoryPayload: Encodable {
        let mode: String
        let files: [String]
    }

    private struct ComboOptionPayload: Encodable {
        let label: String
        let value: WorkshopJSONValue
    }

    private struct Payload: Encodable {
        let values: [String: WorkshopJSONValue]
        let directories: [String: DirectoryPayload]
        let comboOptions: [String: [ComboOptionPayload]]
        let projectRoot: String?
        let servedBaseURL: String?
    }

    public static func source(
        values: [String: WorkshopJSONValue],
        definitions: [WorkshopPropertyDefinition] = [],
        projectRoot: URL? = nil,
        servedBaseURL: URL? = nil,
        initiallyPaused: Bool = false
    ) -> String {
        let root = projectRoot?.standardizedFileURL.resolvingSymlinksInPath()
        var runtimeValues = WorkshopPropertyValues.merging(
            manifestValues: values,
            definitions: definitions
        )
        var directories: [String: DirectoryPayload] = [:]

        for definition in definitions {
            switch definition.normalizedType {
            case "file":
                runtimeValues[definition.key] = runtimeFileValue(
                    runtimeValues[definition.key], root: root
                )
            case "directory":
                let resolved = resolvedPropertyURL(runtimeValues[definition.key], root: root)
                runtimeValues[definition.key] = .string(resolved.map(enginePath) ?? "")
                let files = resolved.map {
                    directoryFiles(in: $0, fileType: definition.fileType, root: root)
                } ?? []
                let mode = definition.directoryMode == "fetchall" ? "fetchall" : "ondemand"
                directories[definition.key] = DirectoryPayload(mode: mode, files: files)
            default:
                break
            }
        }

        let comboOptions = Dictionary(
            definitions.filter { $0.normalizedType == "combo" }.map { definition in
                (definition.key, definition.options.map {
                    ComboOptionPayload(label: WorkshopPropertyText.plainText($0.label) ?? $0.label, value: $0.value)
                })
            },
            uniquingKeysWith: { first, _ in first }
        )
        let payload = Payload(
            values: runtimeValues,
            directories: directories,
            comboOptions: comboOptions,
            projectRoot: root?.path,
            servedBaseURL: servedBaseURL?.absoluteString
        )
        let data = (try? JSONEncoder.sorted.encode(payload)) ?? Data("{}".utf8)
        let literal = String(data: data, encoding: .utf8) ?? "{}"
        let initialPausedLiteral = initiallyPaused ? "true" : "false"

        return #"""
        (() => {
          const config = \#(literal);
          const pausedState = { value: \#(initialPausedLiteral) };
          const notifiedPauseState = new WeakMap();
          window.wallpaperEngine_paused = pausedState.value;
          const rawValues = config.values || {};
          const properties = Object.fromEntries(Object.entries(rawValues).map(([key, value]) => {
            const property = { value };
            const options = config.comboOptions && config.comboOptions[key];
            if (options) {
              const selected = options.find(option => JSON.stringify(option.value) === JSON.stringify(value));
              if (selected) property.text = selected.label;
            }
            return [key, property];
          }));
          window.wallpaperProperty = properties;

          function servedURL(value) {
            if (typeof value !== "string" || !config.projectRoot || !config.servedBaseURL
                || !/^file:\/\//i.test(value)) return value;
            let path = value.replace(/^file:\/\/+/, "/");
            try { path = decodeURIComponent(path); } catch (_) {}
            path = path.replace(/^\/{2,}/, "/");
            const root = config.projectRoot.replace(/\/+$/, "");
            if (path !== root && !path.startsWith(root + "/")) return value;
            const relative = path === root ? "" : path.slice(root.length + 1);
            const encoded = relative.split("/").map(encodeURIComponent).join("/");
            return config.servedBaseURL + encoded;
          }

          function rewriteCSS(value) {
            return String(value).replace(/url\(\s*(['"])(file:\/\/.*?)\1\s*\)/gi, (match, quote, path) => {
              return "url(" + quote + servedURL(path) + quote + ")";
            }).replace(/file:\/\/+[^\s'")]+/gi, match => servedURL(match));
          }

          function patchURLSetter(typeName, propertyName) {
            const Type = window[typeName];
            if (!Type || !Type.prototype) return;
            const descriptor = Object.getOwnPropertyDescriptor(Type.prototype, propertyName);
            if (!descriptor || !descriptor.set || descriptor.configurable === false) return;
            try {
              Object.defineProperty(Type.prototype, propertyName, {
                configurable: descriptor.configurable,
                enumerable: descriptor.enumerable,
                get: descriptor.get,
                set(value) { return descriptor.set.call(this, servedURL(value)); }
              });
            } catch (_) {}
          }

          patchURLSetter("HTMLImageElement", "src");
          patchURLSetter("HTMLMediaElement", "src");
          patchURLSetter("HTMLSourceElement", "src");
          patchURLSetter("HTMLLinkElement", "href");
          if (typeof window.Audio === "function") {
            const NativeAudio = window.Audio;
            const CompatibleAudio = function(source) {
              return arguments.length ? new NativeAudio(servedURL(String(source))) : new NativeAudio();
            };
            CompatibleAudio.prototype = NativeAudio.prototype;
            try { Object.setPrototypeOf(CompatibleAudio, NativeAudio); } catch (_) {}
            window.Audio = CompatibleAudio;
          }

          if (window.Element && window.Element.prototype) {
            const originalSetAttribute = window.Element.prototype.setAttribute;
            if (typeof originalSetAttribute === "function") {
              window.Element.prototype.setAttribute = function(name, value) {
                const attribute = String(name).toLowerCase();
                if (attribute === "src" || attribute === "href") value = servedURL(String(value));
                if (attribute === "style") value = rewriteCSS(value);
                return originalSetAttribute.call(this, name, value);
              };
            }
          }

          if (window.CSSStyleDeclaration && window.CSSStyleDeclaration.prototype) {
            const stylePrototype = window.CSSStyleDeclaration.prototype;
            const originalSetProperty = stylePrototype.setProperty;
            if (typeof originalSetProperty === "function") {
              stylePrototype.setProperty = function(name, value, priority) {
                return originalSetProperty.call(this, name, rewriteCSS(value), priority);
              };
            }
            ["background", "backgroundImage", "listStyle", "listStyleImage", "borderImage", "mask", "maskImage", "content", "cursor"].forEach(name => {
              const descriptor = Object.getOwnPropertyDescriptor(stylePrototype, name);
              if (!descriptor || !descriptor.set || descriptor.configurable === false) return;
              try {
                Object.defineProperty(stylePrototype, name, {
                  configurable: descriptor.configurable,
                  enumerable: descriptor.enumerable,
                  get: descriptor.get,
                  set(value) { return descriptor.set.call(this, rewriteCSS(value)); }
                });
              } catch (_) {}
            });
            const cssText = Object.getOwnPropertyDescriptor(stylePrototype, "cssText");
            if (cssText && cssText.set && cssText.configurable !== false) {
              try {
                Object.defineProperty(stylePrototype, "cssText", {
                  configurable: cssText.configurable,
                  enumerable: cssText.enumerable,
                  get: cssText.get,
                  set(value) { return cssText.set.call(this, rewriteCSS(value)); }
                });
              } catch (_) {}
            }
          }

          if (typeof window.fetch === "function") {
            const originalFetch = window.fetch;
            window.fetch = function(input, init) {
              if (typeof input === "string") return originalFetch.call(this, servedURL(input), init);
              if (input && typeof input.url === "string" && input.url.startsWith("file:")) {
                try { return originalFetch.call(this, new Request(servedURL(input.url), input), init); }
                catch (_) {}
              }
              return originalFetch.call(this, input, init);
            };
          }

          if (window.XMLHttpRequest && window.XMLHttpRequest.prototype) {
            const originalOpen = window.XMLHttpRequest.prototype.open;
            if (typeof originalOpen === "function") {
              window.XMLHttpRequest.prototype.open = function(method, url) {
                const args = Array.prototype.slice.call(arguments);
                args[1] = servedURL(String(url));
                return originalOpen.apply(this, args);
              };
            }
          }

          const deliveredDirectories = new WeakMap();
          function deliverDirectories(target) {
            const previousByKey = deliveredDirectories.get(target) || {};
            const nextByKey = {};
            Object.entries(config.directories || {}).forEach(([key, directory]) => {
              if (directory.mode !== "fetchall") return;
              const next = directory.files || [];
              const previous = previousByKey[key] || [];
              const added = next.filter(path => !previous.includes(path));
              const removed = previous.filter(path => !next.includes(path));
              try {
                if (removed.length && typeof target.userDirectoryFilesRemoved === "function") {
                  target.userDirectoryFilesRemoved(key, removed);
                }
                if (added.length && typeof target.userDirectoryFilesAddedOrChanged === "function") {
                  target.userDirectoryFilesAddedOrChanged(key, added);
                }
              } catch (error) { console.error(error); }
              nextByKey[key] = next.slice();
            });
            deliveredDirectories.set(target, nextByKey);
          }

          const applied = new WeakSet();
          let listener = window.wallpaperPropertyListener;
          function notifyPaused(target) {
            if (!target || typeof target.setPaused !== "function" || document.readyState === "loading") return;
            if (notifiedPauseState.has(target) && notifiedPauseState.get(target) === pausedState.value) return;
            try {
              target.setPaused(pausedState.value);
              notifiedPauseState.set(target, pausedState.value);
            } catch (error) { console.error(error); }
          }

          Object.defineProperty(window, "\#(nativePausedFunctionName)", {
            configurable: false,
            enumerable: false,
            writable: false,
            value: function(isPaused) {
              pausedState.value = Boolean(isPaused);
              window.wallpaperEngine_paused = pausedState.value;
              notifyPaused(listener);
            }
          });

          function apply(target) {
            if (!target || (typeof target !== "object" && typeof target !== "function") || applied.has(target)) return;
            if (document && document.readyState === "loading") return;
            try {
              if (typeof target.applyUserProperties === "function") target.applyUserProperties(properties);
              deliverDirectories(target);
              notifyPaused(target);
              applied.add(target);
            } catch (error) { console.error(error); }
          }

          window.wallpaperRequestRandomFileForProperty = function(propertyName, callback) {
            const directory = config.directories && config.directories[propertyName];
            if (typeof callback !== "function") return;
            const files = directory && directory.files ? directory.files : [];
            const file = files.length ? files[Math.floor(Math.random() * files.length)] : "";
            callback(propertyName, file);
          };

          try {
            Object.defineProperty(window, "wallpaperPropertyListener", {
              configurable: true,
              enumerable: true,
              get() { return listener; },
              set(value) {
                listener = value;
                apply(value);
              }
            });
          } catch (_) {}

          if (document && typeof document.addEventListener === "function") {
            document.addEventListener("DOMContentLoaded", () => apply(listener), { once: true });
          }
          if (window.addEventListener) window.addEventListener("load", () => apply(listener), { once: true });
          apply(listener);
        })();
        """#
    }

    private static func runtimeFileValue(_ value: WorkshopJSONValue?, root: URL?) -> WorkshopJSONValue {
        guard case .string(let raw)? = value, !raw.isEmpty else { return .string("") }
        if let root {
            guard let resolved = resolvedPropertyURL(value, root: root) else { return .string("") }
            return .string(enginePath(resolved))
        }
        return .string(raw.hasPrefix("/") ? String(raw.dropFirst()) : raw)
    }

    private static func resolvedPropertyURL(_ value: WorkshopJSONValue?, root: URL?) -> URL? {
        guard let root, case .string(let raw)? = value, !raw.isEmpty else { return nil }
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        let candidate: URL
        if normalized.lowercased().hasPrefix("file://"),
           let fileURL = URL(string: normalized), fileURL.isFileURL {
            candidate = fileURL
        } else if normalized.hasPrefix("/") {
            candidate = URL(fileURLWithPath: normalized)
        } else {
            candidate = root.appendingPathComponent(normalized)
        }
        let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard resolved.path.hasPrefix(rootPath),
              FileManager.default.fileExists(atPath: resolved.path) else { return nil }
        return resolved
    }

    private static func enginePath(_ url: URL) -> String {
        let path = url.path
        return path.hasPrefix("/") ? String(path.dropFirst()) : path
    }

    private static func directoryFiles(in directory: URL, fileType: String?, root: URL?) -> [String] {
        guard let root,
              (try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isDirectory) == true,
              let enumerator = FileManager.default.enumerator(
                  at: directory,
                  includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                  options: [.skipsHiddenFiles]
              ) else { return [] }

        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        var files: [String] = []
        for case let candidate as URL in enumerator {
            guard let attributes = try? candidate.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  attributes.isDirectory != true,
                  attributes.isSymbolicLink != true else { continue }
            let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(rootPath),
                  WorkshopPropertyFileTypes.supports(
                    extension: resolved.pathExtension,
                    fileType: fileType
                  ) else { continue }
            files.append(enginePath(resolved))
        }
        return files.sorted()
    }
}

private extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}
