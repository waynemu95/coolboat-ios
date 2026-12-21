import Foundation
import Combine

struct BookItem: Codable, Equatable {
    var id: String
    var name: String
    var ext: String
    var size: Int64
    var added: String
    var stored: String
    var convertedTo: String?

    var dictionary: [String: Any] {
        var d: [String: Any] = [
            "id": id, "name": name, "ext": ext, "size": size,
            "added": added, "stored": stored
        ]
        if let convertedTo { d["converted_to"] = convertedTo }
        return d
    }
}

enum LibraryError: LocalizedError {
    case invalidName
    case notFound
    case fileMissing
    case unsupported
    case alreadyAZW3
    case tooLarge

    var errorDescription: String? {
        switch self {
        case .invalidName: return "文件名无效"
        case .notFound: return "文件不存在"
        case .fileMissing: return "文件已丢失"
        case .unsupported: return "此格式暂不支持转换；支持 EPUB / TXT / DOCX / DOC / RTF / HTML / FB2 / ODT"
        case .alreadyAZW3: return "这个文件已经是 AZW3 格式"
        case .tooLarge: return "文件超过 50 MB 上限"
        }
    }
}

final class LibraryStore: ObservableObject {
    static let shared = LibraryStore()

    @Published private(set) var items: [BookItem] = []

    let root: URL
    private let indexURL: URL
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    init() {
        let fm = FileManager.default
        if let group = fm.containerURL(forSecurityApplicationGroupIdentifier: "group.com.kindledrop.coolboat") {
            root = group.appendingPathComponent("CoolBoatLibrary", isDirectory: true)
        } else {
            root = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("CoolBoatLibrary", isDirectory: true)
        }
        indexURL = root.appendingPathComponent("library.json")
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        load()
    }

    // MARK: - 索引

