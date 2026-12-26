import SwiftUI
import UIKit
import Foundation
import WebKit
import LocalAuthentication

struct WebPanel: UIViewRepresentable {
    @Binding var url: URL?
    @Binding var reloadToken: Int
    let bridge: CoolBoatBridge

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        let content = WKUserContentController()
        content.add(bridge, name: "coolboat")
        content.addUserScript(CoolBoatBridge.makeUserScript())
        config.userContentController = content
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.allowsBackForwardNavigationGestures = true
        // 台前调度下窗口可任意缩放，交给 Auto Layout 自适应，不固定尺寸。
        web.translatesAutoresizingMaskIntoConstraints = false
        bridge.webView = web
        SshManager.shared.outputHandler = { [weak web] text in
            let script = "window.__sshOutput && window.__sshOutput(\(CoolBoatBridge.jsString(text)));"
            DispatchQueue.main.async { web?.evaluateJavaScript(script, completionHandler: nil) }
        }
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        if let url, context.coordinator.lastLoaded != url {
            context.coordinator.lastLoaded = url
            web.load(URLRequest(url: url))
        }
        if context.coordinator.lastReload != reloadToken {
            context.coordinator.lastReload = reloadToken
            web.reload()
        }
        if context.coordinator.lastLock != BridgeState.shared.lockVersion {
            context.coordinator.lastLock = BridgeState.shared.lockVersion
            web.evaluateJavaScript("window.__cbLockLabel = '\(BridgeState.shared.lockLabel)';",
                                   completionHandler: nil)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastReload = 0
        var lastLock = 0
        var lastLoaded: URL?

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            let label = BridgeState.shared.lockLabel
            webView.evaluateJavaScript("window.__cbLockLabel = '\(label)';", completionHandler: nil)
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            // 只允许本机/局域网地址，避免扫码后跳到公网站点。
            if let url = navigationAction.request.url, let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                decisionHandler(.allow)
            } else if navigationAction.navigationType == .linkActivated {
                decisionHandler(.cancel)
            } else {
                decisionHandler(.allow)
            }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var server: HttpServer
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var bridge = BridgeState.shared
    @State private var showScanner = false
    @State private var showGallery = false
    @State private var showFiles = false
    @State private var unlocked = false
    @State private var webBridge = CoolBoatBridge()

    private var homeURL: URL { URL(string: "http://127.0.0.1:\(server.port)/")! }

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                header
                Divider()
                WebPanel(url: $bridge.targetURL, reloadToken: $bridge.reloadToken, bridge: webBridge)
                    .id(server.port)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .onAppear {
                server.start()
                LibraryStore.shared.importInbox()
                if bridge.targetURL == nil { bridge.targetURL = homeURL }
                unlockIfNeeded()
            }
            .onChange(of: server.port) { newPort in
                if let current = bridge.targetURL, current.host == "127.0.0.1" {
                    bridge.targetURL = URL(string: "http://127.0.0.1:\(newPort)\(current.path)")
                }
            }
            .sheet(isPresented: $showScanner) {
                ScannerView { value in
                    showScanner = false
                    handleScan(value)
                }
            }
            .sheet(isPresented: $showGallery) {
                QRPicker { value in handleScan(value) }
            }
            .sheet(isPresented: $showFiles) {
                BookFilePicker { urls in
                    showFiles = false
                    sendFiles(urls)
                }
            }

