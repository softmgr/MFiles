// FileManagerTabView.swift
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

struct ManagedFileItem: Identifiable, Hashable {
    var id: String { url.path }
    let url: URL
    let name: String
    let isDirectory: Bool
    let modifiedDate: Date
    let byteSize: Int64
    let childCount: Int
    let formattedDate: String
    let formattedSize: String
    let symbolName: String
    let symbolColor: Color
}

struct TrashFileItem: Identifiable, Codable, Hashable {
    var id: String { trashId }
    let trashId: String
    let name: String
    let originalRelativePath: String
    let isDirectory: Bool
    let deletedAtMs: Int64
    let byteSize: Int64
}

struct FileSendTargetDevice: Identifiable, Hashable {
    var id: String { deviceId }
    let deviceId: String
    let name: String
    let ip: String
    let connected: Bool
}

enum FileSortColumn: Int {
    case none = 0
    case name = 1
    case date = 2
    case size = 3
}

enum FileSortOrder: Int {
    case none = 0
    case ascending = 1
    case descending = 2
}

final class AppFileStorageService {
    static let shared = AppFileStorageService()
    static let trashDirName = ".mfiles_trash"
    private let manifestFileName = "manifest.json"

    private static let dateFormatterLock = NSLock()
    private static let sharedDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()

    private init() {}

