// ShareViewController.swift
import UIKit
import UniformTypeIdentifiers
import MachO

@objc private protocol URLOpeningApplication {
    @objc(openURL:options:completionHandler:)
    func open(_ url: URL, options: [UIApplication.OpenExternalURLOptionsKey: Any], completionHandler completion: ((Bool) -> Void)?)
}

private enum ShareAppGroupLocator {
    static let defaultGroupId = "group.com.mfiles.transfer"

    static func sharedContainerURL() -> URL? {
        for groupId in candidateGroupIds() {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupId) {
                return url
            }
        }
        return nil
    }

    static func hasEmbeddedGroupEntitlement() -> Bool {
        return !(readEmbeddedAppGroups()?.isEmpty ?? true)
    }

    private static func candidateGroupIds() -> [String] {
        var ids: [String] = []
        if let embedded = readEmbeddedAppGroups() {
            ids.append(contentsOf: embedded)
        }
        if !ids.contains(defaultGroupId) {
            ids.append(defaultGroupId)
        }
        return ids
    }

    private static func readEmbeddedAppGroups() -> [String]? {
        guard let header = _dyld_get_image_header(0) else { return nil }
        let header64 = UnsafeRawPointer(header).assumingMemoryBound(to: mach_header_64.self)
        var size: UInt = 0
        guard let sectionPtr = getsectiondata(header64, "__TEXT", "__entitlements", &size), size > 0 else {
            return nil
        }
        let data = Data(bytes: sectionPtr, count: Int(size))
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let groups = plist["com.apple.security.application-groups"] as? [String],
              !groups.isEmpty else {
            return nil
        }
        return groups
    }
}

private struct BatchManifest: Codable {
    struct Entry: Codable {
        let stagedName: String
        let originalName: String
    }
    let items: [Entry]
}

final class ShareViewController: UIViewController {
    private let statusLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var didStartProcessing = false
    private var didCompleteExtension = false

    override func viewDidLoad() {
        super.viewDidLoad()
        setupHUD()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didStartProcessing else { return }
        didStartProcessing = true
        processIncomingAttachments()
    }

    private func setupHUD() {
        view.backgroundColor = UIColor.black.withAlphaComponent(0.28)

        let card = UIView()
        if #available(iOS 13.0, *) {
            card.backgroundColor = .secondarySystemBackground
        } else {
            card.backgroundColor = .white
        }
        card.layer.cornerRadius = 14
        card.translatesAutoresizingMaskIntoConstraints = false