    private func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([BookItem].self, from: data) else { return }
        items = decoded
    }

    private func save() {
        guard let data = try? encoder.encode(items) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    /// 保证 @Published 的改动发生在主线程，同时串行化书库写入。
    private func onMain<T>(_ body: () -> T) -> T {
        if Thread.isMainThread { return body() }
        var value: T!
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            value = body()
            sem.signal()
        }
        sem.wait()
        return value
    }

    func all() -> [[String: Any]] { items.map(\.dictionary) }

    func item(withID id: String) -> BookItem? { items.first { $0.id == id } }

    func fileURL(for item: BookItem) -> URL { root.appendingPathComponent(item.stored) }

    // MARK: - 增删改

    @discardableResult
    func add(data: Data, name: String) throws -> BookItem {
        let clean = Self.safeName(name)
        guard !clean.isEmpty else { throw LibraryError.invalidName }
        let ext = (clean as NSString).pathExtension.lowercased()
        let stored = UUID().uuidString + "." + (ext.isEmpty ? "bin" : ext)
        let dest = root.appendingPathComponent(stored)
        try data.write(to: dest, options: .atomic)
        let item = BookItem(id: UUID().uuidString, name: clean, ext: ext.isEmpty ? "bin" : ext,
                            size: Int64(data.count), added: Self.stamp(), stored: stored, convertedTo: nil)
        onMain {
            self.items.insert(item, at: 0)
            self.save()
        }
        return item
    }

    @discardableResult
    func add(fileURL: URL, name: String? = nil) throws -> BookItem {
        let fileName = name ?? fileURL.lastPathComponent
        let clean = Self.safeName(fileName)
        guard !clean.isEmpty else { throw LibraryError.invalidName }
        let ext = (clean as NSString).pathExtension.lowercased()
        let stored = UUID().uuidString + "." + (ext.isEmpty ? "bin" : ext)
        let dest = root.appendingPathComponent(stored)
        let fm = FileManager.default
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.copyItem(at: fileURL, to: dest)
        let attrs = try fm.attributesOfItem(atPath: dest.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let item = BookItem(id: UUID().uuidString, name: clean, ext: ext.isEmpty ? "bin" : ext,
                            size: size, added: Self.stamp(), stored: stored, convertedTo: nil)
        onMain {
            self.items.insert(item, at: 0)
            self.save()
        }
        return item
    }

    func delete(id: String) throws {
        guard items.contains(where: { $0.id == id }) else { throw LibraryError.notFound }
        onMain {
            guard let index = self.items.firstIndex(where: { $0.id == id }) else { return }
            let item = self.items[index]
            let url = self.root.appendingPathComponent(item.stored)
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
            if let converted = item.convertedTo, let target = self.items.first(where: { $0.id == converted }) {
                let cu = self.root.appendingPathComponent(target.stored)
                try? FileManager.default.removeItem(at: cu)
                self.items.removeAll { $0.id == converted }
            }
            self.items.remove(at: index)
            self.save()
        }
    }

    func rename(id: String, to name: String) throws -> BookItem {
        guard items.contains(where: { $0.id == id }) else { throw LibraryError.notFound }
        let clean = Self.safeName(name)
        guard !clean.isEmpty else { throw LibraryError.invalidName }
        return onMain {
            guard let index = self.items.firstIndex(where: { $0.id == id }) else { return BookItem(id: id, name: clean, ext: "", size: 0, added: "", stored: "") }
            self.items[index].name = clean
            self.items[index].ext = (clean as NSString).pathExtension.lowercased()
            self.save()
            return self.items[index]
        }
    }

    /// 系统分享扩展把文件放进 App Group 的 inbox，App 回到前台时调用这里导入。
    @discardableResult
    func importInbox() -> [BookItem] {
        let inbox = root.appendingPathComponent("inbox", isDirectory: true)
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: inbox.path) else { return [] }
        var added: [BookItem] = []
        for name in names where !name.hasPrefix(".") {
            let url = inbox.appendingPathComponent(name)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let type = attrs[.type] as? FileAttributeType,
                  type == .typeRegular else { continue }
            if let item = try? add(fileURL: url, name: name) { added.append(item) }
            try? fm.removeItem(at: url)
        }
        return added
    }

    // MARK: - 远程抓取 / 转换 / 备份

    func fetchRemote(_ text: String) throws -> BookItem {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw LibraryError.unsupported
        }
        var request = URLRequest(url: url)
        request.setValue("CoolBoat/2.5", forHTTPHeaderField: "User-Agent")
        let semaphore = DispatchSemaphore(value: 0)
        var responseData: Data?
        var response: URLResponse?
        var responseError: Error?
        let task = URLSession.shared.dataTask(with: request) { data, resp, err in
            responseData = data; response = resp; responseError = err
            semaphore.signal()
        }
        task.resume()
        guard semaphore.wait(timeout: .now() + 60) == .success else { throw LibraryError.unsupported }
        if let error = responseError { throw error }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw LibraryError.unsupported
        }
        guard let data = responseData else { throw LibraryError.unsupported }
        guard data.count <= 50 * 1024 * 1024 else { throw LibraryError.tooLarge }
        let suggested = http.suggestedFilename.isEmpty ? url.lastPathComponent : http.suggestedFilename
        let name = suggested.removingPercentEncoding ?? suggested
        return try add(data: data, name: name.isEmpty ? "downloaded.epub" : name)
    }

    /// 把书转成 Kindle 可读的 AZW3：先归一为 EPUB，再用 Kindling 引擎转 AZW3。
    /// 支持 EPUB / TXT / DOCX / DOC / RTF / HTML / FB2 / ODT。
    func convert(id: String) throws -> BookItem {
        guard let item = item(withID: id) else { throw LibraryError.notFound }
        let ext = item.ext.lowercased()
        guard ext != "azw3" else { throw LibraryError.alreadyAZW3 }
        guard DocToEpub.supported.contains(ext) else { throw LibraryError.unsupported }

        let source = fileURL(for: item)
        guard let data = try? Data(contentsOf: source) else { throw LibraryError.fileMissing }

        let epub: Data
        if ext == "epub" {
            epub = data
        } else {
            epub = try DocToEpub.convert(name: item.name, data: data, ext: ext)
        }
        let azw3 = try KindleConverter.toAZW3(epub: epub)
        let converted = try add(data: azw3, name: (item.name as NSString).deletingPathExtension + ".azw3")
        onMain {
            if let idx = self.items.firstIndex(where: { $0.id == id }) { self.items[idx].convertedTo = converted.id }
            self.save()
        }
        return converted
    }

    func backupZIP() -> Data {
        var entries: [(String, Data)] = []
        if let index = try? Data(contentsOf: indexURL) {
            entries.append(("library.json", index))
        }
        for item in items {
            if let data = try? Data(contentsOf: fileURL(for: item)) {
                entries.append(("books/" + item.stored, data))
            }
        }
        return ZIPWriter.archive(entries: entries)
    }

    // MARK: - 工具

    static func stamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: Date())
    }

    static func safeName(_ raw: String) -> String {
        var name = raw
        name = name.replacingOccurrences(of: "/", with: "_")
        name = name.replacingOccurrences(of: "\\", with: "_")
        name = name.replacingOccurrences(of: ":", with: "_")
        name = name.filter { $0.unicodeScalars.allSatisfy { $0.value >= 0x20 } }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(name.prefix(180))
    }
}