    var rootDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        if !FileManager.default.fileExists(atPath: docs.path) {
            try? FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true, attributes: nil)
        }
        return docs
    }

    var trashDirectory: URL {
        let dir = rootDirectory.appendingPathComponent(Self.trashDirName, isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        }
        return dir
    }

    private var manifestURL: URL {
        trashDirectory.appendingPathComponent(manifestFileName)
    }

    func relativePath(of url: URL) -> String {
        let rootStd = rootDirectory.standardizedFileURL.path
        let targetStd = url.standardizedFileURL.path
        if targetStd == rootStd { return "" }
        let prefix = rootStd.hasSuffix("/") ? rootStd : (rootStd + "/")
        if targetStd.hasPrefix(prefix) {
            return String(targetStd.dropFirst(prefix.count))
        }
        return url.lastPathComponent
    }

    func listDirectory(at dir: URL, sortColumn: FileSortColumn, sortOrder: FileSortOrder) -> [ManagedFileItem] {
        let fm = FileManager.default
        let target = fm.fileExists(atPath: dir.path) ? dir : rootDirectory
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey]
        guard let urls = try? fm.contentsOfDirectory(at: target, includingPropertiesForKeys: Array(keys), options: []) else {
            return []
        }

        var dirs: [ManagedFileItem] = []
        var files: [ManagedFileItem] = []

        for u in urls {
            let name = u.lastPathComponent
            if name == Self.trashDirName || name == ".DS_Store" { continue }
            let vals = try? u.resourceValues(forKeys: keys)
            let isDir = vals?.isDirectory ?? false
            let modDate = vals?.contentModificationDate ?? Date(timeIntervalSince1970: 0)
            let dateText = Self.formatDate(modDate)
            let sym = Self.sfSymbolInfo(isDirectory: isDir, fileName: name)

            if isDir {
                let children = (try? fm.contentsOfDirectory(atPath: u.path))?.filter { $0 != Self.trashDirName && $0 != ".DS_Store" }.count ?? 0
                dirs.append(
                    ManagedFileItem(
                        url: u,
                        name: name,
                        isDirectory: true,
                        modifiedDate: modDate,
                        byteSize: 0,
                        childCount: children,
                        formattedDate: dateText,
                        formattedSize: "\(children) 项",
                        symbolName: sym.symbol,
                        symbolColor: sym.color
                    )
                )
            } else {
                let sz = Int64(vals?.fileSize ?? 0)
                files.append(
                    ManagedFileItem(
                        url: u,
                        name: name,
                        isDirectory: false,
                        modifiedDate: modDate,
                        byteSize: sz,
                        childCount: 0,
                        formattedDate: dateText,
                        formattedSize: Self.formatSize(sz),
                        symbolName: sym.symbol,
                        symbolColor: sym.color
                    )
                )
            }
        }

        let sorter: (ManagedFileItem, ManagedFileItem) -> Bool = { a, b in
            if sortColumn == .none || sortOrder == .none {
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            let asc = (sortOrder == .ascending)
            switch sortColumn {
            case .name:
                let res = a.name.localizedStandardCompare(b.name)
                return asc ? (res == .orderedAscending) : (res == .orderedDescending)
            case .date:
                if a.modifiedDate == b.modifiedDate {
                    return a.name.localizedStandardCompare(b.name) == .orderedAscending
                }
                return asc ? (a.modifiedDate < b.modifiedDate) : (a.modifiedDate > b.modifiedDate)
            case .size:
                if a.isDirectory && b.isDirectory {
                    return asc ? (a.childCount < b.childCount) : (a.childCount > b.childCount)
                }
                if a.byteSize == b.byteSize {
                    return a.name.localizedStandardCompare(b.name) == .orderedAscending
                }
                return asc ? (a.byteSize < b.byteSize) : (a.byteSize > b.byteSize)
            case .none:
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }

        dirs.sort(by: sorter)
        files.sort(by: sorter)
        return dirs + files
    }

    func renameItem(_ item: ManagedFileItem, to newNameRaw: String) -> Result<URL, Error> {
        let newName = newNameRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        if newName.isEmpty {
            return .failure(NSError(domain: "MFiles", code: 1, userInfo: [NSLocalizedDescriptionKey: "名称不能为空"]))
        }
        if newName == "." || newName == ".." || newName.contains("/") || newName.contains("\\") {
            return .failure(NSError(domain: "MFiles", code: 2, userInfo: [NSLocalizedDescriptionKey: "名称不能包含斜杠或非法字符"]))
        }
        if newName == item.name {
            return .success(item.url)
        }
        let dest = item.url.deletingLastPathComponent().appendingPathComponent(newName)
        if FileManager.default.fileExists(atPath: dest.path) {
            return .failure(NSError(domain: "MFiles", code: 3, userInfo: [NSLocalizedDescriptionKey: "当前目录已存在同名文件或文件夹"]))
        }
        do {
            try FileManager.default.moveItem(at: item.url, to: dest)
            return .success(dest)
        } catch {
            return .failure(error)
        }
    }

    func moveToTrash(_ items: [ManagedFileItem]) -> Int {
        let fm = FileManager.default
        var manifest = loadManifest()
        var moved = 0

        for item in items {
            guard fm.fileExists(atPath: item.url.path) else { continue }
            let rel = relativePath(of: item.url)
            let trashId = UUID().uuidString
            let slotDir = trashDirectory.appendingPathComponent(trashId, isDirectory: true)
            do {
                try fm.createDirectory(at: slotDir, withIntermediateDirectories: true, attributes: nil)
                let dest = slotDir.appendingPathComponent(item.name)
                let totalBytes = calculateTotalSize(item.url)
                try fm.moveItem(at: item.url, to: dest)
                let entry = TrashFileItem(
                    trashId: trashId,
                    name: item.name,
                    originalRelativePath: rel,
                    isDirectory: item.isDirectory,
                    deletedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                    byteSize: totalBytes
                )
                manifest.insert(entry, at: 0)
                moved += 1
            } catch {
                try? fm.removeItem(at: slotDir)
            }
        }
        saveManifest(manifest)
        return moved
    }

    func listTrash(sortColumn: FileSortColumn, sortOrder: FileSortOrder) -> [TrashFileItem] {
        let fm = FileManager.default
        let raw = loadManifest()
        let valid = raw.filter {
            let itemUrl = trashDirectory.appendingPathComponent($0.trashId).appendingPathComponent($0.name)
            return fm.fileExists(atPath: itemUrl.path)
        }
        if valid.count != raw.count {
            saveManifest(valid)
        }
        if sortColumn == .none || sortOrder == .none {
            return valid
        }
        let asc = (sortOrder == .ascending)
        return valid.sorted { a, b in
            switch sortColumn {
            case .name:
                let res = a.name.localizedStandardCompare(b.name)
                return asc ? (res == .orderedAscending) : (res == .orderedDescending)
            case .date:
                return asc ? (a.deletedAtMs < b.deletedAtMs) : (a.deletedAtMs > b.deletedAtMs)
            case .size:
                return asc ? (a.byteSize < b.byteSize) : (a.byteSize > b.byteSize)
            case .none:
                return false
            }
        }
    }

    func restoreFromTrash(_ items: [TrashFileItem]) -> Result<Int, Error> {
        let fm = FileManager.default
        var manifest = loadManifest()
        var restored = 0

        for item in items {
            let slotDir = trashDirectory.appendingPathComponent(item.trashId, isDirectory: true)
            let srcUrl = slotDir.appendingPathComponent(item.name)
            guard fm.fileExists(atPath: srcUrl.path) else {
                manifest.removeAll { $0.trashId == item.trashId }
                continue
            }

            let segments = item.originalRelativePath
                .split(separator: "/")
                .map(String.init)
                .filter { !$0.isEmpty && $0 != "." && $0 != ".." }

            guard !segments.isEmpty else {
                saveManifest(manifest)
                return .failure(NSError(domain: "MFiles", code: 10, userInfo: [NSLocalizedDescriptionKey: "无法还原「\(item.name)」：原始路径无效"]))
            }

            var cursor = rootDirectory
            if segments.count > 1 {
                for seg in segments.dropLast() {
                    let nextDir = cursor.appendingPathComponent(seg, isDirectory: true)
                    var isDirObj: ObjCBool = false
                    if fm.fileExists(atPath: nextDir.path, isDirectory: &isDirObj) {
                        if !isDirObj.boolValue {
                            saveManifest(manifest)
                            return .failure(NSError(domain: "MFiles", code: 11, userInfo: [
                                NSLocalizedDescriptionKey: "路径冲突：同名文件「\(seg)」占用了目录路径，已停止还原「\(item.name)」"
                            ]))
                        }
                    } else {
                        do {
                            try fm.createDirectory(at: nextDir, withIntermediateDirectories: false, attributes: nil)
                        } catch {
                            saveManifest(manifest)
                            return .failure(error)
                        }
                    }
                    cursor = nextDir
                }
            }

            let destUrl = cursor.appendingPathComponent(segments.last!)
            if fm.fileExists(atPath: destUrl.path) {
                saveManifest(manifest)
                return .failure(NSError(domain: "MFiles", code: 12, userInfo: [
                    NSLocalizedDescriptionKey: "还原冲突：目标位置已存在同名文件或文件夹「\(destUrl.lastPathComponent)」，已停止还原"
                ]))
            }

            do {
                try fm.moveItem(at: srcUrl, to: destUrl)
                try? fm.removeItem(at: slotDir)
                manifest.removeAll { $0.trashId == item.trashId }
                restored += 1
            } catch {
                saveManifest(manifest)
                return .failure(error)
            }
        }

        saveManifest(manifest)
        return .success(restored)
    }

    func deletePermanently(_ items: [TrashFileItem]) -> Int {
        let fm = FileManager.default
        var manifest = loadManifest()
        var deleted = 0
        for item in items {
            let slotDir = trashDirectory.appendingPathComponent(item.trashId, isDirectory: true)
            try? fm.removeItem(at: slotDir)
            let before = manifest.count
            manifest.removeAll { $0.trashId == item.trashId }
            if manifest.count < before { deleted += 1 }
        }
        saveManifest(manifest)
        return deleted
    }

    func emptyTrash() {
        let fm = FileManager.default
        if let contents = try? fm.contentsOfDirectory(at: trashDirectory, includingPropertiesForKeys: nil, options: []) {
            for u in contents {
                try? fm.removeItem(at: u)
            }
        }
        saveManifest([])
    }

    private func loadManifest() -> [TrashFileItem] {
        guard let data = try? Data(contentsOf: manifestURL),
              let list = try? JSONDecoder().decode([TrashFileItem].self, from: data) else {
            return []
        }
        return list
    }

    private func saveManifest(_ list: [TrashFileItem]) {
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: manifestURL, options: .atomic)
        }
    }

    private func calculateTotalSize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }
        var sum: Int64 = 0
        if let sub = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey], options: []) {
            for case let fileUrl as URL in sub {
                let sz = (try? fileUrl.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                sum += Int64(sz)
            }
        }
        return sum
    }

    static func formatSize(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024.0 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024.0
        if mb < 1024.0 { return String(format: "%.2f MB", mb) }
        let gb = mb / 1024.0
        return String(format: "%.2f GB", gb)
    }

    static func formatDate(_ date: Date) -> String {
        dateFormatterLock.lock()
        defer { dateFormatterLock.unlock() }
        return sharedDateFormatter.string(from: date)
    }

    static func sfSymbolInfo(isDirectory: Bool, fileName: String) -> (symbol: String, color: Color) {
        if isDirectory {
            return ("folder.fill", .accentColor)
        }
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tiff", "svg", "ico":
            return ("photo", .green)
        case "mp4", "mov", "m4v", "avi", "mkv", "flv", "wmv", "webm", "3gp":
            return ("film", .purple)
        case "mp3", "wav", "m4a", "aac", "flac", "ogg", "wma", "aiff":
            return ("music.note", .pink)
        case "zip", "rar", "7z", "tar", "gz", "bz2", "xz", "iso", "dmg", "ipa", "apk":
            return ("archivebox", .orange)
        case "txt", "md", "rtf", "pdf", "doc", "docx", "xls", "xlsx", "csv", "ppt", "pptx",
             "json", "xml", "html", "css", "js", "ts", "swift", "kt", "java", "py", "cpp", "c", "h", "log", "ini":
            return ("doc.text", .blue)
        default:
            return ("doc", .secondary)
        }
    }
}

