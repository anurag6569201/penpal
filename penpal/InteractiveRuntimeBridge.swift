import Foundation

enum InteractiveRuntimeBridge {
    static func javaScript(domains: [String], capabilities: [String]) -> String {
        let domainJSON = json(domains)
        let capabilityJSON = json(capabilities)
        return """
        (() => {
          const allowedDomains = new Set(\(domainJSON));
          const allowedCapabilities = new Set(\(capabilityJSON));
          const pending = new Map();
          const asked = new Set();
          const reported = new Set();
          let nextID = 1;
          let reportCount = 0;

          function post(type, value, reason) {
            const id = `runtime-${Date.now()}-${nextID++}`;
            return new Promise((resolve, reject) => {
              pending.set(id, { resolve, reject });
              window.webkit.messageHandlers.penpalRuntime.postMessage({
                id, type, value, reason: String(reason || '').slice(0, 160)
              });
            });
          }

          window.__penpalRuntimeResolve = (id, granted, error) => {
            const item = pending.get(id);
            if (!item) return;
            pending.delete(id);
            if (granted) item.resolve(true);
            else item.reject(new DOMException(error || 'Permission denied', 'NotAllowedError'));
          };

          const runtime = {
            domains: Object.freeze(Array.from(allowedDomains)),
            capabilities: Object.freeze(Array.from(allowedCapabilities)),
            hasDomain(host) {
              return allowedDomains.has(String(host || '').toLowerCase());
            },
            hasCapability(id) {
              return allowedCapabilities.has(String(id || '').toLowerCase());
            },
            async requestDomain(host, reason) {
              host = String(host || '').toLowerCase();
              if (allowedDomains.has(host)) return true;
              const granted = await post('domain', host, reason);
              if (granted) allowedDomains.add(host);
              return granted;
            },
            async requestCapability(id, reason) {
              id = String(id || '').toLowerCase();
              if (allowedCapabilities.has(id)) return true;
              const granted = await post('capability', id, reason);
              if (granted) allowedCapabilities.add(id);
              return granted;
            },
            restart() {
              try {
                window.webkit.messageHandlers.penpalRuntime.postMessage({
                  type: 'restart'
                });
              } catch (_) {}
            }
          };
          Object.defineProperty(window, 'penpal', {
            value: Object.freeze({ runtime: Object.freeze(runtime) }),
            configurable: false,
            writable: false
          });

          const lockMethod = (target, name, fn) => {
            if (!target) return;
            try {
              Object.defineProperty(target, name, {
                value: fn,
                configurable: false,
                writable: false
              });
            } catch (_) {
              try { target[name] = fn; } catch (_) {}
            }
          };

          try {
            const media = navigator.mediaDevices;
            const mediaProto = (typeof MediaDevices !== 'undefined' && MediaDevices.prototype) || null;
            const rawGetUserMedia = (mediaProto && mediaProto.getUserMedia)
              || (media && media.getUserMedia) || null;
            if (rawGetUserMedia) {
              const wrappedGetUserMedia = async function(constraints) {
                if (constraints && constraints.video) {
                  await runtime.requestCapability('camera', 'Use video in this block');
                }
                if (constraints && constraints.audio) {
                  await runtime.requestCapability('microphone', 'Use audio in this block');
                }
                return rawGetUserMedia.call(this || media, constraints);
              };
              if (mediaProto) lockMethod(mediaProto, 'getUserMedia', wrappedGetUserMedia);
              if (media) lockMethod(media, 'getUserMedia', wrappedGetUserMedia.bind(media));
            }
          } catch (_) {}

          try {
            const clipboard = navigator.clipboard;
            const clipProto = (typeof Clipboard !== 'undefined' && Clipboard.prototype) || null;
            const rawReadText = (clipProto && clipProto.readText)
              || (clipboard && clipboard.readText) || null;
            if (rawReadText) {
              const wrappedReadText = async function() {
                await runtime.requestCapability('clipboard.read', 'Read clipboard text');
                return rawReadText.call(this || clipboard);
              };
              if (clipProto) lockMethod(clipProto, 'readText', wrappedReadText);
              if (clipboard) lockMethod(clipboard, 'readText', wrappedReadText.bind(clipboard));
            }
            const rawRead = (clipProto && clipProto.read)
              || (clipboard && clipboard.read) || null;
            if (rawRead) {
              const wrappedRead = async function() {
                await runtime.requestCapability('clipboard.read', 'Read clipboard data');
                return rawRead.call(this || clipboard);
              };
              if (clipProto) lockMethod(clipProto, 'read', wrappedRead);
              if (clipboard) lockMethod(clipboard, 'read', wrappedRead.bind(clipboard));
            }
            const rawWriteText = (clipProto && clipProto.writeText)
              || (clipboard && clipboard.writeText) || null;
            if (rawWriteText) {
              const wrappedWriteText = async function(value) {
                await runtime.requestCapability('clipboard.write', 'Copy text from this block');
                return rawWriteText.call(this || clipboard, value);
              };
              if (clipProto) lockMethod(clipProto, 'writeText', wrappedWriteText);
              if (clipboard) lockMethod(clipboard, 'writeText', wrappedWriteText.bind(clipboard));
            }
            const rawWrite = (clipProto && clipProto.write)
              || (clipboard && clipboard.write) || null;
            if (rawWrite) {
              const wrappedWrite = async function(data) {
                await runtime.requestCapability('clipboard.write', 'Copy data from this block');
                return rawWrite.call(this || clipboard, data);
              };
              if (clipProto) lockMethod(clipProto, 'write', wrappedWrite);
              if (clipboard) lockMethod(clipboard, 'write', wrappedWrite.bind(clipboard));
            }
          } catch (_) {}

          try {
            const geo = navigator.geolocation;
            const geoProto = (typeof Geolocation !== 'undefined' && Geolocation.prototype) || null;
            const rawGetPosition = (geoProto && geoProto.getCurrentPosition)
              || (geo && geo.getCurrentPosition) || null;
            if (rawGetPosition) {
              const wrappedGetPosition = function(success, failure, options) {
                const receiver = this || geo;
                runtime.requestCapability('location', 'Use location in this block')
                  .then(() => rawGetPosition.call(receiver, success, failure, options))
                  .catch(error => { if (failure) failure(error); });
              };
              if (geoProto) lockMethod(geoProto, 'getCurrentPosition', wrappedGetPosition);
              if (geo) lockMethod(geo, 'getCurrentPosition', wrappedGetPosition.bind(geo));
            }
            const rawWatchPosition = (geoProto && geoProto.watchPosition)
              || (geo && geo.watchPosition) || null;
            const rawClearWatch = (geoProto && geoProto.clearWatch)
              || (geo && geo.clearWatch) || null;
            if (rawWatchPosition) {
              let syntheticWatchID = -1;
              const cancelledWatches = new Set();
              const activeWatches = new Map();
              const wrappedWatchPosition = function(success, failure, options) {
                const receiver = this || geo;
                const token = syntheticWatchID--;
                runtime.requestCapability('location', 'Use location in this block')
                  .then(() => {
                    if (cancelledWatches.has(token)) {
                      cancelledWatches.delete(token);
                      return;
                    }
                    const realID = rawWatchPosition.call(receiver, success, failure, options);
                    activeWatches.set(token, realID);
                  })
                  .catch(error => {
                    cancelledWatches.delete(token);
                    if (failure) failure(error);
                  });
                return token;
              };
              const wrappedClearWatch = function(id) {
                const receiver = this || geo;
                if (activeWatches.has(id)) {
                  const realID = activeWatches.get(id);
                  activeWatches.delete(id);
                  if (rawClearWatch) rawClearWatch.call(receiver, realID);
                } else if (typeof id === 'number' && id < 0) {
                  cancelledWatches.add(id);
                } else if (rawClearWatch) {
                  rawClearWatch.call(receiver, id);
                }
              };
              if (geoProto) {
                lockMethod(geoProto, 'watchPosition', wrappedWatchPosition);
                lockMethod(geoProto, 'clearWatch', wrappedClearWatch);
              }
              if (geo) {
                lockMethod(geo, 'watchPosition', wrappedWatchPosition.bind(geo));
                lockMethod(geo, 'clearWatch', wrappedClearWatch.bind(geo));
              }
            }
          } catch (_) {}

          document.addEventListener('securitypolicyviolation', event => {
            try {
              const url = new URL(event.blockedURI);
              if (url.protocol !== 'https:' && url.protocol !== 'wss:') return;
              const host = url.hostname.toLowerCase();
              if (!host || allowedDomains.has(host) || asked.has(host)) return;
              asked.add(host);
              runtime.requestDomain(
                host,
                `Allow a resource blocked by ${event.violatedDirective}`
              ).catch(() => {});
            } catch (_) {}
          });

          function cleanSource(value) {
            try {
              const url = new URL(String(value || ''), location.href);
              if (url.protocol === 'http:' || url.protocol === 'https:') {
                return `${url.origin}${url.pathname}`.slice(0, 300);
              }
            } catch (_) {}
            return String(value || '').split('?')[0].slice(0, 300);
          }

          function report(kind, message, source, line, column) {
            if (reportCount >= 8) return;
            message = String(message || 'Unknown runtime failure')
              .replace(/https?:\\/\\/[^\\s"'<>]+/g, value => cleanSource(value))
              .slice(0, 400);
            const diagnostic = {
              kind: String(kind || 'runtime').slice(0, 40),
              message,
              source: cleanSource(source),
              line: Number.isFinite(Number(line)) ? Number(line) : null,
              column: Number.isFinite(Number(column)) ? Number(column) : null
            };
            const fingerprint = `${diagnostic.kind}|${diagnostic.message}|${diagnostic.source}|${diagnostic.line}`;
            if (reported.has(fingerprint)) return;
            reported.add(fingerprint);
            reportCount += 1;
            try {
              window.webkit.messageHandlers.penpalRuntime.postMessage({
                type: 'diagnostic',
                value: JSON.stringify(diagnostic)
              });
            } catch (_) {}
          }

          function safeExceptionMessage(error, fallback) {
            const name = error && error.name ? String(error.name) : 'Error';
            const technical = new Set([
              'ReferenceError', 'TypeError', 'SyntaxError', 'RangeError',
              'URIError', 'EvalError', 'CompileError', 'LinkError', 'RuntimeError'
            ]);
            if (!technical.has(name)) return `${name}: ${fallback}`;
            return `${name}: ${String(error && error.message || fallback)}`;
          }

          window.addEventListener('error', event => {
            const target = event.target;
            if (target && target !== window) {
              const source = target.src || target.href || '';
              report(
                'resource',
                `Failed to load ${String(target.tagName || 'resource').toLowerCase()}`,
                source,
                null,
                null
              );
              return;
            }
            report(
              'javascript',
              safeExceptionMessage(event.error, event.message || 'Runtime exception'),
              event.filename,
              event.lineno,
              event.colno
            );
          }, true);

          window.addEventListener('unhandledrejection', event => {
            const reason = event.reason;
            const name = reason && reason.name ? String(reason.name) : '';
            if (name === 'NotAllowedError' || name === 'AbortError') return;
            report(
              'promise',
              safeExceptionMessage(reason, 'Unhandled promise rejection'),
              '',
              null,
              null
            );
          });

          setInterval(() => {
            try {
              window.webkit.messageHandlers.penpalRuntime.postMessage({
                type: 'heartbeat', value: String(Date.now())
              });
            } catch (_) {}
          }, 2000);
        })();
        """
    }

    private static func json(_ values: [String]) -> String {
        guard let data = try? JSONEncoder().encode(values),
              let string = String(data: data, encoding: .utf8) else { return "[]" }
        return string
    }
}