// MARK: - 极简 ZIP（无压缩，Kindle / 备份都能直接解开）

enum ZIPWriter {
    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ ((crc & 1) == 1 ? 0xEDB88320 : 0)
            }
        }
        return ~crc
    }

    private static func le16(_ v: UInt16) -> Data {
        var x = v.littleEndian
        return Data(bytes: &x, count: 2)
    }

    private static func le32(_ v: UInt32) -> Data {
        var x = v.littleEndian
        return Data(bytes: &x, count: 4)
    }

    static func archive(entries: [(String, Data)]) -> Data {
        var out = Data()
        var central = Data()
        for (name, data) in entries {
            let nameBytes = Data(name.utf8)
            let crc = crc32(data)
            let offset = UInt32(out.count)
            out.append(le32(0x04034B50))
            out.append(le16(20))            // version needed
            out.append(le16(0))             // flags
            out.append(le16(0))             // stored
            out.append(le16(0))             // time
            out.append(le16(0))             // date
            out.append(le32(crc))
            out.append(le32(UInt32(data.count)))
            out.append(le32(UInt32(data.count)))
            out.append(le16(UInt16(nameBytes.count)))
            out.append(le16(0))
            out.append(nameBytes)
            out.append(data)

            central.append(le32(0x02014B50))
            central.append(le16(20))
            central.append(le16(20))
            central.append(le16(0))
            central.append(le16(0))
            central.append(le16(0))
            central.append(le16(0))
            central.append(le32(crc))
            central.append(le32(UInt32(data.count)))
            central.append(le32(UInt32(data.count)))
            central.append(le16(UInt16(nameBytes.count)))
            central.append(le16(0))
            central.append(le16(0))
            central.append(le16(0))
            central.append(le16(0))
            central.append(le32(0))
            central.append(le32(offset))
            central.append(nameBytes)
        }
        out.append(central)
        out.append(le32(0x06054B50))
        out.append(le16(0))
        out.append(le16(0))
        out.append(le16(UInt16(min(entries.count, 65535))))
        out.append(le16(UInt16(min(entries.count, 65535))))
        out.append(le32(UInt32(central.count)))
        let cdOffset = UInt32(out.count - central.count - 16)
        out.append(le32(cdOffset))
        out.append(le16(0))
        return out
    }
}

enum EPUBWriter {
    static func make(title: String, text: String) -> Data {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
        }
        let paragraphs = text.components(separatedBy: .newlines).map { esc($0) }.joined(separator: "</p><p>")
        let xhtml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>\(esc(title))</title></head><body><p>\(paragraphs)</p></body></html>"
        let container = "<?xml version=\"1.0\"?><container version=\"1.0\" xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>"
        let opf = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><package xmlns=\"http://www.idpf.org/2007/opf\" version=\"2.0\" unique-identifier=\"id\"><metadata xmlns:dc=\"http://purl.org/dc/elements/1.1/\"><dc:title>\(esc(title))</dc:title><dc:language>zh-CN</dc:language><dc:identifier id=\"id\">urn:uuid:\(UUID().uuidString)</dc:identifier></metadata><manifest><item id=\"c1\" href=\"chapter.xhtml\" media-type=\"application/xhtml+xml\"/></manifest><spine><itemref idref=\"c1\"/></spine></package>"
        return ZIPWriter.archive(entries: [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(container.utf8)),
            ("OEBPS/content.opf", Data(opf.utf8)),
            ("OEBPS/chapter.xhtml", Data(xhtml.utf8))
        ])
    }
}