private struct FileRowGestureBridge: UIViewRepresentable {
    var onTap: () -> Void
    var onLongPress: () -> Void

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .clear

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false

        let lp = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        lp.minimumPressDuration = 0.45
        lp.allowableMovement = 10
        lp.cancelsTouchesInView = false

        v.addGestureRecognizer(tap)
        v.addGestureRecognizer(lp)
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onLongPress = onLongPress
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onTap: onTap, onLongPress: onLongPress)
    }

    final class Coordinator: NSObject {
        var onTap: () -> Void
        var onLongPress: () -> Void
        private var didTriggerLongPress = false

        init(onTap: @escaping () -> Void, onLongPress: @escaping () -> Void) {
            self.onTap = onTap
            self.onLongPress = onLongPress
        }

        @objc func handleTap(_ gr: UITapGestureRecognizer) {
            if gr.state == .ended {
                if didTriggerLongPress {
                    didTriggerLongPress = false
                    return
                }
                onTap()
            }
        }

        @objc func handleLongPress(_ gr: UILongPressGestureRecognizer) {
            if gr.state == .began {
                didTriggerLongPress = true
                onLongPress()
            } else if gr.state == .ended || gr.state == .cancelled || gr.state == .failed {
                DispatchQueue.main.async {
                    self.didTriggerLongPress = false
                }
            }
        }
    }
}

private struct ScrollOffsetObserver: UIViewRepresentable {
    var onScroll: () -> Void

    func makeUIView(context: Context) -> ObserverView {
        let v = ObserverView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.onScroll = onScroll
        return v
    }

    func updateUIView(_ uiView: ObserverView, context: Context) {
        uiView.onScroll = onScroll
    }

    final class ObserverView: UIView {
        var onScroll: (() -> Void)?
        private var obs: NSKeyValueObservation?
        private var lastY: CGFloat = 0

        override func didMoveToWindow() {
            super.didMoveToWindow()
            obs?.invalidate()
            obs = nil
            guard window != nil else { return }
            var cur = superview
            while let v = cur {
                if let sv = v as? UIScrollView {
                    lastY = sv.contentOffset.y
                    obs = sv.observe(\.contentOffset, options: [.new]) { [weak self] scrollView, _ in
                        guard let self = self else { return }
                        let newY = scrollView.contentOffset.y
                        if abs(newY - self.lastY) > 1.5 {
                            self.lastY = newY
                            DispatchQueue.main.async {
                                self.onScroll?()
                            }
                        }
                    }
                    break
                }
                cur = v.superview
            }
        }

        deinit {
            obs?.invalidate()
        }
    }
}

// 点击浮动操作工具栏外部的空白/其他区域时自动收起工具栏
private final class OutsideToolbarTouchRecognizer: UIGestureRecognizer {
    var isActive: Bool = false
    var excludedGlobalRect: CGRect = .zero
    var onOutsideTouch: (() -> Void)?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        requiresExclusiveTouchType = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard isActive, let touch = touches.first else {
            state = .failed
            return
        }
        let globalPt = touch.location(in: nil)
        if !excludedGlobalRect.isEmpty && excludedGlobalRect.contains(globalPt) {
            state = .failed
            return
        }
        onOutsideTouch?()
        state = .failed
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
}

private struct OutsideToolbarDismissBridge: UIViewRepresentable {
    var isActive: Bool
    var toolbarGlobalRect: CGRect
    var onDismiss: () -> Void

    func makeUIView(context: Context) -> HostView {
        let v = HostView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.updateState(isActive: isActive, rect: toolbarGlobalRect, onDismiss: onDismiss)
        return v
    }

    func updateUIView(_ uiView: HostView, context: Context) {
        uiView.updateState(isActive: isActive, rect: toolbarGlobalRect, onDismiss: onDismiss)
    }

    final class HostView: UIView {
        private let recognizer = OutsideToolbarTouchRecognizer(target: nil, action: nil)
        private weak var attachedWindow: UIWindow?

        func updateState(isActive: Bool, rect: CGRect, onDismiss: @escaping () -> Void) {
            recognizer.isActive = isActive
            recognizer.excludedGlobalRect = rect
            recognizer.onOutsideTouch = onDismiss
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let prev = attachedWindow, prev !== window {
                prev.removeGestureRecognizer(recognizer)
                attachedWindow = nil
            }
            if let win = window, attachedWindow !== win {
                win.addGestureRecognizer(recognizer)
                attachedWindow = win
            }
        }

        deinit {
            attachedWindow?.removeGestureRecognizer(recognizer)
        }
    }
}

