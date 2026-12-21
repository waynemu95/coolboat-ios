import Foundation
import Compression

/// 轻量文档正文提取：把 DOCX/ODT/FB2/RTF/HTML/DOC/TXT 归一为 EPUB，
/// 再交给 KindleConverter 转 AZW3。复杂排版/图片会降级为纯文本。
/// 逻辑对齐安卓端 DocToEpub.java，仅依赖 Foundation + Compression。
enum DocToEpub {

    static let supported = Set(["epub", "txt", "docx", "doc", "rtf", "html", "htm", "fb2", "odt"])

    static func convert(name: String, data: Data, ext: String) throws -> Data {
        let text = try extract(ext: ext, data: data)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DocError.empty }
        return EPUBWriter.make(title: (name as NSString).deletingPathExtension, text: trimmed)
    }

    static func extract(ext rawExt: String, data: Data) throws -> String {
        let ext = rawExt.lowercased()
        switch ext {
        case "txt":  return decodeText(data)
        case "html", "htm": return extractHTML(data)
        case "rtf":  return extractRTF(data)
        case "docx": return try extractDOCX(data)
        case "odt":  return try extractODT(data)
        case "fb2":  return try extractFB2(data)
        case "doc":  return try extractDOC(data)
        default: throw DocError.unsupported(ext)
        }
    }

    enum DocError: LocalizedError {
        case empty
        case unsupported(String)
        case invalid(String)
        var errorDescription: String? {
            switch self {
            case .empty: return "文档中没有可转换的正文"
            case .unsupported(let e): return ".\(e) 暂不支持自动转换"
            case .invalid(let m): return m
            }
        }
    }

    // MARK: - 编码识别

    private static func decodeText(_ data: Data) -> String {
        if let s = String(data: data, encoding: .utf8) {
            return s.replacingOccurrences(of: "\u{FEFF}", with: "")
        }
        // 用 CFString 编码常量，避免依赖 String.Encoding 的中文扩展属性在不同 SDK 上的可用性。
        let cfEncodings: [CFStringEncoding] = [
            kCFStringEncodingGB_18030_2000,
            kCFStringEncodingGBK_95,
            kCFStringEncodingBig5,
        ]
        for cf in cfEncodings {
            let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
            if let s = String(data: data, encoding: enc) { return s }
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - HTML

    private static func extractHTML(_ data: Data) -> String {
        var s = decodeText(data)
        let patterns: [(String, String)] = [
            ("(?is)<(script|style|head|noscript)\\b[^>]*>.*?</\\1>", " "),
            ("(?i)<br\\s*/?>", "\n"),
            ("(?is)</(p|div|li|h[1-6]|tr|section|article)>", "\n\n"),
            ("(?is)<h[1-6][^>]*>", "# "),
            ("(?is)<li[^>]*>", "- "),
            ("(?s)<[^>]*>", ""),
        ]
        for (pattern, replacement) in patterns {
            s = s.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        s = unescapeEntities(s)
        var out: [String] = []
        for line in s.components(separatedBy: "\n") {
            let t = line.replacingOccurrences(of: "\u{00A0}", with: " ")
                .trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { out.append(t) }
        }
        return out.joined(separator: "\n")
    }

    private static func unescapeEntities(_ s: String) -> String {
        var out = s
        let map = ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'"]
        for (k, v) in map { out = out.replacingOccurrences(of: k, with: v) }
        // 数字实体 &#1234;
        while let range = out.range(of: "&#", options: .literal) {
            let tail = out[range.upperBound...]
            guard let semi = tail.firstIndex(of: ";"),
                  let code = Int(tail[tail.startIndex..<semi]) else { break }
            let end = out.index(range.upperBound, offsetBy: tail.distance(from: tail.startIndex, to: semi) + 1)
            let scalar: String
            if let u = code >= 0 && code <= 0x10FFFF ? UnicodeScalar(UInt32(code)) : nil {
                scalar = String(Character(u))
            } else {
                scalar = ""
            }
            out.replaceSubrange(range..<end, with: scalar)
        }
        return out
    }

    // MARK: - RTF

    private static func extractRTF(_ data: Data) -> String {
        let s = String(decoding: data, as: UTF8.self)
        var out = ""
        var skip = false
        var i = s.startIndex
        func isLetter(_ c: Character) -> Bool { c.isLetter }
        func isDigit(_ c: Character) -> Bool { c.isNumber }

        while i < s.endIndex {
            let c = s[i]
            if c == "{" { skip = false; i = s.index(after: i); continue }
            if c == "}" { skip = false; i = s.index(after: i); continue }
            if c == "\\" {
                i = s.index(after: i)
                if i >= s.endIndex { break }
                let next = s[i]
                if next == "\\" || next == "{" || next == "}" {
                    out.append(next); i = s.index(after: i); continue
                }
                if next == "*" { skip = true; i = s.index(after: i); continue }
                var j = i
                while j < s.endIndex, isLetter(s[j]) { j = s.index(after: j) }
                let word = String(s[i..<j])
                i = j
                var param = 0
                var hasParam = false
                if i < s.endIndex && (s[i] == "-" || isDigit(s[i])) {
                    let p0 = i
                    if s[i] == "-" { i = s.index(after: i) }
                    while i < s.endIndex, isDigit(s[i]) { i = s.index(after: i) }
                    param = Int(String(s[p0..<i])) ?? 0
                    hasParam = true
                }
                if i < s.endIndex && s[i] == " " { i = s.index(after: i) }
                if ["fonttbl", "colortbl", "stylesheet", "info", "pict", "object"].contains(word) { skip = true }
                if skip { continue }
                if word == "par" || word == "line" { out.append("\n") }
                else if word == "tab" { out.append("\t") }
                else if word == "u" && hasParam {
                    let cp = param < 0 ? param + 65536 : param
                    if let u = UnicodeScalar(UInt32(cp)) { out.append(Character(u)) }
                    if i < s.endIndex && s[i] == "?" { i = s.index(after: i) }
                }
                continue
            }
            if !skip && c != "\r" { out.append(c) }
            i = s.index(after: i)
        }
        let lines = out.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: "\n")
    }

    // MARK: - ZIP / XML 提取（DOCX、ODT）

    private static func extractDOCX(_ data: Data) throws -> String {
        guard let xml = ZipReader.entry("word/document.xml", in: data) else {
            throw DocError.invalid("不是有效的 DOCX 文件（缺少正文）")
        }
        let parser = ParagraphParser()
        guard parser.parse(xml) else { throw DocError.invalid("DOCX 正文解析失败") }
        return parser.render()
    }

    private static func extractODT(_ data: Data) throws -> String {
        guard let xml = ZipReader.entry("content.xml", in: data) else {
            throw DocError.invalid("不是有效的 ODT 文件（缺少 content.xml）")
        }
        let parser = ParagraphParser()
        guard parser.parse(xml) else { throw DocError.invalid("ODT 正文解析失败") }
        return parser.render()
    }

    private static func extractFB2(_ data: Data) throws -> String {
        let parser = ParagraphParser()
        guard parser.parse(data) else { throw DocError.invalid("FB2 解析失败") }
        return parser.render()
    }

    // MARK: - 旧版 DOC（启发式）

    private static func extractDOC(_ data: Data) throws -> String {
        let bytes = [UInt8](data)
        var out = ""
        var run = ""
        func acceptable(_ ch: Int) -> Bool {
            ch == 10 || ch == 13 || ch == 9
                || (ch >= 0x20 && ch <= 0x7e)
                || (ch >= 0x4e00 && ch <= 0x9fff)
                || (ch >= 0x3000 && ch <= 0x303f)
                || (ch >= 0xff00 && ch <= 0xffef)
                || (ch >= 0x40 && ch <= 0xff && ch != 0x7f)
        }
        func flush() {
            let t = run.trimmingCharacters(in: .whitespaces)
            if t.count >= 4 { out += t + "\n" }
            run = ""
        }
        var i = 0
        while i + 1 < bytes.count {
            let ch = Int(bytes[i]) | (Int(bytes[i + 1]) << 8)
            if acceptable(ch), let u = UnicodeScalar(UInt32(ch)) { run.append(Character(u)) } else { flush() }
            i += 2
        }
        flush()
        if out.utf8.count < 40 {
            out = ""
            var ascii = ""
            for b in bytes {
                let ch = Int(b)
                if ch >= 32 && ch < 127 { ascii.append(Character(UnicodeScalar(UInt32(ch))!)) }
                else { if ascii.count >= 30 { out += ascii + "\n" }; ascii = "" }
            }
            if ascii.count >= 30 { out += ascii }
        }
        if out.utf8.count < 20 { throw DocError.invalid("旧版 DOC 提取失败，请先另存为 DOCX") }
        return out
    }
}

// MARK: - SAX 段落解析器（DOCX / ODT / FB2）

private final class ParagraphParser: NSObject, XMLParserDelegate {
    private var blocks: [(text: String, heading: Bool)] = []
    private var captureDepth = 0
    private var current = ""
    private var currentHeading = false

    func parse(_ data: Data) -> Bool {
        let parser = XMLParser(data: data)
        parser.delegate = self
        return parser.parse()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = elementName.components(separatedBy: ":").last ?? elementName
        if captureDepth == 0 {
            let isHeading = ["h", "title", "subtitle"].contains(local)
            let isParagraph = ["p", "h", "title", "subtitle"].contains(local)
            if isParagraph {
                captureDepth = 1
                current = ""
                currentHeading = isHeading
            }
        } else {
            captureDepth += 1
            if local == "tab" { current.append("\t") }
            if local == "br" || local == "line-break" { current.append("\n") }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if captureDepth > 0 { current.append(string) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        if captureDepth > 0 {
            captureDepth -= 1
            if captureDepth == 0 {
                let t = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { blocks.append((t, currentHeading)) }
                current = ""
            }
        }
    }

    func render() -> String {
        blocks.map { b in b.heading ? "\n# \(b.text)\n" : b.text }
            .joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - 轻量 ZIP 读取（用 Compression 做 raw deflate 解压）

private enum ZipReader {
    static func entry(_ wanted: String, in zip: Data) -> Data? {
        let bytes = [UInt8](zip)
        guard bytes.count >= 22 else { return nil }
        // 找 EOCD (0x06054B50)
        var eocd = -1
        var idx = bytes.count - 22
        let lowerBound = max(0, bytes.count - 65557)
        while idx >= lowerBound {
            if bytes[idx] == 0x50 && bytes[idx + 1] == 0x4b
                && bytes[idx + 2] == 0x05 && bytes[idx + 3] == 0x06 {
                eocd = idx; break
            }
            idx -= 1
        }
        guard eocd >= 0 else { return nil }
        let cdOffset = Int(u32(bytes, eocd + 16))
        let entries = Int(u16(bytes, eocd + 10))
        var p = cdOffset
        for _ in 0..<entries {
            guard p + 46 <= bytes.count,
                  bytes[p] == 0x50 && bytes[p + 1] == 0x4b
                    && bytes[p + 2] == 0x01 && bytes[p + 3] == 0x02 else { return nil }
            let method = Int(u16(bytes, p + 10))
            let compSize = Int(u32(bytes, p + 20))
            let uncompSize = Int(u32(bytes, p + 24))
            let nameLen = Int(u16(bytes, p + 28))
            let extraLen = Int(u16(bytes, p + 30))
            let commentLen = Int(u16(bytes, p + 32))
            let localOff = Int(u32(bytes, p + 42))
            let nameStart = p + 46
            guard nameStart + nameLen <= bytes.count else { return nil }
            let name = String(decoding: bytes[nameStart..<(nameStart + nameLen)], as: UTF8.self)
            if name == wanted {
                let lnLen = Int(u16(bytes, localOff + 26))
                let lxLen = Int(u16(bytes, localOff + 28))
                let dataStart = localOff + 30 + lnLen + lxLen
                guard dataStart + compSize <= bytes.count else { return nil }
                let raw = Data(bytes[dataStart..<(dataStart + compSize)])
                if method == 0 { return raw }
                if method == 8 { return inflate(raw, expected: uncompSize) }
                return nil
            }
            p += 46 + nameLen + extraLen + commentLen
        }
        return nil
    }

    private static func u16(_ b: [UInt8], _ i: Int) -> UInt16 {
        UInt16(b[i]) | (UInt16(b[i + 1]) << 8)
    }
    private static func u32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) | (UInt32(b[i + 1]) << 8) | (UInt32(b[i + 2]) << 16) | (UInt32(b[i + 3]) << 24)
    }

    /// raw deflate 解压：补一个 zlib 头后用系统 Compression 解码。
    private static func inflate(_ src: Data, expected: Int) -> Data? {
        var input = Data([0x78, 0x9C])
        input.append(src)
        let capacity = max(expected * 3, src.count * 8, 1024)
        var output = [UInt8](repeating: 0, count: capacity)
        let written: Int = input.withUnsafeBytes { inBuf in
            output.withUnsafeMutableBytes { outBuf in
                var stream = compression_stream(
                    dst_ptr: outBuf.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    dst_size: outBuf.count,
                    src_ptr: inBuf.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    src_size: inBuf.count,
                    state: nil)
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
                        != COMPRESSION_STATUS_ERROR else { return -1 }
                defer { compression_stream_destroy(&stream) }
                let status = compression_stream_process(&stream, 0)
                guard status != COMPRESSION_STATUS_ERROR else { return -1 }
                return outBuf.baseAddress!.withMemoryRebound(to: UInt8.self, capacity: outBuf.count) { base in
                    stream.dst_ptr - base
                }
            }
        }
        guard written > 0 else { return nil }
        return Data(output[0..<written])
    }
}