        spinner.startAnimating()
        spinner.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.text = "正在保存至 传送门 ..."
        statusLabel.font = UIFont.systemFont(ofSize: 15, weight: .medium)
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 3
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = UIStackView(arrangedSubviews: [spinner, statusLabel])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        card.addSubview(stack)
        view.addSubview(card)

        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            card.widthAnchor.constraint(greaterThanOrEqualToConstant: 210),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 290),

            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -20),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20)
        ])
    }

    private func processIncomingAttachments() {
        guard let groupUrl = ShareAppGroupLocator.sharedContainerURL() else {
            let reason = ShareAppGroupLocator.hasEmbeddedGroupEntitlement()
                ? "系统拒绝访问 App Group 共享容器"
                : "插件未嵌入 App Group 权限声明"
            finishWithNotice(reason)
            return
        }

        let inputItems = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let providers = inputItems.flatMap { $0.attachments ?? [] }
        guard !providers.isEmpty else {
            completeExtension()
            return
        }

        let inboxDir = groupUrl.appendingPathComponent("ShareInbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)

        let batchId = UUID().uuidString
        let stagingDir = inboxDir.appendingPathComponent(".staging-\(batchId)", isDirectory: true)
        try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let group = DispatchGroup()
        let entriesLock = NSLock()
        var entries: [BatchManifest.Entry] = []

        for (index, provider) in providers.enumerated() {
            group.enter()
            extractProvider(provider, index: index, into: stagingDir) { entry in
                if let entry = entry {
                    entriesLock.lock()
                    entries.append(entry)
                    entriesLock.unlock()
                }
                group.leave()
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            guard !entries.isEmpty else {
                try? FileManager.default.removeItem(at: stagingDir)
                self.finishWithNotice("未读取到可保存的文件内容")
                return
            }

            let manifest = BatchManifest(items: entries)
            if let data = try? JSONEncoder().encode(manifest) {
                let manifestUrl = stagingDir.appendingPathComponent("manifest.json")
                try? data.write(to: manifestUrl, options: .atomic)
            }

            let readyDir = inboxDir.appendingPathComponent(batchId, isDirectory: true)
            do {
                try FileManager.default.moveItem(at: stagingDir, to: readyDir)
            } catch {
                try? FileManager.default.removeItem(at: stagingDir)
                self.finishWithNotice("写入共享缓存失败")
                return
            }

            self.statusLabel.text = "已接收 \(entries.count) 个文件，正在写入目录..."
            self.openHostApp {
                self.completeExtension()
            }
        }
    }

    private func extractProvider(
        _ provider: NSItemProvider,
        index: Int,
        into stagingDir: URL,
        completion: @escaping (BatchManifest.Entry?) -> Void
    ) {
        let preferredType = selectBestTypeIdentifier(for: provider)

        if let typeId = preferredType {
            provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, _ in
                if let srcUrl = url {
                    let accessed = srcUrl.startAccessingSecurityScopedResource()
                    defer {
                        if accessed { srcUrl.stopAccessingSecurityScopedResource() }
                    }

                    let originalName = self.resolveFileName(provider: provider, fileUrl: srcUrl, index: index)
                    let stagedName = "\(index)_\(UUID().uuidString)_\(originalName)"
                    let destUrl = stagingDir.appendingPathComponent(stagedName)
                    do {
                        try FileManager.default.copyItem(at: srcUrl, to: destUrl)
                        completion(BatchManifest.Entry(stagedName: stagedName, originalName: originalName))
                        return
                    } catch {
                        // 拷贝失败时继续尝试 UIImage 兜底
                    }
                }

                self.fallbackLoadImage(provider: provider, index: index, into: stagingDir, completion: completion)
            }
        } else {
            fallbackLoadImage(provider: provider, index: index, into: stagingDir, completion: completion)
        }
    }

    private func fallbackLoadImage(
        provider: NSItemProvider,
        index: Int,
        into stagingDir: URL,
        completion: @escaping (BatchManifest.Entry?) -> Void
    ) {
        guard provider.canLoadObject(ofClass: UIImage.self) else {
            completion(nil)
            return
        }
        provider.loadObject(ofClass: UIImage.self) { object, _ in
            guard let image = object as? UIImage,
                  let jpegData = image.jpegData(compressionQuality: 0.95) else {
                completion(nil)
                return
            }
            let base = (provider.suggestedName?.isEmpty == false) ? provider.suggestedName! : "IMG_\(index + 1)"
            let originalName = (base as NSString).pathExtension.isEmpty ? "\(base).jpg" : base
            let stagedName = "\(index)_\(UUID().uuidString)_\(originalName)"
            let destUrl = stagingDir.appendingPathComponent(stagedName)
            do {
                try jpegData.write(to: destUrl, options: .atomic)
                completion(BatchManifest.Entry(stagedName: stagedName, originalName: originalName))
            } catch {
                completion(nil)
            }
        }
    }

    private func selectBestTypeIdentifier(for provider: NSItemProvider) -> String? {
        let registered = provider.registeredTypeIdentifiers
        // 1. 优先匹配视频（兼容实况照片附带视频或相册视频直传）
        if let movieId = registered.first(where: { UTType($0)?.conforms(to: .movie) == true }) {
            return movieId
        }
        // 2. 匹配原图（HEIC / JPEG / PNG 等）
        if let imageId = registered.first(where: { UTType($0)?.conforms(to: .image) == true }) {
            return imageId
        }
        // 3. 匹配文件 URL
        if let fileUrlId = registered.first(where: { UTType($0)?.conforms(to: .fileURL) == true }) {
            return fileUrlId
        }
        // 4. 匹配任意通用文件数据
        if let itemId = registered.first(where: { UTType($0)?.conforms(to: .item) == true }) {
            return itemId
        }
        return registered.first
    }

    private func resolveFileName(provider: NSItemProvider, fileUrl: URL, index: Int) -> String {
        let urlName = fileUrl.lastPathComponent
        let ext = fileUrl.pathExtension
        if let suggested = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !suggested.isEmpty {
            let safeSuggested = (suggested as NSString).lastPathComponent
            if (safeSuggested as NSString).pathExtension.isEmpty && !ext.isEmpty {
                return "\(safeSuggested).\(ext)"
            }
            return safeSuggested
        }
        if !urlName.isEmpty {
            return urlName
        }
        return ext.isEmpty ? "shared_\(index + 1).bin" : "shared_\(index + 1).\(ext)"
    }

    private func openHostApp(completion: @escaping () -> Void) {
        guard let url = URL(string: "mfiles://share-import") else {
            completion()
            return
        }
        var completed = false
        let finishOnce = {
            guard !completed else { return }
            completed = true
            completion()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            finishOnce()
        }

        let selector = #selector(URLOpeningApplication.open(_:options:completionHandler:))
        var responder: UIResponder? = self
        while let current = responder {
            if current.responds(to: selector), let app = current as? AnyObject {
                app.open(url, options: [:]) { _ in
                    finishOnce()
                }
                return
            }
            responder = current.next
        }
        finishOnce()
    }

    private func finishWithNotice(_ message: String) {
        spinner.stopAnimating()
        statusLabel.text = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.completeExtension()
        }
    }

    private func completeExtension() {
        guard !didCompleteExtension else { return }
        didCompleteExtension = true
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