private struct SendToPairedDevicesModal: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var didDismiss = false

    let filesToSend: [URL]
    let pairedDevices: [FileSendTargetDevice]
    let onSelectDevice: (FileSendTargetDevice) -> Void
    let onDismiss: () -> Void

    private func triggerDismiss() {
        guard !didDismiss else { return }
        didDismiss = true
        onDismiss()
    }

    var body: some View {
        let isDark = (colorScheme == .dark)
        let modalBg = isDark ? Color(red: 0.14, green: 0.14, blue: 0.16) : Color.white
        let rowBg = isDark ? Color(red: 0.21, green: 0.21, blue: 0.24) : Color(.secondarySystemBackground)
        let strokeColor = isDark ? Color.white.opacity(0.18) : Color.black.opacity(0.08)

        ZStack {
            Color.black.opacity(isDark ? 0.55 : 0.38)
                .edgesIgnoringSafeArea(.all)
                .contentShape(Rectangle())
                .onTapGesture { triggerDismiss() }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 8)
                        .onChanged { _ in
                            triggerDismiss()
                        }
                )

            VStack(spacing: 0) {
                Spacer()
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("发送至已配对设备")
                            .font(.headline)
                        Spacer()
                        Button(action: triggerDismiss) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 20))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(PlainButtonStyle())
                    }

                    Text(filesToSend.count == 1 ? "待发送：\(filesToSend[0].lastPathComponent)" : "待发送：共 \(filesToSend.count) 个文件")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)

                    if pairedDevices.isEmpty {
                        Text("暂无已配对设备，请先在主页连接设备")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                    } else {
                        ScrollView {
                            VStack(spacing: 8) {
                                ForEach(pairedDevices) { dev in
                                    Button {
                                        onSelectDevice(dev)
                                    } label: {
                                        HStack {
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(dev.name.isEmpty ? dev.ip : dev.name)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundColor(.primary)
                                                Text("\(dev.ip) · \(dev.connected ? "在线" : "离线（点击自动连接）")")
                                                    .font(.caption)
                                                    .foregroundColor(dev.connected ? .green : .secondary)
                                            }
                                            Spacer()
                                            Text("发送")
                                                .font(.subheadline.weight(.medium))
                                                .foregroundColor(.accentColor)
                                        }
                                        .padding(12)
                                        .background(rowBg)
                                        .cornerRadius(10)
                                    }
                                    .buttonStyle(PlainButtonStyle())
                                }
                            }
                        }
                        .frame(maxHeight: 260)
                    }
                }
                .padding(16)
                .background(modalBg)
                .cornerRadius(16)
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(strokeColor, lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(isDark ? 0.5 : 0.25), radius: 14, x: 0, y: 4)
                .padding(.horizontal, 12)
                .padding(.bottom, 72)
            }
        }
    }
}

struct FileManagerTabView: View {
    @Environment(\.colorScheme) private var colorScheme

    var pairedDevicesProvider: () -> [FileSendTargetDevice]
    var onSendFilesToDevice: ([URL], FileSendTargetDevice) -> Void

    private static let kIsTrashKey = "mfiles_fm_is_trash_mode"
    private static let kSortColKey = "mfiles_fm_sort_col"
    private static let kSortOrderKey = "mfiles_fm_sort_order"

    @State private var isTrashMode: Bool = UserDefaults.standard.bool(forKey: "mfiles_fm_is_trash_mode")
    @State private var sortColumn: FileSortColumn = FileSortColumn(rawValue: UserDefaults.standard.integer(forKey: "mfiles_fm_sort_col")) ?? .none
    @State private var sortOrder: FileSortOrder = FileSortOrder(rawValue: UserDefaults.standard.integer(forKey: "mfiles_fm_sort_order")) ?? .none

    @State private var currentDir: URL = AppFileStorageService.shared.rootDirectory
    @State private var allFiles: [ManagedFileItem] = []
    @State private var allTrash: [TrashFileItem] = []
    @State private var dirCache: [String: [ManagedFileItem]] = [:]
    @State private var loadGeneration: Int = 0
    @State private var scrollTopTrigger: Int = 0

    @State private var searchText: String = ""
    @State private var debouncedQuery: String = ""
    @State private var searchWorkItem: DispatchWorkItem?

    @State private var isMultiSelect: Bool = false
    @State private var selectedPaths: Set<String> = []
    @State private var singleActionFile: ManagedFileItem?
    @State private var singleActionTrash: TrashFileItem?
    @State private var singleActionAnchorRect: CGRect = .zero
    @State private var activeToolbarGlobalRect: CGRect = .zero

    @State private var pendingSendFiles: [URL]?
    @State private var toastMessage: String?
    @State private var toastWorkItem: DispatchWorkItem?

    private var isSubDirectory: Bool {
        currentDir.standardizedFileURL.path != AppFileStorageService.shared.rootDirectory.standardizedFileURL.path
    }

    private var filteredFiles: [ManagedFileItem] {
        let kw = debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !kw.isEmpty else { return allFiles }
        return allFiles.filter { $0.name.lowercased().contains(kw) }
    }

    private var filteredTrash: [TrashFileItem] {
        let kw = debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !kw.isEmpty else { return allTrash }
        return allTrash.filter {
            $0.name.lowercased().contains(kw) || $0.originalRelativePath.lowercased().contains(kw)
        }
    }

    private func rowBackgroundColor(for index: Int) -> Color {
        if colorScheme == .dark {
            return (index % 2 == 0)
                ? Color.black
                : Color(red: 0.063, green: 0.165, blue: 0.102)
        } else {
            return (index % 2 == 0)
                ? Color.white
                : Color(red: 0.918, green: 0.969, blue: 0.933)
        }
    }

