import Foundation
import Combine
import WebKit

final class BridgeState: ObservableObject {
    static let shared = BridgeState()

    @Published var scanRequest = 0
    @Published var galleryRequest = 0
    @Published var fileRequest = 0
    @Published var reloadToken = 0
    @Published var lockVersion = 0
    @Published var toast: String?
    @Published var targetURL: URL?

    @Published var lockEnabled: Bool {
        didSet { UserDefaults.standard.set(lockEnabled, forKey: "lockEnabled") }
    }

    var lockLabel: String { lockEnabled ? "开" : "关" }

    private init() {
        lockEnabled = UserDefaults.standard.bool(forKey: "lockEnabled")
    }

    func notify(_ text: String) {
        DispatchQueue.main.async { self.toast = text }
    }
}

final class CoolBoatBridge: NSObject, WKScriptMessageHandler {
    weak var webView: WKWebView?

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }

        if action == "sshCall" {
            let cmd = body["cmd"] as? String ?? ""
            let payload = body["payload"] as? String ?? "{}"
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let (cb, json) = SshManager.shared.handle(cmd: cmd, payload: payload)
                let script = "window.__sshCb && window.__sshCb(\(CoolBoatBridge.jsString(cb)), \(CoolBoatBridge.jsString(json)));"
                DispatchQueue.main.async {
                    self?.webView?.evaluateJavaScript(script, completionHandler: nil)
                }
            }
            return
        }

        DispatchQueue.main.async {
            switch action {
            case "scan":
                BridgeState.shared.scanRequest += 1
            case "gallery":
                BridgeState.shared.galleryRequest += 1
            case "files":
                BridgeState.shared.fileRequest += 1
            case "lock":
                BridgeState.shared.lockEnabled.toggle()
                BridgeState.shared.lockVersion += 1
                BridgeState.shared.notify("指纹锁已\(BridgeState.shared.lockEnabled ? "开启" : "关闭")")
            default:
                break
            }
        }
    }

    /// 把任意字符串安全转成 JavaScript 字符串字面量
    static func jsString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5c: out += "\\\\"
            case 0x0a: out += "\\n"
            case 0x0d: out += "\\r"
            case 0x09: out += "\\t"
            case 0..<0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    static func makeUserScript() -> WKUserScript {
        let source = """
        (function () {
          function send(action) {
            try { webkit.messageHandlers.coolboat.postMessage({ action: action }); } catch (e) {}
          }
          window.__cbLockLabel = '关';
          window.CoolBoat = {
            scan: function () { send('scan'); },
            scanGallery: function () { send('gallery'); },
            pickFiles: function () { send('files'); },
            toggleLock: function () { send('lock'); },
            lockLabel: function () { return window.__cbLockLabel || '关'; },
            sshCall: function (action, payload) {
              try {
                webkit.messageHandlers.coolboat.postMessage({
                  action: 'sshCall', cmd: action, payload: payload || '{}'
                });
              } catch (e) {
                if (window.__sshCb) {
                  var id = (payload && JSON.parse(payload)._cb) || '';
                  window.__sshCb(id, { ok: false, error: '桥接调用失败' });
                }
              }
            }
          };
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }
}
