import Foundation
import Combine
import Network
import Darwin

private struct HTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data
}

private struct HTTPResponse {
    var status: Int = 200
    var contentType: String = "text/html; charset=utf-8"
    var body: Data = Data()
    var headers: [String: String] = [:]
}

private enum MultipartPart {
    case file(name: String, filename: String, data: Data)
}

final class HttpServer: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var port: Int = 8080
    @Published private(set) var status = "未启动"

    private var listener: NWListener?
    private let store: LibraryStore
    private let queue = DispatchQueue(label: "com.kindledrop.http", qos: .utility, attributes: .concurrent)

    init(store: LibraryStore = .shared) {
        self.store = store
    }

    deinit { stop() }

    // MARK: - 生命周期

    func start() {
        // 台前调度多窗口可能重复触发启动，已运行时不重复绑定端口。
        guard !running else { return }
        stop()
        // iOS 普通 App 没有绑定 80 端口的权限，先试一次，失败自动退到 8080。
        if Self.canBind(80), startListener(on: 80) {
            publish(port: 80, status: "服务已启动 :80")
        } else if startListener(on: 8080) {
            publish(port: 8080, status: "服务已启动 :8080（80 端口不可用）")
        } else {
            publish(port: 8080, status: "端口 80 / 8080 都被占用")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        publish(running: false, status: "未启动")
    }

    private func startListener(on port: Int) -> Bool {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: params, on: NWEndpoint.Port(rawValue: UInt16(port))) else {
            return false
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .failed(let error) = state {
                self.publish(running: false, status: "服务失败：\(error.localizedDescription)")
            }
        }
        listener.start(queue: queue)
        self.listener = listener
        return true
    }

    private func publish(running: Bool? = nil, port: Int? = nil, status: String? = nil) {
        DispatchQueue.main.async {
            if let running { self.running = running }
            if let port { self.port = port }
            if let status { self.status = status }
        }
    }

    private static func canBind(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("0.0.0.0")
        let len = socklen_t(MemoryLayout<sockaddr_in>.size)
        return withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, len) == 0
            }
        }
    }

    // MARK: - 连接与请求解析

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        readRequest(connection, buffer: Data()) { [weak self] request in
            guard let self, let request else {
                connection.cancel()
                return
            }
            let response = self.route(request)
            self.send(response, on: connection)
        }
    }

    private func readRequest(_ connection: NWConnection, _ buffer: Data,
                             _ done: @escaping (HTTPRequest?) -> Void) {
        let endMark = Data("\r\n\r\n".utf8)
        if let headerRange = buffer.range(of: endMark) {
            let head = String(data: buffer[buffer.startIndex..<headerRange.lowerBound], encoding: .utf8) ?? ""
            let lines = head.components(separatedBy: "\r\n")
            let pieces = lines.first?.split(separator: " ", maxSplits: 2) ?? []
            let method = pieces.count > 0 ? String(pieces[0]) : "GET"
            let rawTarget = pieces.count > 1 ? String(pieces[1]) : "/"
            var path = rawTarget
            var query: [String: String] = [:]
            if let q = rawTarget.firstIndex(of: "?") {
                path = String(rawTarget[rawTarget.startIndex..<q])
                for pair in rawTarget[rawTarget.index(after: q)...].split(separator: "&") {
                    let kv = pair.split(separator: "=", maxSplits: 1)
                    if kv.count == 2 {
                        query[String(kv[0])] = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                    }
                }
            }
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = String(line[line.startIndex..<colon]).lowercased()
                let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
            let declared = Int(headers["content-length"] ?? "0") ?? 0
            if declared < 0 || declared > 300 * 1024 * 1024 {
                done(nil)
                return
            }
            let bodyStart = headerRange.upperBound
            if buffer.distance(from: bodyStart, to: buffer.endIndex) >= declared {
                let bodyEnd = buffer.index(bodyStart, offsetBy: declared)
                done(HTTPRequest(method: method, path: path, query: query,
                                 headers: headers, body: Data(buffer[bodyStart..<bodyEnd])))
                return
            }
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] content, _, complete, error in
            guard let self else { done(nil); return }
            if let chunk = content {
                var next = buffer
                next.append(chunk)
                if next.count > 320 * 1024 * 1024 {
                    done(nil)
                    connection.cancel()
                    return
                }
                self.readRequest(connection, next, done)
            } else if complete || error != nil {
                done(nil)
            }
        }
    }

    private func send(_ response: HTTPResponse, on connection: NWConnection) {
        let reason = [200: "OK", 201: "Created", 400: "Bad Request", 404: "Not Found"][response.status] ?? "OK"
        var head = "HTTP/1.1 \(response.status) \(reason)\r\n"
        head += "Content-Type: \(response.contentType)\r\n"
        head += "Content-Length: \(response.body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n"
        for (key, value) in response.headers { head += "\(key): \(value)\r\n" }
        head += "\r\n"
        var payload = Data(head.utf8)
        payload.append(response.body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - 路由

    private func route(_ request: HTTPRequest) -> HTTPResponse {
        let path = request.path.removingPercentEncoding ?? request.path
        if request.method == "GET" || request.method == "HEAD" {
            switch path {
            case "/": return html(WebAssets.management)
            case "/kindle":
                return html(WebAssets.kindle(items: store.all(), showAll: request.query["all"] == "1"))
            case "/send": return html(WebAssets.send)
            case "/ssh": return html(WebAssets.sshHTML)
            case "/qr": return html(WebAssets.qr)
            case "/qr.js": return js(WebAssets.qrJS)
            case "/qrgen.js": return js(WebAssets.qrgenJS)
            case "/icon.svg": return raw(WebAssets.iconSVG, "image/svg+xml")
            case "/api/info": return infoJSON()
            case "/api/list": return json(["ok": true, "items": store.all()])
            case "/api/settings":
                return json(["ok": true, "auto_convert": UserDefaults.standard.bool(forKey: "auto_convert")])
            case "/api/backup":
                let name = "CoolBoat-backup-" + Self.dateTag() + ".zip"
                var r = raw(store.backupZIP(), "application/zip")
                r.headers["Content-Disposition"] = "attachment; filename=\"\(name)\""
                return r
            default:
                if path.hasPrefix("/d/") {
                    let id = String(path.dropFirst(3))
                    guard let item = store.item(withID: id) else { return errorJSON("文件不存在", 404) }
                    guard let data = try? Data(contentsOf: store.fileURL(for: item)) else {
                        return errorJSON("文件已丢失", 404)
                    }
                    let ctype = item.ext == "pdf" ? "application/pdf"
                        : item.ext == "txt" ? "text/plain; charset=utf-8"
                        : "application/octet-stream"
                    let ascii = item.name.unicodeScalars.map { $0.value < 128 && $0.value > 32 ? Character(UnicodeScalar($0.value)!) : "_" }
                    var r = raw(data, ctype)
                    let encoded = item.name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? item.name
                    r.headers["Content-Disposition"] = "attachment; filename=\"\(String(ascii))\"; filename*=UTF-8''\(encoded)"
                    return r
                }
                return errorJSON("页面不存在", 404)
            }
        }
        if request.method == "POST" {
            switch path {
            case "/api/upload": return upload(request)
            case "/api/delete", "/api/rename", "/api/convert", "/api/fetch", "/api/settings":
                return postJSON(request, path: path)
            default: return errorJSON("接口不存在", 404)
            }
        }
        return errorJSON("不支持的请求方法", 405)
    }

    private func infoJSON() -> HTTPResponse {
        json([
            "ok": true,
            "urls": LocalNetwork.lanURLs(port: port),
            "calibre": KindleConverter.available, // 原生 Kindling 引擎已装载时才显示「转 AZW3」按钮
            "version": "2.6-ios",
            "auto_convert": UserDefaults.standard.bool(forKey: "auto_convert"),
            "ios": true
        ])
    }

    private func upload(_ request: HTTPRequest) -> HTTPResponse {
        let ctype = request.headers["content-type"] ?? ""
        guard ctype.lowercased().contains("multipart/form-data") else {
            return errorJSON("请使用 multipart/form-data 上传")
        }
        let parts = Self.parseMultipart(request.body, contentType: ctype)
        let files = parts.compactMap { part -> (String, Data)? in
            guard case .file(_, let filename, let data) = part, !filename.isEmpty else { return nil }
            return (filename, data)
        }
        guard !files.isEmpty else { return errorJSON("没有收到文件") }
        var added: [[String: Any]] = []
        for (filename, data) in files {
            do {
                let item = try store.add(data: data, name: filename)
                added.append(item.dictionary)
            } catch {
                return errorJSON(error.localizedDescription)
            }
        }
        return json(["ok": true, "items": added])
    }

    private func postJSON(_ request: HTTPRequest, path: String) -> HTTPResponse {
        let payload: [String: Any]
        do {
            let obj = try JSONSerialization.jsonObject(with: request.body, options: [.fragmentsAllowed])
            payload = obj as? [String: Any] ?? [:]
        } catch {
            return errorJSON("请求不是合法 JSON")
        }
        switch path {
        case "/api/settings":
            if let on = payload["auto_convert"] as? Bool {
                UserDefaults.standard.set(on, forKey: "auto_convert")
            }
            return json(["ok": true, "auto_convert": UserDefaults.standard.bool(forKey: "auto_convert")])
        case "/api/delete":
            guard let id = payload["id"] as? String else { return errorJSON("缺少 id") }
            do { try store.delete(id: id); return json(["ok": true]) }
            catch { return errorJSON(error.localizedDescription) }
        case "/api/rename":
            guard let id = payload["id"] as? String, let name = payload["name"] as? String else {
                return errorJSON("缺少 id 或 name")
            }
            do { return json(["ok": true, "item": try store.rename(id: id, to: name).dictionary]) }
            catch { return errorJSON(error.localizedDescription) }
        case "/api/convert":
            guard let id = payload["id"] as? String else { return errorJSON("缺少 id") }
            do { return json(["ok": true, "item": try store.convert(id: id).dictionary]) }
            catch { return errorJSON(error.localizedDescription) }
        case "/api/fetch":
            guard let url = payload["url"] as? String else { return errorJSON("缺少 url") }
            do { return json(["ok": true, "item": try store.fetchRemote(url).dictionary]) }
            catch { return errorJSON(error.localizedDescription) }
        default:
            return errorJSON("接口不存在", 404)
        }
    }

    // MARK: - multipart 解析

    private static func parseMultipart(_ body: Data, contentType: String) -> [MultipartPart] {
        guard let marker = contentType.range(of: "boundary=") else { return [] }
        var rawBoundary = String(contentType[marker.upperBound...])
        if let semi = rawBoundary.firstIndex(of: ";") { rawBoundary = String(rawBoundary[..<semi]) }
        rawBoundary = rawBoundary.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        guard !rawBoundary.isEmpty else { return [] }
        let separator = Data(("--" + rawBoundary).utf8)
        var boundaries: [Range<Data.Index>] = []
        var cursor = body.startIndex
        while let found = body.range(of: separator, range: cursor..<body.endIndex) {
            boundaries.append(found)
            cursor = found.upperBound
            if cursor >= body.endIndex { break }
        }
        guard boundaries.count > 1 else { return [] }
        var result: [MultipartPart] = []
        for i in 0..<(boundaries.count - 1) {
            var start = boundaries[i].upperBound
            let crlf = Data("\r\n".utf8)
            if body.distance(from: start, to: body.endIndex) >= 2,
               Data(body[start..<body.index(start, offsetBy: 2)]) == crlf {
                start = body.index(start, offsetBy: 2)
            }
            var end = boundaries[i + 1].lowerBound
            if end >= 2, Data(body[body.index(end, offsetBy: -2)..<end]) == crlf {
                end = body.index(end, offsetBy: -2)
            }
            guard end > start, let headRange = body.range(of: Data("\r\n\r\n".utf8), range: start..<end) else { continue }
            let head = String(data: body[start..<headRange.lowerBound], encoding: .utf8) ?? ""
            let disposition = head.split(separator: "\r\n").first { $0.localizedCaseInsensitiveContains("content-disposition") } ?? ""
            let filename = attribute(String(disposition), key: "filename")
            let name = attribute(String(disposition), key: "name")
            guard !filename.isEmpty else { continue }
            result.append(.file(name: name, filename: filename, data: Data(body[headRange.upperBound..<end])))
        }
        return result
    }

    private static func attribute(_ line: String, key: String) -> String {
        let needle = key + "=\""
        guard let from = line.range(of: needle) else { return "" }
        let rest = line[from.upperBound...]
        guard let to = rest.firstIndex(of: "\"") else { return "" }
        return String(rest[..<to])
    }

    // MARK: - 响应工具

    private func html(_ text: String) -> HTTPResponse { raw(Data(text.utf8), "text/html; charset=utf-8") }
    private func js(_ text: String) -> HTTPResponse { raw(Data(text.utf8), "application/javascript; charset=utf-8") }
    private func raw(_ data: Data, _ type: String) -> HTTPResponse {
        HTTPResponse(contentType: type, body: data)
    }
    private func json(_ object: Any, status: Int = 200) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data("{\"ok\":false}".utf8)
        var r = raw(data, "application/json; charset=utf-8")
        r.status = status
        return r
    }
    private func errorJSON(_ message: String, _ status: Int = 400) -> HTTPResponse {
        json(["ok": false, "error": message], status: status)
    }
    private static func dateTag() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd"
        return f.string(from: Date())
    }
}
