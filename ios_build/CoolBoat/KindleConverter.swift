import Foundation

/// 调用 Kindling 原生引擎把 EPUB 转成 Kindle 可读的 AZW3（KF8）。
/// C 符号为 weak 链接：若尚未编译 XCFramework，available 为 false，界面会降级提示。
enum KindleConverter {

    static var available: Bool {
        kindleconv_convert_file != nil && kindleconv_last_error != nil
    }

    static var engineVersion: String {
        guard let fn = kindleconv_version, let p = fn() else { return "未安装" }
        return String(cString: p)
    }

    /// EPUB 数据 -> AZW3 数据。失败会抛出带引擎说明的错误。
    static func toAZW3(epub: Data) throws -> Data {
        guard available else {
            throw ConverterError.engineMissing
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb-conv-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let input = dir.appendingPathComponent("input.epub")
        let output = dir.appendingPathComponent("output.azw3")
        try epub.write(to: input, options: .atomic)

        let code = input.path.withCString { ip in
            output.path.withCString { op in
                kindleconv_convert_file!(ip, op)
            }
        }
        guard code == 0 else {
            var message = "转换失败（代码 \(code)）"
            if let errFn = kindleconv_last_error, let p = errFn() {
                let text = String(cString: p)
                if !text.isEmpty { message = text }
            }
            throw ConverterError.convertFailed(message)
        }
        guard let data = try? Data(contentsOf: output), !data.isEmpty else {
            throw ConverterError.emptyOutput
        }
        return data
    }

    enum ConverterError: LocalizedError {
        case engineMissing
        case convertFailed(String)
        case emptyOutput

        var errorDescription: String? {
            switch self {
            case .engineMissing:
                return "转换引擎未链接：请确认 KindleConv.xcframework 已加入工程，或在 Mac 上运行 build_converter.sh"
            case .convertFailed(let msg):
                return msg
            case .emptyOutput:
                return "转换未生成文件，源文件可能不是有效的 EPUB"
            }
        }
    }
}
