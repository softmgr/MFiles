// ShareViewController.swift
import UIKit
import UniformTypeIdentifiers
import MachO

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
            finishWithNotice(reason, delay: 1.2)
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

        group.notify(queue: .global(qos: .userInitiated)) { [weak self] in
            guard let self = self else { return }
            guard !entries.isEmpty else {
                try? FileManager.default.removeItem(at: stagingDir)
                DispatchQueue.main.async {
                    self.finishWithNotice("未读取到可保存的文件内容", delay: 1.1)
                }
                return
            }

            // 尝试直接写入主程序默认目录（TrollStore 全权限或已授权目录书签场景下可立即生效）
            var remainingEntries: [BatchManifest.Entry] = []
            var directSavedCount = 0
            var lastLocationLabel = "我的iPhone/传送门"

            for entry in entries {
                let stagedFileUrl = stagingDir.appendingPathComponent(entry.stagedName)
                guard FileManager.default.fileExists(atPath: stagedFileUrl.path) else { continue }
                if let saved = self.tryDirectSaveToDefaultFolder(
                    fromTempUrl: stagedFileUrl,
                    originalName: entry.originalName,
                    groupUrl: groupUrl
                ) {
                    directSavedCount += 1
                    lastLocationLabel = saved.locationLabel
                    self.recordShareLog(
                        "已从系统分享保存至“文件”（\(saved.locationLabel)）：\(saved.savedName)",
                        groupUrl: groupUrl
                    )
                } else {
                    remainingEntries.append(entry)
                }
            }

            if remainingEntries.isEmpty {
                try? FileManager.default.removeItem(at: stagingDir)
                DispatchQueue.main.async {
                    self.finishWithNotice("已保存 \(directSavedCount) 个文件至 \(lastLocationLabel)", delay: 0.65)
                }
                return
            }

            // 若当前受限于标准容器沙盒无法跨目录直写，则写入 ShareInbox 队列等待主程序打开时入库
            let manifest = BatchManifest(items: remainingEntries)
            if let data = try? JSONEncoder().encode(manifest) {
                let manifestUrl = stagingDir.appendingPathComponent("manifest.json")
                try? data.write(to: manifestUrl, options: .atomic)
            }

            let readyDir = inboxDir.appendingPathComponent(batchId, isDirectory: true)
            do {
                try FileManager.default.moveItem(at: stagingDir, to: readyDir)
            } catch {
                try? FileManager.default.removeItem(at: stagingDir)
                DispatchQueue.main.async {
                    self.finishWithNotice("写入共享缓存失败", delay: 1.1)
                }
                return
            }

            DispatchQueue.main.async {
                self.finishWithNotice("已加入队列，打开「传送门」自动保存", delay: 1.0)
            }
        }
    }

    // MARK: - 直接写入默认目标目录

    private func tryDirectSaveToDefaultFolder(
        fromTempUrl tempUrl: URL,
        originalName: String,
        groupUrl: URL
    ) -> (savedName: String, locationLabel: String)? {
        let cleanName = sanitizeIncomingFileName(originalName)

        // 1. 优先尝试外部安全作用域书签目录（若存在）
        let bmFileUrl = groupUrl.appendingPathComponent("lc_folder_bookmark.dat")
        if let bmData = try? Data(contentsOf: bmFileUrl), !bmData.isEmpty {
            var isStale = false
            if let rootUrl = try? URL(
                resolvingBookmarkData: bmData,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                let accessed = rootUrl.startAccessingSecurityScopedResource()
                defer {
                    if accessed { rootUrl.stopAccessingSecurityScopedResource() }
                }
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: rootUrl.path, isDirectory: &isDir), isDir.boolValue {
                    let targetDir = ensureMFilesSubdirectory(under: rootUrl)
                    let destUrl = uniqueFileUrl(in: targetDir, fileName: cleanName)
                    if writeCoordinatedFile(from: tempUrl, to: destUrl) {
                        let label = (rootUrl.standardizedFileURL == targetDir.standardizedFileURL)
                            ? rootUrl.lastPathComponent
                            : "\(rootUrl.lastPathComponent)/\(targetDir.lastPathComponent)"
                        return (destUrl.lastPathComponent, label)
                    }
                }
            }
        }

        // 2. 尝试直接写入宿主主程序的 Documents 目录（我的iPhone/传送门）
        let markerUrl = groupUrl.appendingPathComponent("host_documents_path.txt")
        if let rawPath = try? String(contentsOf: markerUrl, encoding: .utf8) {
            let docsPath = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            var isDir: ObjCBool = false
            if !docsPath.isEmpty,
               FileManager.default.fileExists(atPath: docsPath, isDirectory: &isDir),
               isDir.boolValue {
                let docsUrl = URL(fileURLWithPath: docsPath, isDirectory: true)
                let destUrl = uniqueFileUrl(in: docsUrl, fileName: cleanName)
                if writeCoordinatedFile(from: tempUrl, to: destUrl) {
                    return (destUrl.lastPathComponent, "我的iPhone/传送门")
                }
            }
        }

        return nil
    }

    private func ensureMFilesSubdirectory(under rootUrl: URL) -> URL {
        if rootUrl.lastPathComponent.caseInsensitiveCompare("MFiles") == .orderedSame {
            return rootUrl
        }
        let sub = rootUrl.appendingPathComponent("MFiles", isDirectory: true)
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: sub.path, isDirectory: &isDir) || !isDir.boolValue {
            try? FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        }
        return sub
    }

    private func writeCoordinatedFile(from srcUrl: URL, to destUrl: URL) -> Bool {
        var coordError: NSError?
        var writeOk = false
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: destUrl, options: .forReplacing, error: &coordError) { target in
            do {
                if FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.removeItem(at: target)
                }
                try FileManager.default.copyItem(at: srcUrl, to: target)
                try? FileManager.default.removeItem(at: srcUrl)
                writeOk = true
            } catch {
                writeOk = false
            }
        }
        return writeOk && coordError == nil
    }

    private func recordShareLog(_ message: String, groupUrl: URL) {
        let logsDir = groupUrl.appendingPathComponent("ShareLogs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let ts = String(format: "%.6f", Date().timeIntervalSince1970)
        let logFile = logsDir.appendingPathComponent("\(ts)_\(UUID().uuidString).txt")
        try? message.write(to: logFile, atomically: true, encoding: .utf8)
    }

    private func sanitizeIncomingFileName(_ baseName: String) -> String {
        var clean = baseName.isEmpty ? "received.bin" : baseName
        if clean.hasPrefix(".") {
            let trimmed = String(clean.drop(while: { $0 == "." }))
            clean = trimmed.isEmpty ? "dotfile.bin" : "_.\(trimmed)"
        }
        return clean
    }

    private func uniqueFileUrl(in directory: URL, fileName: String) -> URL {
        var url = directory.appendingPathComponent(fileName)
        var idx = 1
        while FileManager.default.fileExists(atPath: url.path) {
            let stem = (fileName as NSString).deletingPathExtension
            let ext = (fileName as NSString).pathExtension
            let next = ext.isEmpty ? "\(stem) (\(idx))" : "\(stem) (\(idx)).\(ext)"
            url = directory.appendingPathComponent(next)
            idx += 1
        }
        return url
    }

    // MARK: - 提取分享内容（兼容媒体实体与 Telegram 等第三方 file-url 包装）

    private func extractProvider(
        _ provider: NSItemProvider,
        index: Int,
        into stagingDir: URL,
        completion: @escaping (BatchManifest.Entry?) -> Void
    ) {
        if let concreteTypeId = selectConcreteDataTypeIdentifier(for: provider) {
            provider.loadFileRepresentation(forTypeIdentifier: concreteTypeId) { url, _ in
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
                        // 继续尝试 file-url 解包或 UIImage 兜底
                    }
                }
                self.extractFromFileURLOrImage(provider: provider, index: index, into: stagingDir, completion: completion)
            }
        } else {
            extractFromFileURLOrImage(provider: provider, index: index, into: stagingDir, completion: completion)
        }
    }

    /// 仅选择非 URL 的实体文件/媒体类型标识，避免对 public.file-url 调用 loadFileRepresentation 得到 bplist00
    private func selectConcreteDataTypeIdentifier(for provider: NSItemProvider) -> String? {
        let registered = provider.registeredTypeIdentifiers
        let nonUrlTypes = registered.filter { id in
            if id == UTType.fileURL.identifier || id == UTType.url.identifier {
                return false
            }
            if let ut = UTType(id), ut.conforms(to: .url) {
                return false
            }
            return true
        }

        // 1. 优先匹配视频
        if let movieId = nonUrlTypes.first(where: { UTType($0)?.conforms(to: .movie) == true }) {
            return movieId
        }
        // 2. 匹配图片
        if let imageId = nonUrlTypes.first(where: { UTType($0)?.conforms(to: .image) == true }) {
            return imageId
        }
        // 3. 匹配非纯文本的实体数据/自定义文件类型（如 .deb / .zip / .pdf / public.data）
        if let dataId = nonUrlTypes.first(where: { id in
            if let ut = UTType(id) {
                return !ut.conforms(to: .plainText)
            }
            return true
        }) {
            return dataId
        }
        return nil
    }

    private func extractFromFileURLOrImage(
        provider: NSItemProvider,
        index: Int,
        into stagingDir: URL,
        completion: @escaping (BatchManifest.Entry?) -> Void
    ) {
        let fileUrlTypeId = provider.registeredTypeIdentifiers.first(where: { id in
            id == UTType.fileURL.identifier || UTType(id)?.conforms(to: .fileURL) == true
        })

        if let urlType = fileUrlTypeId {
            provider.loadItem(forTypeIdentifier: urlType, options: nil) { item, _ in
                if let resolvedUrl = self.unwrapFileURL(from: item), resolvedUrl.isFileURL {
                    let accessed = resolvedUrl.startAccessingSecurityScopedResource()
                    defer {
                        if accessed { resolvedUrl.stopAccessingSecurityScopedResource() }
                    }

                    let originalName = self.resolveFileName(provider: provider, fileUrl: resolvedUrl, index: index)
                    let stagedName = "\(index)_\(UUID().uuidString)_\(originalName)"
                    let destUrl = stagingDir.appendingPathComponent(stagedName)
                    do {
                        try FileManager.default.copyItem(at: resolvedUrl, to: destUrl)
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

    private func unwrapFileURL(from item: NSSecureCoding?) -> URL? {
        if let url = item as? URL {
            return url
        }
        if let nsUrl = item as? NSURL {
            return nsUrl as URL
        }
        if let str = item as? String {
            return URL(string: str)
        }
        if let data = item as? Data {
            if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [Any],
               let firstStr = plist.first as? String {
                return URL(string: firstStr)
            }
            if let str = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
                return URL(string: str)
            }
        }
        return nil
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

    private func resolveFileName(provider: NSItemProvider, fileUrl: URL, index: Int) -> String {
        let urlName = fileUrl.lastPathComponent
        let ext = fileUrl.pathExtension
        let genericNames: Set<String> = ["文件URL", "File URL", "URL", "data", "item"]

        if let suggested = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !suggested.isEmpty,
           !genericNames.contains(suggested) {
            let safeSuggested = (suggested as NSString).lastPathComponent
            if !(safeSuggested as NSString).pathExtension.isEmpty {
                return safeSuggested
            }
            if !urlName.isEmpty && !genericNames.contains(urlName) {
                return urlName
            }
            return ext.isEmpty ? safeSuggested : "\(safeSuggested).\(ext)"
        }

        if !urlName.isEmpty && !genericNames.contains(urlName) {
            return urlName
        }
        return ext.isEmpty ? "shared_\(index + 1).bin" : "shared_\(index + 1).\(ext)"
    }

    private func finishWithNotice(_ message: String, delay: TimeInterval) {
        spinner.stopAnimating()
        statusLabel.text = message
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.completeExtension()
        }
    }

    private func completeExtension() {
        guard !didCompleteExtension else { return }
        didCompleteExtension = true
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}