    private func showToast(_ text: String) {
        toastWorkItem?.cancel()
        toastMessage = text
        let item = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.2)) {
                self.toastMessage = nil
            }
        }
        toastWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: item)
    }

    private func dirCacheKey(for dir: URL, col: FileSortColumn, order: FileSortOrder) -> String {
        return "\(dir.standardizedFileURL.path)|\(col.rawValue)|\(order.rawValue)"
    }

    private func navigateToDirectory(_ targetDir: URL) {
        exitMultiSelect()
        let key = dirCacheKey(for: targetDir, col: sortColumn, order: sortOrder)
        let cached = dirCache[key]
        // 同步切换目录与列表（命中缓存直接展示，未命中立即清空旧列表），消除刷新残留帧
        loadGeneration += 1
        currentDir = targetDir
        allFiles = cached ?? []
        scrollTopTrigger += 1
        reloadData()
    }

    private func reloadData() {
        let trash = isTrashMode
        let col = sortColumn
        let order = sortOrder
        let dir = currentDir
        loadGeneration += 1
        let expectedGen = loadGeneration

        DispatchQueue.global(qos: .userInitiated).async {
            if trash {
                let items = AppFileStorageService.shared.listTrash(sortColumn: col, sortOrder: order)
                DispatchQueue.main.async {
                    if self.isTrashMode && self.loadGeneration == expectedGen {
                        self.allTrash = items
                    }
                }
            } else {
                let items = AppFileStorageService.shared.listDirectory(at: dir, sortColumn: col, sortOrder: order)
                let key = "\(dir.standardizedFileURL.path)|\(col.rawValue)|\(order.rawValue)"
                DispatchQueue.main.async {
                    if !self.isTrashMode && self.loadGeneration == expectedGen {
                        let prev = self.dirCache[key]
                        self.dirCache[key] = items
                        if prev != items || self.allFiles.isEmpty {
                            self.allFiles = items
                        }
                    }
                }
            }
        }
    }

    private func cycleSort(column: FileSortColumn) {
        if sortColumn != column {
            sortColumn = column
            sortOrder = .ascending
        } else {
            switch sortOrder {
            case .none:
                sortOrder = .ascending
            case .ascending:
                sortOrder = .descending
            case .descending:
                sortOrder = .none
                sortColumn = .none
            }
        }
        UserDefaults.standard.set(sortColumn.rawValue, forKey: Self.kSortColKey)
        UserDefaults.standard.set(sortOrder.rawValue, forKey: Self.kSortOrderKey)
        if !isTrashMode {
            let key = dirCacheKey(for: currentDir, col: sortColumn, order: sortOrder)
            if let cached = dirCache[key] {
                allFiles = cached
            }
        }
        reloadData()
    }

    private func sortHeaderTitle(_ base: String, col: FileSortColumn) -> String {
        guard sortColumn == col, sortOrder != .none else { return base }
        return sortOrder == .ascending ? "\(base) ▲" : "\(base) ▼"
    }

    private func exitMultiSelect() {
        isMultiSelect = false
        selectedPaths.removeAll()
        singleActionFile = nil
        singleActionTrash = nil
        activeToolbarGlobalRect = .zero
    }

    private func promptRename(item: ManagedFileItem) {
        guard let presenter = TopVCNavigator.topMostViewController() else { return }
        let alert = UIAlertController(title: "重命名", message: nil, preferredStyle: .alert)
        alert.addTextField { tf in
            tf.text = item.name
            tf.clearButtonMode = .whileEditing
            if !item.isDirectory, let dotRange = item.name.range(of: ".", options: .backwards) {
                let stemEnd = item.name.distance(from: item.name.startIndex, to: dotRange.lowerBound)
                if stemEnd > 0, let start = tf.beginningOfDocument as UITextPosition?,
                   let end = tf.position(from: start, offset: stemEnd) {
                    tf.selectedTextRange = tf.textRange(from: start, to: end)
                }
            }
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel, handler: nil))
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
            let newName = alert.textFields?.first?.text ?? ""
            let result = AppFileStorageService.shared.renameItem(item, to: newName)
            switch result {
            case .success:
                self.dirCache.removeAll()
                self.showToast("重命名成功")
                self.reloadData()
            case .failure(let err):
                let errAlert = UIAlertController(title: "重命名失败", message: err.localizedDescription, preferredStyle: .alert)
                errAlert.addAction(UIAlertAction(title: "确定", style: .default, handler: nil))
                presenter.present(errAlert, animated: true, completion: nil)
            }
        })
        presenter.present(alert, animated: true, completion: nil)
    }

    private func confirmEmptyTrash() {
        guard let presenter = TopVCNavigator.topMostViewController() else { return }
        let alert = UIAlertController(
            title: "清空回收站",
            message: "确定要彻底删除回收站中的所有文件吗？此操作无法恢复。",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "取消", style: .cancel, handler: nil))
        alert.addAction(UIAlertAction(title: "清空", style: .destructive) { _ in
            self.exitMultiSelect()
            DispatchQueue.global(qos: .userInitiated).async {
                AppFileStorageService.shared.emptyTrash()
                DispatchQueue.main.async {
                    self.showToast("已清空回收站")
                    self.reloadData()
                }
            }
        })
        presenter.present(alert, animated: true, completion: nil)
    }

    private func confirmPermanentDelete(_ items: [TrashFileItem]) {
        guard !items.isEmpty, let presenter = TopVCNavigator.topMostViewController() else { return }
        let alert = UIAlertController(
            title: "彻底删除",
            message: "确定要从磁盘彻底删除选中的 \(items.count) 项吗？此操作无法撤销。",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "取消", style: .cancel, handler: nil))
        alert.addAction(UIAlertAction(title: "彻底删除", style: .destructive) { _ in
            self.exitMultiSelect()
            DispatchQueue.global(qos: .userInitiated).async {
                let n = AppFileStorageService.shared.deletePermanently(items)
                DispatchQueue.main.async {
                    if n > 0 { self.showToast("已彻底删除 \(n) 项") }
                    self.reloadData()
                }
            }
        })
        presenter.present(alert, animated: true, completion: nil)
    }

    private func performRestore(_ items: [TrashFileItem]) {
        guard !items.isEmpty else { return }
        exitMultiSelect()
        DispatchQueue.global(qos: .userInitiated).async {
            let res = AppFileStorageService.shared.restoreFromTrash(items)
            DispatchQueue.main.async {
                self.dirCache.removeAll()
                switch res {
                case .success(let count):
                    self.showToast("已成功还原 \(count) 项")
                    self.reloadData()
                case .failure(let err):
                    if let presenter = TopVCNavigator.topMostViewController() {
                        let alert = UIAlertController(title: "还原冲突", message: err.localizedDescription, preferredStyle: .alert)
                        alert.addAction(UIAlertAction(title: "确定", style: .default, handler: nil))
                        presenter.present(alert, animated: true, completion: nil)
                    }
                    self.reloadData()
                }
            }
        }
    }

    private func triggerSendItems(_ items: [ManagedFileItem]) {
        var urls: [URL] = []
        for item in items {
            if item.isDirectory {
                if let sub = try? FileManager.default.contentsOfDirectory(at: item.url, includingPropertiesForKeys: [.isDirectoryKey], options: []) {
                    for u in sub {
                        let name = u.lastPathComponent
                        if name == AppFileStorageService.trashDirName || name == ".DS_Store" { continue }
                        if (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true {
                            urls.append(u)
                        }
                    }
                }
            } else {
                urls.append(item.url)
            }
        }
        guard !urls.isEmpty else {
            showToast("没有可发送的文件（请先进入文件夹选择具体文件）")
            return
        }
        pendingSendFiles = urls
    }

    var body: some View {
        let hasSingleActionBar = (!isMultiSelect && (singleActionFile != nil || singleActionTrash != nil))

        GeometryReader { containerGeo in
            ZStack(alignment: .top) {
                OutsideToolbarDismissBridge(
                    isActive: hasSingleActionBar,
                    toolbarGlobalRect: activeToolbarGlobalRect,
                    onDismiss: {
                        singleActionFile = nil
                        singleActionTrash = nil
                        activeToolbarGlobalRect = .zero
                    }
                )
                .frame(width: 0, height: 0)

                VStack(alignment: .leading, spacing: 10) {
                    // 标题栏：文件管理 + 清空回收站（文件模式下不可见占位，确保与“回收站”和“传输历史”Y 轴对齐）
                    HStack {
                        Text("文件管理")
                            .font(.title2.weight(.bold))
                        Spacer()
                        Button(action: confirmEmptyTrash) {
                            Text("清空回收站")
                                .font(.subheadline.weight(.medium))
                                .foregroundColor(.red)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Color.red.opacity(0.14))
                                .cornerRadius(8)
                        }
                        .buttonStyle(PlainButtonStyle())
                        .opacity(isTrashMode ? 1.0 : 0.0)
                        .disabled(!isTrashMode)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 14)

                    // 并排切换按钮：文件 | 回收站
                    Picker("", selection: Binding(
                        get: { isTrashMode ? 1 : 0 },
                        set: { newVal in
                            let toTrash = (newVal == 1)
                            if toTrash != isTrashMode {
                                isTrashMode = toTrash
                                UserDefaults.standard.set(toTrash, forKey: Self.kIsTrashKey)
                                exitMultiSelect()
                                reloadData()
                            }
                        }
                    )) {
                        Text("文件").tag(0)
                        Text("回收站").tag(1)
                    }
                    .pickerStyle(SegmentedPickerStyle())
                    .padding(.horizontal, 16)

                    // 第 2 行：搜索框（延迟 250ms 模糊搜索）
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 14))
                            .foregroundColor(.secondary)

                        TextField(isTrashMode ? "搜索回收站..." : "搜索文件...", text: $searchText)
                            .font(.subheadline)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)

                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 15))
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(8)
                    .padding(.horizontal, 16)

                    // 第 3 行：Filza 风格 3 列可点击排序表头（名称 | 日期 | 大小）
                    HStack(spacing: 0) {
                        Button { cycleSort(column: .name) } label: {
                            Text(sortHeaderTitle("名称", col: .name))
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.primary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(PlainButtonStyle())

                        Divider().frame(height: 14)

                        Button { cycleSort(column: .date) } label: {
                            Text(sortHeaderTitle("日期", col: .date))
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.primary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(PlainButtonStyle())

                        Divider().frame(height: 14)

                        Button { cycleSort(column: .size) } label: {
                            Text(sortHeaderTitle("大小", col: .size))
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.primary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(8)
                    .padding(.horizontal, 16)

                    // 文件 / 回收站列表（使用 LazyVStack 按需懒加载可见页及缓冲行，消除大目录卡顿）
                    ScrollViewReader { scrollProxy in
                        ScrollView(.vertical, showsIndicators: true) {
                            LazyVStack(spacing: 6) {
                                Color.clear
                                    .frame(height: 0)
                                    .id("FM_TOP_ANCHOR")
                                    .background(
                                        ScrollOffsetObserver {
                                            if singleActionFile != nil || singleActionTrash != nil {
                                                singleActionFile = nil
                                                singleActionTrash = nil
                                                activeToolbarGlobalRect = .zero
                                            }
                                        }
                                    )

                                if !isTrashMode {
                                    let list = filteredFiles
                                    let showParentRow = isSubDirectory

                                    if showParentRow {
                                        let rel = AppFileStorageService.shared.relativePath(of: currentDir)
                                        ZStack(alignment: .leading) {
                                            // 隐藏的等高参照骨架，保证“..”行高与普通文件/文件夹行逐像素一致
                                            VStack(alignment: .leading, spacing: 4) {
                                                Text("..")
                                                    .font(.subheadline.weight(.semibold))
                                                    .lineLimit(1)
                                                Text("0000-00-00 00:00:00")
                                                    .font(.caption2)
                                                    .lineLimit(1)
                                            }
                                            .opacity(0)
                                            .accessibility(hidden: true)

                                            HStack(alignment: .center, spacing: 8) {
                                                Image(systemName: "folder.fill")
                                                    .font(.system(size: 15))
                                                    .foregroundColor(.accentColor)
                                                    .frame(width: 22, alignment: .center)

                                                Text("..")
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundColor(.primary)

                                                Text("根目录 / \(rel)")
                                                    .font(.caption2)
                                                    .foregroundColor(.secondary)
                                                    .lineLimit(2)
                                                    .fixedSize(horizontal: false, vertical: true)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                            }
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 9)
                                        .background(rowBackgroundColor(for: 0))
                                        .cornerRadius(8)
                                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.22), lineWidth: 0.8))
                                        .overlay(
                                            FileRowGestureBridge(
                                                onTap: {
                                                    navigateToDirectory(currentDir.deletingLastPathComponent())
                                                },
                                                onLongPress: {}
                                            )
                                        )
                                    }

                                    if list.isEmpty && !showParentRow {
                                        Text(debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "当前目录为空" : "未找到匹配的文件")
                                            .font(.footnote)
                                            .foregroundColor(.secondary)
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 32)
                                    } else {
                                        ForEach(Array(list.enumerated()), id: \.element.id) { idx, item in
                                            let rowIdx = idx + (showParentRow ? 1 : 0)
                                            let isChecked = selectedPaths.contains(item.id)
                                            let triggerLongPress = {
                                                let gen = UIImpactFeedbackGenerator(style: .medium)
                                                gen.impactOccurred()
                                                if !isMultiSelect {
                                                    singleActionFile = nil
                                                    activeToolbarGlobalRect = .zero
                                                    isMultiSelect = true
                                                    selectedPaths.removeAll()
                                                }
                                                selectedPaths.insert(item.id)
                                            }

                                            HStack(spacing: 8) {
                                                if isMultiSelect {
                                                    Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                                                        .font(.system(size: 19))
                                                        .foregroundColor(isChecked ? .accentColor : .secondary)
                                                }

                                                Image(systemName: item.symbolName)
                                                    .font(.system(size: 15))
                                                    .foregroundColor(item.symbolColor)
                                                    .frame(width: 22, alignment: .center)

                                                VStack(alignment: .leading, spacing: 4) {
                                                    Text(item.name)
                                                        .font(.subheadline.weight(item.isDirectory ? .semibold : .regular))
                                                        .foregroundColor(.primary)
                                                        .lineLimit(1)

                                                    Text("\(item.formattedDate)   ·   \(item.formattedSize)")
                                                        .font(.caption2)
                                                        .foregroundColor(.secondary)
                                                        .lineLimit(1)
                                                }
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                            }
                                            .padding(.leading, 12)
                                            .padding(.trailing, isMultiSelect ? 12 : 44)
                                            .padding(.vertical, 9)
                                            .background(rowBackgroundColor(for: rowIdx))
                                            .cornerRadius(8)
                                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.22), lineWidth: 0.8))
                                            .overlay(
                                                FileRowGestureBridge(
                                                    onTap: {
                                                        if isMultiSelect {
                                                            if selectedPaths.contains(item.id) {
                                                                selectedPaths.remove(item.id)
                                                            } else {
                                                                selectedPaths.insert(item.id)
                                                            }
                                                        } else if singleActionFile != nil {
                                                            singleActionFile = nil
                                                            activeToolbarGlobalRect = .zero
                                                        } else {
                                                            if item.isDirectory {
                                                                navigateToDirectory(item.url)
                                                            } else {
                                                                triggerSendItems([item])
                                                            }
                                                        }
                                                    },
                                                    onLongPress: triggerLongPress
                                                )
                                            )
                                            .overlay(
                                                GeometryReader { rowGeo in
                                                    HStack {
                                                        Spacer()
                                                        if !isMultiSelect {
                                                            Button {
                                                                let rect = rowGeo.frame(in: .named("FileManagerSpace"))
                                                                if singleActionFile?.id == item.id {
                                                                    singleActionFile = nil
                                                                    activeToolbarGlobalRect = .zero
                                                                } else {
                                                                    singleActionAnchorRect = rect
                                                                    singleActionFile = item
                                                                }
                                                            } label: {
                                                                Text("...")
                                                                    .font(.system(size: 16, weight: .bold))
                                                                    .foregroundColor(.secondary)
                                                                    .frame(width: 40, height: 38)
                                                                    .contentShape(Rectangle())
                                                            }
                                                            .buttonStyle(PlainButtonStyle())
                                                            .simultaneousGesture(
                                                                LongPressGesture(minimumDuration: 0.45)
                                                                    .onEnded { _ in
                                                                        triggerLongPress()
                                                                    }
                                                            )
                                                        }
                                                    }
                                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                                    .padding(.trailing, 4)
                                                }
                                            )
                                        }
                                    }
                                } else {
                                    // 回收站列表（同样使用 LazyVStack 懒加载）
                                    let trashList = filteredTrash
                                    if trashList.isEmpty {
                                        Text(debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "回收站为空" : "回收站中未找到匹配项")
                                            .font(.footnote)
                                            .foregroundColor(.secondary)
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 32)
                                    } else {
                                        ForEach(Array(trashList.enumerated()), id: \.element.id) { idx, item in
                                            let isChecked = selectedPaths.contains(item.trashId)
                                            let iconInfo = AppFileStorageService.sfSymbolInfo(isDirectory: item.isDirectory, fileName: item.name)
                                            let dateStr = AppFileStorageService.formatDate(Date(timeIntervalSince1970: Double(item.deletedAtMs) / 1000.0))
                                            let sizeStr = AppFileStorageService.formatSize(item.byteSize)

                                            HStack(spacing: 8) {
                                                if isMultiSelect {
                                                    Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                                                        .font(.system(size: 19))
                                                        .foregroundColor(isChecked ? .accentColor : .secondary)
                                                }

                                                Image(systemName: iconInfo.symbol)
                                                    .font(.system(size: 15))
                                                    .foregroundColor(iconInfo.color)
                                                    .frame(width: 22, alignment: .center)

                                                VStack(alignment: .leading, spacing: 4) {
                                                    Text(item.name)
                                                        .font(.subheadline.weight(item.isDirectory ? .semibold : .regular))
                                                        .foregroundColor(.primary)
                                                        .lineLimit(1)

                                                    Text("\(dateStr)   ·   \(sizeStr)   ·   原路径: \(item.originalRelativePath)")
                                                        .font(.caption2)
                                                        .foregroundColor(.secondary)
                                                        .lineLimit(1)
                                                }
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                            }
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 9)
                                            .background(rowBackgroundColor(for: idx))
                                            .cornerRadius(8)
                                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.22), lineWidth: 0.8))
                                            .overlay(
                                                GeometryReader { rowGeo in
                                                    FileRowGestureBridge(
                                                        onTap: {
                                                            if isMultiSelect {
                                                                if selectedPaths.contains(item.trashId) {
                                                                    selectedPaths.remove(item.trashId)
                                                                } else {
                                                                    selectedPaths.insert(item.trashId)
                                                                }
                                                            } else {
                                                                let rect = rowGeo.frame(in: .named("FileManagerSpace"))
                                                                if singleActionTrash?.trashId == item.trashId {
                                                                    singleActionTrash = nil
                                                                    activeToolbarGlobalRect = .zero
                                                                } else {
                                                                    singleActionAnchorRect = rect
                                                                    singleActionTrash = item
                                                                }
                                                            }
                                                        },
                                                        onLongPress: {
                                                            let gen = UIImpactFeedbackGenerator(style: .medium)
                                                            gen.impactOccurred()
                                                            if !isMultiSelect {
                                                                singleActionTrash = nil
                                                                activeToolbarGlobalRect = .zero
                                                                isMultiSelect = true
                                                                selectedPaths.removeAll()
                                                            }
                                                            selectedPaths.insert(item.trashId)
                                                        }
                                                    )
                                                }
                                            )
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.bottom, 128)
                        }
                        .onChange(of: scrollTopTrigger) { _ in
                            scrollProxy.scrollTo("FM_TOP_ANCHOR", anchor: .top)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.systemBackground))

                // 浮动操作工具栏：单行操作时放在当前文件下方；多选状态放在底部导航栏上方
                if !isTrashMode && isMultiSelect {
                    VStack {
                        Spacer()
                        floatingActionToolbar(items: [
                            ("全选", false, {
                                selectedPaths = Set(filteredFiles.map { $0.id })
                            }),
                            ("反选", false, {
                                let allIds = Set(filteredFiles.map { $0.id })
                                selectedPaths = allIds.subtracting(selectedPaths)
                            }),
                            ("删除", true, {
                                let chosen = filteredFiles.filter { selectedPaths.contains($0.id) }
                                guard !chosen.isEmpty else {
                                    showToast("请先勾选要删除的项目")
                                    return
                                }
                                exitMultiSelect()
                                DispatchQueue.global(qos: .userInitiated).async {
                                    let n = AppFileStorageService.shared.moveToTrash(chosen)
                                    DispatchQueue.main.async {
                                        self.dirCache.removeAll()
                                        if n > 0 { self.showToast("已将 \(n) 项移至回收站") }
                                        self.reloadData()
                                    }
                                }
                            }),
                            ("传送", false, {
                                let chosen = filteredFiles.filter { selectedPaths.contains($0.id) }
                                guard !chosen.isEmpty else {
                                    showToast("请先勾选要传送的文件")
                                    return
                                }
                                exitMultiSelect()
                                triggerSendItems(chosen)
                            }),
                            ("取消", false, {
                                exitMultiSelect()
                            })
                        ])
                        .padding(.horizontal, 12)
                        .padding(.bottom, 64)
                    }
                } else if !isTrashMode, let target = singleActionFile {
                    let toolbarHeight: CGFloat = 44
                    let bottomLimit = max(120, containerGeo.size.height - 64 - toolbarHeight)
                    let topOffset = min(max(singleActionAnchorRect.maxY + 4, 80), bottomLimit)
                    floatingActionToolbar(items: [
                        ("重命名", false, {
                            singleActionFile = nil
                            activeToolbarGlobalRect = .zero
                            promptRename(item: target)
                        }),
                        ("删除", true, {
                            singleActionFile = nil
                            activeToolbarGlobalRect = .zero
                            DispatchQueue.global(qos: .userInitiated).async {
                                let n = AppFileStorageService.shared.moveToTrash([target])
                                DispatchQueue.main.async {
                                    self.dirCache.removeAll()
                                    if n > 0 { self.showToast("已移至回收站") }
                                    self.reloadData()
                                }
                            }
                        }),
                        ("传送", false, {
                            singleActionFile = nil
                            activeToolbarGlobalRect = .zero
                            triggerSendItems([target])
                        }),
                        ("取消", false, {
                            singleActionFile = nil
                            activeToolbarGlobalRect = .zero
                        })
                    ], trackGlobalFrame: true)
                    .padding(.horizontal, 12)
                    .padding(.top, topOffset)
                } else if isTrashMode && isMultiSelect {
                    VStack {
                        Spacer()
                        floatingActionToolbar(items: [
                            ("全选", false, {
                                selectedPaths = Set(filteredTrash.map { $0.trashId })
                            }),
                            ("反选", false, {
                                let allIds = Set(filteredTrash.map { $0.trashId })
                                selectedPaths = allIds.subtracting(selectedPaths)
                            }),
                            ("还原", false, {
                                let chosen = filteredTrash.filter { selectedPaths.contains($0.trashId) }
                                performRestore(chosen)
                            }),
                            ("删除", true, {
                                let chosen = filteredTrash.filter { selectedPaths.contains($0.trashId) }
                                confirmPermanentDelete(chosen)
                            }),
                            ("取消", false, {
                                exitMultiSelect()
                            })
                        ])
                        .padding(.horizontal, 12)
                        .padding(.bottom, 64)
                    }
                } else if isTrashMode, let target = singleActionTrash {
                    let toolbarHeight: CGFloat = 44
                    let bottomLimit = max(120, containerGeo.size.height - 64 - toolbarHeight)
                    let topOffset = min(max(singleActionAnchorRect.maxY + 4, 80), bottomLimit)
                    floatingActionToolbar(items: [
                        ("还原", false, {
                            singleActionTrash = nil
                            activeToolbarGlobalRect = .zero
                            performRestore([target])
                        }),
                        ("删除", true, {
                            singleActionTrash = nil
                            activeToolbarGlobalRect = .zero
                            confirmPermanentDelete([target])
                        }),
                        ("取消", false, {
                            singleActionTrash = nil
                            activeToolbarGlobalRect = .zero
                        })
                    ], trackGlobalFrame: true)
                    .padding(.horizontal, 12)
                    .padding(.top, topOffset)
                }

                // 提示浮窗（自动适配浅色/深色模式）
                if let toast = toastMessage {
                    let isDark = (colorScheme == .dark)
                    VStack {
                        Spacer()
                        Text(toast)
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(isDark ? Color(red: 0.08, green: 0.09, blue: 0.11) : Color.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(
                                isDark
                                    ? Color(red: 0.92, green: 0.93, blue: 0.95).opacity(0.95)
                                    : Color(red: 0.14, green: 0.15, blue: 0.17).opacity(0.92)
                            )
                            .cornerRadius(18)
                            .overlay(
                                RoundedRectangle(cornerRadius: 18)
                                    .stroke(isDark ? Color.white.opacity(0.35) : Color.black.opacity(0.15), lineWidth: 0.8)
                            )
                            .shadow(color: Color.black.opacity(isDark ? 0.45 : 0.2), radius: 8, x: 0, y: 3)
                            .padding(.bottom, 122)
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }

                // 浮动弹窗：发送至已配对设备（不显示“保存到传送门”）
                if let urls = pendingSendFiles {
                    SendToPairedDevicesModal(
                        filesToSend: urls,
                        pairedDevices: pairedDevicesProvider(),
                        onSelectDevice: { dev in
                            pendingSendFiles = nil
                            onSendFilesToDevice(urls, dev)
                            showToast("已开始发送到 \(dev.name.isEmpty ? dev.ip : dev.name)")
                        },
                        onDismiss: {
                            pendingSendFiles = nil
                        }
                    )
                }
            }
            .coordinateSpace(name: "FileManagerSpace")
        }
        .onAppear {
            reloadData()
        }
        .onDisappear {
            singleActionFile = nil
            singleActionTrash = nil
            activeToolbarGlobalRect = .zero
        }
        .onChange(of: searchText) { newValue in
            searchWorkItem?.cancel()
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                debouncedQuery = ""
            } else {
                let item = DispatchWorkItem {
                    self.debouncedQuery = newValue
                }
                searchWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: HistoryDatabase.didChangeNotification)) { _ in
            dirCache.removeAll()
            reloadData()
        }
    }

    @ViewBuilder
    private func floatingActionToolbar(items: [(String, Bool, () -> Void)], trackGlobalFrame: Bool = false) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { idx, entry in
                Button(action: entry.2) {
                    Text(entry.0)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(entry.1 ? .red : (entry.0 == "取消" ? .secondary : .accentColor))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                }
                .buttonStyle(PlainButtonStyle())

                if idx < items.count - 1 {
                    Divider().frame(height: 18)
                }
            }
        }
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.secondary.opacity(0.28), lineWidth: 0.8)
        )
        .shadow(color: Color.black.opacity(0.2), radius: 10, x: 0, y: 3)
        .background(
            GeometryReader { geo -> Color in
                if trackGlobalFrame {
                    let rect = geo.frame(in: .global)
                    DispatchQueue.main.async {
                        if self.activeToolbarGlobalRect != rect {
                            self.activeToolbarGlobalRect = rect
                        }
                    }
                }
                return Color.clear
            }
        )
    }
}