            if bridge.lockEnabled && !unlocked {
                lockOverlay
            }
            if let toast = bridge.toast {
                Text(toast)
                    .font(.footnote.weight(.medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.82))
                    .cornerRadius(12)
                    .padding(.bottom, 26)
                    .transition(.move(edge: .bottom))
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) { bridge.toast = nil }
                    }
            }
        }
        .onReceive(bridge.$scanRequest) { value in
            if value > 0 { showScanner = true }
        }
        .onReceive(bridge.$galleryRequest) { value in
            if value > 0 { showGallery = true }
        }
        .onReceive(bridge.$fileRequest) { value in
            if value > 0 { showFiles = true }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text("谝寒船").font(.system(size: 16, weight: .bold))
                    Text("CoolBoat").font(.system(size: 11, weight: .semibold)).foregroundColor(.secondary)
                }
                HStack(spacing: 4) {
                    Circle().fill(server.running ? Color.green : Color.gray).frame(width: 7, height: 7)
                    Text(server.status).font(.system(size: 10)).foregroundColor(.secondary)
                    Text(LocalNetwork.preferredIP() ?? "无局域网地址")
                        .font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            // 台前调度窗口可窄至 320pt，宽/窄两档自适应，避免顶栏挤压换行。
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    if UIDevice.current.userInterfaceIdiom == .pad {
                        Button(action: { openWindow() }) {
                            Label("新窗口", systemImage: "rectangle.split.2x1")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                    }
                    Button(action: copyAddress) {
                        Label("复制地址", systemImage: "doc.on.doc")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    Button(action: { server.running ? server.stop() : server.start() }) {
                        Image(systemName: server.running ? "stop.circle" : "play.circle")
                            .font(.system(size: 20))
                    }
                }
                HStack(spacing: 6) {
                    if UIDevice.current.userInterfaceIdiom == .pad {
                        Button(action: { openWindow() }) {
                            Image(systemName: "rectangle.split.2x1").font(.system(size: 15))
                        }
                    }
                    Button(action: copyAddress) {
                        Image(systemName: "doc.on.doc").font(.system(size: 15))
                    }
                    Button(action: { server.running ? server.stop() : server.start() }) {
                        Image(systemName: server.running ? "stop.circle" : "play.circle")
                            .font(.system(size: 20))
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(minHeight: 48)
    }

    private var lockOverlay: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            VStack(spacing: 18) {
                Image(systemName: "lock.shield").font(.system(size: 46)).foregroundColor(.accentColor)
                Text("谝寒船已锁定").font(.title2.weight(.bold))
                Text("使用面容 ID / 指纹解锁管理页面").font(.subheadline).foregroundColor(.secondary)
                Button("解锁") { unlockIfNeeded() }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private func unlockIfNeeded() {
        guard bridge.lockEnabled else { unlocked = true; return }
        let context = LAContext()
        context.localizedCancelTitle = "取消"
        context.localizedReason = "解锁谝寒船的管理页面"
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            unlocked = true
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "解锁谝寒船的管理页面") { ok, _ in
            DispatchQueue.main.async { unlocked = ok }
        }
    }

    private func copyAddress() {
        let urls = LocalNetwork.lanURLs(port: server.port)
        UIPasteboard.general.string = urls.first ?? homeURL.absoluteString
        bridge.notify("Kindle 地址已复制")
    }

    private func handleScan(_ value: String) {
        guard let url = URL(string: value), let host = url.host else {
            bridge.notify("无法识别二维码内容")
            return
        }
        let localHosts = LocalNetwork.addresses().map(\.ip) + ["127.0.0.1", "localhost"]
        guard localHosts.contains(host) else {
            bridge.notify("二维码不是本机地址：\(host)")
            return
        }
        bridge.targetURL = url
    }

    private func sendFiles(_ urls: [URL]) {
        guard let endpoint = URL(string: "http://127.0.0.1:\(server.port)/api/upload") else { return }
        let boundary = "----CoolBoat\(UUID().uuidString)"
        var payload = Data()
        for url in urls {
            guard let data = try? Data(contentsOf: url) else { continue }
            let name = LibraryStore.safeName(url.lastPathComponent)
            payload.append(Data("--\(boundary)\r\n".utf8))
            payload.append(Data("Content-Disposition: form-data; name=\"files[]\"; filename=\"\(name)\"\r\n".utf8))
            payload.append(Data("Content-Type: application/octet-stream\r\n\r\n".utf8))
            payload.append(data)
            payload.append(Data("\r\n".utf8))
        }
        payload.append(Data("--\(boundary)--\r\n".utf8))
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = payload
        URLSession.shared.dataTask(with: request) { _, _, _ in
            DispatchQueue.main.async {
                bridge.reloadToken += 1
                bridge.notify("已加入书库 \(urls.count) 个文件")
            }
        }.resume()
    }
}
