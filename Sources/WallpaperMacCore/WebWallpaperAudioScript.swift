import Foundation

public enum WebWallpaperAudioScript {
    public static let nativeMuteFunctionName = "__wallpaperMacSetAudioMuted"

    public static func source(initiallyMuted: Bool, messageToken: String) -> String {
        let tokenData = try? JSONEncoder().encode(messageToken)
        let tokenLiteral = tokenData.flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
        let initialMutedLiteral = initiallyMuted ? "true" : "false"

        return #"""
        (() => {
          const token = \#(tokenLiteral);
          const state = { muted: \#(initialMutedLiteral) };
          const nativeMuteFunction = "\#(nativeMuteFunctionName)";
          const weakReferencesAvailable = typeof WeakRef === "function";
          const mediaPreferences = new WeakMap();
          const mediaReferences = new Set();
          const contextGains = new WeakMap();
          const contextReferences = new Set();
          const masterGains = new WeakSet();
          const observedRoots = new Set();

          const mediaPrototype = typeof HTMLMediaElement === "undefined"
            ? null
            : HTMLMediaElement.prototype;
          const mutedDescriptor = mediaPrototype
            ? Object.getOwnPropertyDescriptor(mediaPrototype, "muted")
            : null;

          function rememberMedia(media, requestedMuted) {
            if (!mutedDescriptor || !mutedDescriptor.get || !mutedDescriptor.set) return;
            if (!mediaPreferences.has(media)) {
              mediaPreferences.set(media, Boolean(mutedDescriptor.get.call(media)));
              mediaReferences.add(weakReferencesAvailable ? new WeakRef(media) : media);
            }
            if (requestedMuted !== undefined) {
              mediaPreferences.set(media, Boolean(requestedMuted));
            }
            mutedDescriptor.set.call(media, state.muted || mediaPreferences.get(media));
          }

          function applyAllMedia() {
            for (const reference of mediaReferences) {
              const media = weakReferencesAvailable ? reference.deref() : reference;
              if (!media) {
                mediaReferences.delete(reference);
              } else {
                rememberMedia(media);
              }
            }
          }

          if (mutedDescriptor && mutedDescriptor.get && mutedDescriptor.set) {
            try {
              Object.defineProperty(mediaPrototype, "muted", {
                configurable: mutedDescriptor.configurable,
                enumerable: mutedDescriptor.enumerable,
                get: mutedDescriptor.get,
                set(value) {
                  rememberMedia(this, Boolean(value));
                }
              });

              const playDescriptor = Object.getOwnPropertyDescriptor(mediaPrototype, "play");
              if (playDescriptor && typeof playDescriptor.value === "function") {
                const nativePlay = playDescriptor.value;
                Object.defineProperty(mediaPrototype, "play", {
                  ...playDescriptor,
                  value: function (...args) {
                    rememberMedia(this);
                    return nativePlay.apply(this, args);
                  }
                });
              }
            } catch (_) {}
          }

          const audioNodePrototype = typeof AudioNode === "undefined" ? null : AudioNode.prototype;
          const connectDescriptor = audioNodePrototype
            ? Object.getOwnPropertyDescriptor(audioNodePrototype, "connect")
            : null;

          if (connectDescriptor && typeof connectDescriptor.value === "function") {
            const nativeConnect = connectDescriptor.value;

            function masterGainFor(context) {
              const existing = contextGains.get(context);
              if (existing) return existing;
              if (!context.destination || typeof context.createGain !== "function") return null;

              try {
                const gain = context.createGain();
                if (!gain || !gain.gain) return null;
                gain.gain.value = state.muted ? 0 : 1;
                masterGains.add(gain);
                nativeConnect.call(gain, context.destination);
                const record = { context, gain };
                contextGains.set(context, record);
                contextReferences.add(weakReferencesAvailable ? new WeakRef(record) : record);
                return record;
              } catch (_) {
                return null;
              }
            }

            try {
              Object.defineProperty(audioNodePrototype, "connect", {
                ...connectDescriptor,
                value: function (destination, ...args) {
                  const context = this.context;
                  if (context && destination === context.destination && !masterGains.has(this)) {
                    const record = masterGainFor(context);
                    if (record) {
                      nativeConnect.call(this, record.gain, ...args);
                      return destination;
                    }
                  }
                  return nativeConnect.call(this, destination, ...args);
                }
              });
            } catch (_) {}
          }

          function applyContextMuteState() {
            for (const reference of contextReferences) {
              const record = weakReferencesAvailable ? reference.deref() : reference;
              if (!record) {
                contextReferences.delete(reference);
              } else {
                record.gain.gain.value = state.muted ? 0 : 1;
              }
            }
          }

          function sendMuteStateToFrames() {
            for (const root of observedRoots) {
              if (!root.querySelectorAll) continue;
              root.querySelectorAll("iframe,frame").forEach(frame => {
                try {
                  frame.contentWindow?.postMessage({ wallpaperMacAudioToken: token, muted: state.muted }, "*");
                } catch (_) {}
              });
            }
          }

          function setMuted(muted, propagate = true) {
            state.muted = Boolean(muted);
            applyAllMedia();
            applyContextMuteState();
            if (propagate) sendMuteStateToFrames();
          }

          function scanRoot(root) {
            if (!root || !root.querySelectorAll) return;
            if (typeof HTMLMediaElement !== "undefined" && root instanceof HTMLMediaElement) {
              rememberMedia(root);
            }
            root.querySelectorAll("audio,video").forEach(media => rememberMedia(media));
            root.querySelectorAll("iframe,frame").forEach(frame => {
              try {
                frame.contentWindow?.postMessage({ wallpaperMacAudioToken: token, muted: state.muted }, "*");
              } catch (_) {}
            });
          }

          const observer = typeof MutationObserver === "undefined"
            ? null
            : new MutationObserver(records => {
                records.forEach(record => record.addedNodes.forEach(scanRoot));
              });

          function observeRoot(root) {
            if (!root || observedRoots.has(root)) return;
            observedRoots.add(root);
            try {
              observer?.observe(root, { childList: true, subtree: true });
            } catch (_) {}
            scanRoot(root);
          }

          if (typeof Element !== "undefined" && Element.prototype.attachShadow) {
            const nativeAttachShadow = Element.prototype.attachShadow;
            try {
              Element.prototype.attachShadow = function (...args) {
                const root = nativeAttachShadow.apply(this, args);
                observeRoot(root);
                return root;
              };
            } catch (_) {}
          }

          if (typeof document !== "undefined") {
            observeRoot(document);
            document.addEventListener("play", event => {
              if (typeof HTMLMediaElement !== "undefined" && event.target instanceof HTMLMediaElement) {
                rememberMedia(event.target);
              }
            }, true);
            document.addEventListener("load", event => {
              const frame = event.target;
              if (frame && (frame.tagName === "IFRAME" || frame.tagName === "FRAME")) {
                try {
                  frame.contentWindow?.postMessage({ wallpaperMacAudioToken: token, muted: state.muted }, "*");
                } catch (_) {}
              }
            }, true);
          }

          window.addEventListener("message", event => {
            if (event.source !== window.parent || !event.data || event.data.wallpaperMacAudioToken !== token) return;
            setMuted(event.data.muted, true);
          });

          Object.defineProperty(window, nativeMuteFunction, {
            configurable: false,
            enumerable: false,
            writable: false,
            value: muted => setMuted(muted, true)
          });
        })();
        """#
    }
}
