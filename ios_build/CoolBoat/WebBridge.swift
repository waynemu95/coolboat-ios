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
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }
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
            lockLabel: function () { return window.__cbLockLabel || '关'; }
          };
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }
}
