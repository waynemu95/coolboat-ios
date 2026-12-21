import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    private let groupID = "group.com.kindledrop.coolboat"

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        let icon = UIImageView(image: UIImage(systemName: "shippingbox.and.arrow.down"))
        icon.tintColor = .systemBlue
        icon.contentMode = .scaleAspectFit
        icon.frame.size = CGSize(width: 46, height: 46)
        let label = UILabel()
        label.text = "正在存入谝寒船书库…"
        label.font = .systemFont(ofSize: 15, weight: .medium)
        stack.addArrangedSubview(icon)
        stack.addArrangedSubview(label)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        importAttachments()
    }

    private func importAttachments() {
        guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID),
              let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            finish()
            return
        }
        let inbox = group.appendingPathComponent("CoolBoatLibrary/inbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)

        let tasks = DispatchGroup()
        var imported = 0
        for item in items {
            for provider in item.attachments ?? [] {
                let type = provider.hasItemConformingToTypeIdentifier(UTType.data.identifier)
                    ? UTType.data.identifier : UTType.text.identifier
                guard provider.hasItemConformingToTypeIdentifier(type) else { continue }
                tasks.enter()
                provider.loadItem(forTypeIdentifier: type, options: nil) { object, _ in
                    defer { tasks.leave() }
                    var data: Data?
                    var name = "分享内容.txt"
                    if let url = object as? URL {
                        data = try? Data(contentsOf: url)
                        name = url.lastPathComponent
                    } else if let bytes = object as? Data {
                        data = bytes
                    } else if let text = object as? String {
                        data = Data(text.utf8)
                    }
                    guard let data else { return }
                    let clean = Self.safeName(name)
                    let dest = inbox.appendingPathComponent(UUID().uuidString + "-" + clean)
                    if (try? data.write(to: dest)) != nil {
                        imported += 1
                    }
                }
            }
        }
        tasks.notify(queue: .main) { [weak self] in
            guard let self else { return }
            if imported > 0 {
                let alert = UIAlertController(title: "已加入待导入", message: "打开谝寒船后会自动存入书库。", preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "好", style: .default) { _ in self.finish() })
                present(alert, animated: true)
            } else {
                finish()
            }
        }
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }

    private static func safeName(_ raw: String) -> String {
        let filtered = raw.filter { $0 != "/" && $0 != "\\" && $0 != ":" && $0.unicodeScalars.allSatisfy { $0.value >= 0x20 } }
        return String(filtered.prefix(160)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
