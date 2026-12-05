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
    let symbolUIColor: UIColor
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
                        symbolUIColor: sym.uiColor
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
                        symbolUIColor: sym.uiColor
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

    static func sfSymbolInfo(isDirectory: Bool, fileName: String) -> (symbol: String, uiColor: UIColor) {
        if isDirectory {
            return ("folder.fill", .systemBlue)
        }
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tiff", "svg", "ico":
            return ("photo", .systemGreen)
        case "mp4", "mov", "m4v", "avi", "mkv", "flv", "wmv", "webm", "3gp":
            return ("film", .systemPurple)
        case "mp3", "wav", "m4a", "aac", "flac", "ogg", "wma", "aiff":
            return ("music.note", .systemPink)
        case "zip", "rar", "7z", "tar", "gz", "bz2", "xz", "iso", "dmg", "ipa", "apk":
            return ("archivebox", .systemOrange)
        case "txt", "md", "rtf", "pdf", "doc", "docx", "xls", "xlsx", "csv", "ppt", "pptx",
             "json", "xml", "html", "css", "js", "ts", "swift", "kt", "java", "py", "cpp", "c", "h", "log", "ini":
            return ("doc.text", .systemBlue)
        default:
            return ("doc", .secondaryLabel)
        }
    }
}

// MARK: - 原生 UITableView 单元格与虚拟化列表（固定 60pt 行高，彻底消除大列表回弹抽搐）
private final class FileManagerRowCell: UITableViewCell {
    static let reuseId = "MFilesRowCell"

    private let cardView = UIView()
    private let checkImageView = UIImageView()
    private let iconImageView = UIImageView()
    private let textStack = UIStackView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let parentInlineRow = UIStackView()
    private let parentDotLabel = UILabel()
    private let parentPathLabel = UILabel()
    private let moreButton = UIButton(type: .system)

    private static let checkedCircleImage: UIImage? = {
        let cfg = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        return UIImage(systemName: "checkmark.circle.fill", withConfiguration: cfg)
    }()

    private static let uncheckedCircleImage: UIImage? = {
        let cfg = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        return UIImage(systemName: "circle", withConfiguration: cfg)
    }()

    private var currentVisualIndex: Int = 0
    var onMoreTapped: ((CGRect) -> Void)?

    func updateCheckbox(isChecked: Bool) {
        checkImageView.image = isChecked ? Self.checkedCircleImage : Self.uncheckedCircleImage
        checkImageView.tintColor = isChecked ? .systemBlue : .secondaryLabel
    }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        setupViews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        selectionStyle = .none

        cardView.layer.cornerRadius = 8
        cardView.layer.borderWidth = 0.8
        cardView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(cardView)

        checkImageView.contentMode = .scaleAspectFit
        checkImageView.setContentHuggingPriority(.required, for: .horizontal)
        checkImageView.setContentCompressionResistancePriority(.required, for: .horizontal)
        checkImageView.translatesAutoresizingMaskIntoConstraints = false

        iconImageView.contentMode = .scaleAspectFit
        iconImageView.setContentHuggingPriority(.required, for: .horizontal)
        iconImageView.setContentCompressionResistancePriority(.required, for: .horizontal)
        iconImageView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = UIFont.systemFont(ofSize: 15, weight: .regular)
        titleLabel.textColor = .label
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.numberOfLines = 1

        subtitleLabel.font = UIFont.systemFont(ofSize: 11, weight: .regular)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.numberOfLines = 1

        textStack.axis = .vertical
        textStack.alignment = .fill
        textStack.spacing = 4
        textStack.addArrangedSubview(titleLabel)
        textStack.addArrangedSubview(subtitleLabel)

        parentDotLabel.text = ".."
        parentDotLabel.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        parentDotLabel.textColor = .label
        parentDotLabel.setContentHuggingPriority(.required, for: .horizontal)
        parentDotLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        parentPathLabel.font = UIFont.systemFont(ofSize: 11, weight: .regular)
        parentPathLabel.textColor = .secondaryLabel
        parentPathLabel.numberOfLines = 2
        parentPathLabel.lineBreakMode = .byTruncatingMiddle

        parentInlineRow.axis = .horizontal
        parentInlineRow.alignment = .center
        parentInlineRow.spacing = 8
        parentInlineRow.addArrangedSubview(parentDotLabel)
        parentInlineRow.addArrangedSubview(parentPathLabel)
        parentInlineRow.isHidden = true

        let mainHStack = UIStackView(arrangedSubviews: [checkImageView, iconImageView, textStack, parentInlineRow])
        mainHStack.axis = .horizontal
        mainHStack.alignment = .center
        mainHStack.spacing = 8
        mainHStack.translatesAutoresizingMaskIntoConstraints = false
        cardView.addSubview(mainHStack)

        moreButton.setTitle("\u{22EE}", for: .normal)
        moreButton.setTitleColor(.secondaryLabel, for: .normal)
        moreButton.titleLabel?.font = UIFont.systemFont(ofSize: 18, weight: .bold)
        moreButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 4, bottom: 0, right: 6)
        let moreTap = UITapGestureRecognizer(target: self, action: #selector(handleMoreClick))
        moreButton.addGestureRecognizer(moreTap)
        moreButton.translatesAutoresizingMaskIntoConstraints = false
        cardView.addSubview(moreButton)

        NSLayoutConstraint.activate([
            cardView.topAnchor.constraint(equalTo: contentView.topAnchor),
            cardView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -6),
            cardView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            cardView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),

            checkImageView.widthAnchor.constraint(equalToConstant: 20),
            checkImageView.heightAnchor.constraint(equalToConstant: 20),

            iconImageView.widthAnchor.constraint(equalToConstant: 22),
            iconImageView.heightAnchor.constraint(equalToConstant: 22),

            moreButton.topAnchor.constraint(equalTo: cardView.topAnchor),
            moreButton.bottomAnchor.constraint(equalTo: cardView.bottomAnchor),
            moreButton.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
            moreButton.widthAnchor.constraint(equalToConstant: 48),

            mainHStack.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 12),
            mainHStack.trailingAnchor.constraint(equalTo: moreButton.leadingAnchor, constant: -4),
            mainHStack.centerYAnchor.constraint(equalTo: cardView.centerYAnchor)
        ])
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if !moreButton.isHidden && moreButton.alpha > 0.01 {
            let ptInCard = convert(point, to: cardView)
            if ptInCard.y >= 0 && ptInCard.y <= cardView.bounds.height &&
               ptInCard.x >= moreButton.frame.minX && point.x <= bounds.width {
                return moreButton
            }
        }
        return super.hitTest(point, with: event)
    }

    @objc private func handleMoreClick() {
        let globalRect = cardView.convert(cardView.bounds, to: nil)
        onMoreTapped?(globalRect)
    }

    func globalCardRect() -> CGRect {
        return cardView.convert(cardView.bounds, to: nil)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        applyRowTheme(visualIndex: currentVisualIndex)
    }

    private func applyRowTheme(visualIndex: Int) {
        currentVisualIndex = visualIndex
        let isDark = (traitCollection.userInterfaceStyle == .dark)
        if isDark {
            cardView.backgroundColor = (visualIndex % 2 == 0)
                ? UIColor.black
                : UIColor(red: 0.063, green: 0.165, blue: 0.102, alpha: 1.0)
        } else {
            cardView.backgroundColor = (visualIndex % 2 == 0)
                ? UIColor.white
                : UIColor(red: 0.918, green: 0.969, blue: 0.933, alpha: 1.0)
        }
        cardView.layer.borderColor = UIColor.secondaryLabel.withAlphaComponent(0.22).cgColor
    }

    func configureParentRow(relativePath: String) {
        applyRowTheme(visualIndex: 0)
        checkImageView.isHidden = true
        textStack.isHidden = true
        parentInlineRow.isHidden = false
        moreButton.isHidden = true

        let cfg = UIImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        iconImageView.image = UIImage(systemName: "folder.fill", withConfiguration: cfg)
        iconImageView.tintColor = .systemBlue
        parentPathLabel.text = "根目录 / \(relativePath)"
        onMoreTapped = nil
    }

    func configureFileRow(
        item: ManagedFileItem,
        visualIndex: Int,
        isMultiSelect: Bool,
        isChecked: Bool,
        onMore: @escaping (CGRect) -> Void
    ) {
        applyRowTheme(visualIndex: visualIndex)
        parentInlineRow.isHidden = true
        textStack.isHidden = false

        checkImageView.isHidden = !isMultiSelect
        if isMultiSelect {
            updateCheckbox(isChecked: isChecked)
        }

        let iconCfg = UIImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        iconImageView.image = UIImage(systemName: item.symbolName, withConfiguration: iconCfg)
        iconImageView.tintColor = item.symbolUIColor

        titleLabel.text = item.name
        titleLabel.font = UIFont.systemFont(ofSize: 15, weight: item.isDirectory ? .semibold : .regular)
        subtitleLabel.text = "\(item.formattedDate)   ·   \(item.formattedSize)"

        moreButton.isHidden = isMultiSelect
        onMoreTapped = onMore
    }

    func configureTrashRow(
        item: TrashFileItem,
        visualIndex: Int,
        isMultiSelect: Bool,
        isChecked: Bool
    ) {
        applyRowTheme(visualIndex: visualIndex)
        parentInlineRow.isHidden = true
        textStack.isHidden = false
        moreButton.isHidden = true
        onMoreTapped = nil

        checkImageView.isHidden = !isMultiSelect
        if isMultiSelect {
            updateCheckbox(isChecked: isChecked)
        }

        let info = AppFileStorageService.sfSymbolInfo(isDirectory: item.isDirectory, fileName: item.name)
        let iconCfg = UIImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        iconImageView.image = UIImage(systemName: info.symbol, withConfiguration: iconCfg)
        iconImageView.tintColor = info.uiColor

        let dateStr = AppFileStorageService.formatDate(Date(timeIntervalSince1970: Double(item.deletedAtMs) / 1000.0))
        let sizeStr = AppFileStorageService.formatSize(item.byteSize)

        titleLabel.text = item.name
        titleLabel.font = UIFont.systemFont(ofSize: 15, weight: item.isDirectory ? .semibold : .regular)
        subtitleLabel.text = "\(dateStr)   ·   \(sizeStr)   ·   原路径: \(item.originalRelativePath)"
    }
}

private struct FileListTableView: UIViewRepresentable {
    var isTrashMode: Bool
    var showParentRow: Bool
    var parentRelativePath: String
    var files: [ManagedFileItem]
    var trashItems: [TrashFileItem]
    var isMultiSelect: Bool
    var selectedPaths: Set<String>
    var emptyMessage: String
    var scrollTopTrigger: Int
    var scrollTopAnimatedTrigger: Int = 0
    var hasSingleActionBar: Bool

    var onTapParent: () -> Void
    var onTapFileRow: (ManagedFileItem) -> Void
    var onLongPressFileRow: (ManagedFileItem) -> Void
    var onTapMoreFileRow: (ManagedFileItem, CGRect) -> Void
    var onTapTrashRow: (TrashFileItem, CGRect) -> Void
    var onLongPressTrashRow: (TrashFileItem) -> Void
    var onScrollHideToolbar: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITableView {
        let tv = UITableView(frame: .zero, style: .plain)
        tv.backgroundColor = .clear
        tv.separatorStyle = .none
        tv.rowHeight = 60
        tv.estimatedRowHeight = 60
        tv.sectionHeaderHeight = 0
        tv.sectionFooterHeight = 0
        tv.contentInsetAdjustmentBehavior = .never
        tv.tableFooterView = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 128))
        tv.register(FileManagerRowCell.self, forCellReuseIdentifier: FileManagerRowCell.reuseId)
        tv.dataSource = context.coordinator
        tv.delegate = context.coordinator

        let lp = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        lp.minimumPressDuration = 0.45
        lp.allowableMovement = 10
        lp.cancelsTouchesInView = true
        tv.addGestureRecognizer(lp)

        context.coordinator.tableView = tv
        context.coordinator.syncStateAndReload(tv, force: true)
        return tv
    }

    func updateUIView(_ uiView: UITableView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.syncStateAndReload(uiView, force: false)
    }

    final class Coordinator: NSObject, UITableViewDataSource, UITableViewDelegate {
        var parent: FileListTableView
        weak var tableView: UITableView?

        private var lastIsTrashMode = false
        private var lastShowParent = false
        private var lastParentRel = ""
        private var lastFiles: [ManagedFileItem] = []
        private var lastTrash: [TrashFileItem] = []
        private var lastMultiSelect = false
        private var lastSelected: Set<String> = []
        private var lastEmptyMsg = ""
        private var lastScrollTrigger = 0
        private var lastScrollAnimatedTrigger = 0
        private var lastOffsetY: CGFloat = 0

        private lazy var emptyLabel: UILabel = {
            let lbl = UILabel()
            lbl.font = UIFont.preferredFont(forTextStyle: .footnote)
            lbl.textColor = .secondaryLabel
            lbl.textAlignment = .center
            lbl.numberOfLines = 0
            return lbl
        }()

        init(parent: FileListTableView) {
            self.parent = parent
        }

        func syncStateAndReload(_ tv: UITableView, force: Bool) {
            let dataChanged = force
                || lastIsTrashMode != parent.isTrashMode
                || lastShowParent != parent.showParentRow
                || lastParentRel != parent.parentRelativePath
                || lastFiles != parent.files
                || lastTrash != parent.trashItems
                || lastMultiSelect != parent.isMultiSelect
                || lastEmptyMsg != parent.emptyMessage

            let selectionChanged = !dataChanged && (lastSelected != parent.selectedPaths)

            let scrollChanged = (lastScrollTrigger != parent.scrollTopTrigger)
            let scrollAnimatedChanged = (lastScrollAnimatedTrigger != parent.scrollTopAnimatedTrigger)

            lastIsTrashMode = parent.isTrashMode
            lastShowParent = parent.showParentRow
            lastParentRel = parent.parentRelativePath
            lastFiles = parent.files
            lastTrash = parent.trashItems
            lastMultiSelect = parent.isMultiSelect
            lastSelected = parent.selectedPaths
            lastEmptyMsg = parent.emptyMessage
            lastScrollTrigger = parent.scrollTopTrigger
            lastScrollAnimatedTrigger = parent.scrollTopAnimatedTrigger

            if dataChanged {
                tv.reloadData()
                let total = totalRowCount()
                if total == 0 {
                    emptyLabel.text = parent.emptyMessage
                    tv.backgroundView = emptyLabel
                } else {
                    tv.backgroundView = nil
                }
            } else if selectionChanged {
                for indexPath in tv.indexPathsForVisibleRows ?? [] {
                    guard let cell = tv.cellForRow(at: indexPath) as? FileManagerRowCell else { continue }
                    let row = indexPath.row
                    if !parent.isTrashMode {
                        if parent.showParentRow && row == 0 { continue }
                        let fileIdx = row - (parent.showParentRow ? 1 : 0)
                        guard fileIdx >= 0, fileIdx < parent.files.count else { continue }
                        cell.updateCheckbox(isChecked: parent.selectedPaths.contains(parent.files[fileIdx].id))
                    } else {
                        guard row >= 0, row < parent.trashItems.count else { continue }
                        cell.updateCheckbox(isChecked: parent.selectedPaths.contains(parent.trashItems[row].trashId))
                    }
                }
            }

            if scrollChanged {
                lastOffsetY = 0
                tv.setContentOffset(.zero, animated: false)
            } else if scrollAnimatedChanged {
                if tv.contentOffset.y > 1 {
                    tv.setContentOffset(.zero, animated: true)
                }
            }
        }

        private func totalRowCount() -> Int {
            if parent.isTrashMode {
                return parent.trashItems.count
            } else {
                return parent.files.count + (parent.showParentRow ? 1 : 0)
            }
        }

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
            return totalRowCount()
        }

        func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
            let cell = tableView.dequeueReusableCell(withIdentifier: FileManagerRowCell.reuseId, for: indexPath) as! FileManagerRowCell
            let row = indexPath.row

            if !parent.isTrashMode {
                if parent.showParentRow && row == 0 {
                    cell.configureParentRow(relativePath: parent.parentRelativePath)
                    return cell
                }
                let fileIdx = row - (parent.showParentRow ? 1 : 0)
                guard fileIdx >= 0, fileIdx < parent.files.count else { return cell }
                let item = parent.files[fileIdx]
                let isChecked = parent.selectedPaths.contains(item.id)
                cell.configureFileRow(
                    item: item,
                    visualIndex: row,
                    isMultiSelect: parent.isMultiSelect,
                    isChecked: isChecked,
                    onMore: { [weak self] globalRect in
                        self?.parent.onTapMoreFileRow(item, globalRect)
                    }
                )
            } else {
                guard row >= 0, row < parent.trashItems.count else { return cell }
                let item = parent.trashItems[row]
                let isChecked = parent.selectedPaths.contains(item.trashId)
                cell.configureTrashRow(
                    item: item,
                    visualIndex: row,
                    isMultiSelect: parent.isMultiSelect,
                    isChecked: isChecked
                )
            }
            return cell
        }

        func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
            let row = indexPath.row
            if !parent.isTrashMode {
                if parent.showParentRow && row == 0 {
                    parent.onTapParent()
                    return
                }
                let fileIdx = row - (parent.showParentRow ? 1 : 0)
                guard fileIdx >= 0, fileIdx < parent.files.count else { return }
                let item = parent.files[fileIdx]
                if parent.isMultiSelect, let cell = tableView.cellForRow(at: indexPath) as? FileManagerRowCell {
                    cell.updateCheckbox(isChecked: !parent.selectedPaths.contains(item.id))
                }
                parent.onTapFileRow(item)
            } else {
                guard row >= 0, row < parent.trashItems.count else { return }
                let item = parent.trashItems[row]
                if parent.isMultiSelect, let cell = tableView.cellForRow(at: indexPath) as? FileManagerRowCell {
                    cell.updateCheckbox(isChecked: !parent.selectedPaths.contains(item.trashId))
                }
                let rect = (tableView.cellForRow(at: indexPath) as? FileManagerRowCell)?.globalCardRect() ?? .zero
                parent.onTapTrashRow(item, rect)
            }
        }

        @objc func handleLongPress(_ gr: UILongPressGestureRecognizer) {
            guard gr.state == .began, let tv = tableView else { return }
            let pt = gr.location(in: tv)
            guard let indexPath = tv.indexPathForRow(at: pt) else { return }
            let row = indexPath.row

            if !parent.isTrashMode {
                if parent.showParentRow && row == 0 { return }
                let fileIdx = row - (parent.showParentRow ? 1 : 0)
                guard fileIdx >= 0, fileIdx < parent.files.count else { return }
                parent.onLongPressFileRow(parent.files[fileIdx])
            } else {
                guard row >= 0, row < parent.trashItems.count else { return }
                parent.onLongPressTrashRow(parent.trashItems[row])
            }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            let curY = scrollView.contentOffset.y
            let dy = abs(curY - lastOffsetY)
            lastOffsetY = curY
            if parent.hasSingleActionBar && dy > 2.0 {
                parent.onScrollHideToolbar()
            }
        }
    }
}

// 点击浮动操作工具栏外部的空白/其他区域时自动收起工具栏
private final class OutsideToolbarTouchRecognizer: UIGestureRecognizer {
    weak var targetView: UIView?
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
        guard let touch = touches.first, let view = targetView, view.window != nil, !view.isHidden else {
            state = .failed
            return
        }
        let pt = touch.location(in: view)
        if !view.bounds.contains(pt) {
            onOutsideTouch?()
        }
        state = .failed
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
}

private struct FloatingActionToolbarRepresentable: UIViewRepresentable {
    var items: [(String, Bool, () -> Void)]
    var dismissOnOutsideTap: Bool = false
    var onOutsideTap: (() -> Void)? = nil

    func makeUIView(context: Context) -> NativeFloatingToolbarView {
        let v = NativeFloatingToolbarView()
        v.configure(items: items, dismissOnOutsideTap: dismissOnOutsideTap, onOutsideTap: onOutsideTap)
        return v
    }

    func updateUIView(_ uiView: NativeFloatingToolbarView, context: Context) {
        uiView.configure(items: items, dismissOnOutsideTap: dismissOnOutsideTap, onOutsideTap: onOutsideTap)
    }

    final class NativeFloatingToolbarView: UIView {
        private let stackView = UIStackView()
        private var actions: [() -> Void] = []
        private var itemSpecs: [(String, Bool)] = []
        private var separators: [UIView] = []
        private var buttons: [UIButton] = []

        private var dismissOnOutsideTap = false
        private var onOutsideTap: (() -> Void)?
        private var outsideRecognizer: OutsideToolbarTouchRecognizer?
        private weak var attachedWindow: UIWindow?

        override init(frame: CGRect) {
            super.init(frame: frame)
            layer.cornerRadius = 12
            layer.borderWidth = 1.0
            layer.shadowOffset = CGSize(width: 0, height: 4)
            layer.shadowRadius = 12

            stackView.axis = .horizontal
            stackView.alignment = .center
            stackView.distribution = .fill
            stackView.spacing = 0
            stackView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stackView)

            NSLayoutConstraint.activate([
                stackView.topAnchor.constraint(equalTo: topAnchor),
                stackView.bottomAnchor.constraint(equalTo: bottomAnchor),
                stackView.leadingAnchor.constraint(equalTo: leadingAnchor),
                stackView.trailingAnchor.constraint(equalTo: trailingAnchor)
            ])
            applyTheme()
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        deinit {
            removeOutsideMonitor()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            syncOutsideMonitor()
        }

        override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
            super.traitCollectionDidChange(previousTraitCollection)
            applyTheme()
        }

        private func applyTheme() {
            let isDark = (traitCollection.userInterfaceStyle == .dark)
            backgroundColor = isDark
                ? UIColor(red: 0.17, green: 0.17, blue: 0.19, alpha: 1.0)
                : UIColor.white
            layer.borderColor = (isDark ? UIColor.white.withAlphaComponent(0.22) : UIColor.black.withAlphaComponent(0.14)).cgColor
            layer.shadowColor = UIColor.black.cgColor
            layer.shadowOpacity = isDark ? 0.55 : 0.24

            let sepColor = isDark ? UIColor.white.withAlphaComponent(0.16) : UIColor.black.withAlphaComponent(0.12)
            for sep in separators {
                sep.backgroundColor = sepColor
            }
            for (idx, btn) in buttons.enumerated() where idx < itemSpecs.count {
                let spec = itemSpecs[idx]
                let color: UIColor = spec.1 ? .systemRed : (spec.0 == "取消" ? .secondaryLabel : .systemBlue)
                btn.setTitleColor(color, for: .normal)
            }
        }

        private func syncOutsideMonitor() {
            guard dismissOnOutsideTap, let win = window else {
                removeOutsideMonitor()
                return
            }
            if let existing = outsideRecognizer {
                if existing.view !== win {
                    existing.view?.removeGestureRecognizer(existing)
                    win.addGestureRecognizer(existing)
                    attachedWindow = win
                }
                return
            }
            let gr = OutsideToolbarTouchRecognizer(target: nil, action: nil)
            gr.targetView = self
            gr.onOutsideTouch = { [weak self] in
                self?.onOutsideTap?()
            }
            win.addGestureRecognizer(gr)
            outsideRecognizer = gr
            attachedWindow = win
        }

        private func removeOutsideMonitor() {
            if let gr = outsideRecognizer {
                gr.view?.removeGestureRecognizer(gr)
                outsideRecognizer = nil
            }
            attachedWindow = nil
        }

        func configure(items: [(String, Bool, () -> Void)], dismissOnOutsideTap: Bool, onOutsideTap: (() -> Void)?) {
            self.actions = items.map { $0.2 }
            self.dismissOnOutsideTap = dismissOnOutsideTap
            self.onOutsideTap = onOutsideTap
            syncOutsideMonitor()

            let newSpecs = items.map { ($0.0, $0.1) }
            let isSame = (newSpecs.count == itemSpecs.count) && !zip(newSpecs, itemSpecs).contains { $0.0 != $1.0 || $0.1 != $1.1 }
            if isSame {
                return
            }
            itemSpecs = newSpecs

            for v in stackView.arrangedSubviews {
                stackView.removeArrangedSubview(v)
                v.removeFromSuperview()
            }
            separators.removeAll()
            buttons.removeAll()

            var constraintsToActivate: [NSLayoutConstraint] = []
            for (idx, entry) in items.enumerated() {
                let btn = UIButton(type: .system)
                btn.tag = idx
                btn.setTitle(entry.0, for: .normal)
                btn.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
                btn.titleLabel?.lineBreakMode = .byClipping
                btn.titleLabel?.adjustsFontSizeToFitWidth = true
                btn.titleLabel?.minimumScaleFactor = 0.82
                btn.translatesAutoresizingMaskIntoConstraints = false
                btn.addTarget(self, action: #selector(handleButtonTap(_:)), for: .touchUpInside)

                stackView.addArrangedSubview(btn)
                buttons.append(btn)

                constraintsToActivate.append(btn.topAnchor.constraint(equalTo: stackView.topAnchor))
                constraintsToActivate.append(btn.bottomAnchor.constraint(equalTo: stackView.bottomAnchor))
                if let firstBtn = buttons.first, firstBtn !== btn {
                    constraintsToActivate.append(btn.widthAnchor.constraint(equalTo: firstBtn.widthAnchor))
                }

                if idx < items.count - 1 {
                    let sep = UIView()
                    sep.isUserInteractionEnabled = false
                    sep.translatesAutoresizingMaskIntoConstraints = false
                    stackView.addArrangedSubview(sep)
                    separators.append(sep)
                    constraintsToActivate.append(sep.widthAnchor.constraint(equalToConstant: 1.0))
                    constraintsToActivate.append(sep.heightAnchor.constraint(equalToConstant: 18.0))
                }
            }
            NSLayoutConstraint.activate(constraintsToActivate)
            applyTheme()
        }

        @objc private func handleButtonTap(_ sender: UIButton) {
            let idx = sender.tag
            guard idx >= 0, idx < actions.count else { return }
            actions[idx]()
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
    @ObservedObject private var uiState = MainTabUIState.shared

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
    @State private var scrollTopAnimatedTrigger: Int = 0

    @State private var searchText: String = ""
    @State private var debouncedQuery: String = ""
    @State private var searchWorkItem: DispatchWorkItem?

    @State private var isMultiSelect: Bool = false
    @State private var selectedPaths: Set<String> = []
    @State private var singleActionFile: ManagedFileItem?
    @State private var singleActionTrash: TrashFileItem?
    @State private var lastDismissedSingleFileId: String?
    @State private var lastDismissedSingleTrashId: String?
    @State private var lastDismissedTimestamp: TimeInterval = 0
    @State private var singleActionRowGlobalRect: CGRect = .zero
    @State private var containerGlobalRect: CGRect = .zero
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

    private func saveFileManagerPrefs() {
        // 若当前在“回收站”类别且回收站为空，则保存为“文件”类别
        let effectiveTrashMode = isTrashMode && !allTrash.isEmpty
        UserDefaults.standard.set(effectiveTrashMode, forKey: Self.kIsTrashKey)
        UserDefaults.standard.set(sortColumn.rawValue, forKey: Self.kSortColKey)
        UserDefaults.standard.set(sortOrder.rawValue, forKey: Self.kSortOrderKey)
    }

    private func switchToFilesCategory() {
        isTrashMode = false
        saveFileManagerPrefs()
        exitMultiSelect()
        scrollTopTrigger += 1
        reloadData()
    }

    private func shareItemsViaSystemSheet(_ items: [ManagedFileItem]) {
        let urls = items.map { $0.url }.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !urls.isEmpty else {
            showToast("没有可共享的文件")
            return
        }
        guard let presenter = TopVCNavigator.topMostViewController() else { return }
        let activityVC = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        if let popover = activityVC.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(
                x: presenter.view.bounds.midX,
                y: presenter.view.bounds.midY,
                width: 1,
                height: 1
            )
            popover.permittedArrowDirections = []
        }
        presenter.present(activityVC, animated: true, completion: nil)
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
                        if self.allTrash != items {
                            self.allTrash = items
                        }
                        self.saveFileManagerPrefs()
                    }
                }
            } else {
                let items = AppFileStorageService.shared.listDirectory(at: dir, sortColumn: col, sortOrder: order)
                let key = "\(dir.standardizedFileURL.path)|\(col.rawValue)|\(order.rawValue)"
                DispatchQueue.main.async {
                    if !self.isTrashMode && self.loadGeneration == expectedGen {
                        self.dirCache[key] = items
                        if self.allFiles != items {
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
        saveFileManagerPrefs()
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
        lastDismissedSingleFileId = nil
        lastDismissedSingleTrashId = nil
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
        // 若回收站已为空，提示并自动切换到“文件”类别页面
        if allTrash.isEmpty {
            showToast("回收站已经是空的")
            switchToFilesCategory()
            return
        }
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
                    self.allTrash = []
                    self.showToast("已清空回收站")
                    // 清空后自动跳转到“文件”类别页面
                    self.switchToFilesCategory()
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
        let isSearching = !debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let emptyMsg: String = {
            if isTrashMode {
                return isSearching ? "回收站中未找到匹配项" : "回收站为空"
            } else {
                return isSearching ? "未找到匹配的文件" : "当前目录为空"
            }
        }()

        ZStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 10) {
                // 标题栏：文件管理 + 清空回收站（文件模式下不可见占位，确保与“回收站”和“传输历史”Y 轴对齐）
                HStack {
                    Text("文件管理")
                        .font(.title2.weight(.bold))
                    Spacer()
                    if isTrashMode {
                        Button {
                            confirmEmptyTrash()
                        } label: {
                            Text("清空回收站")
                                .font(.subheadline.weight(.medium))
                                .foregroundColor(.red)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Color.red.opacity(0.14))
                                .cornerRadius(8)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PlainButtonStyle())
                    } else {
                        Text("清空回收站")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .opacity(0.0)
                            .allowsHitTesting(false)
                    }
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
                            saveFileManagerPrefs()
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

                // 文件 / 回收站列表（卡片左右内边距为 16pt）
                FileListTableView(
                    isTrashMode: isTrashMode,
                    showParentRow: !isTrashMode && isSubDirectory,
                    parentRelativePath: AppFileStorageService.shared.relativePath(of: currentDir),
                    files: filteredFiles,
                    trashItems: filteredTrash,
                    isMultiSelect: isMultiSelect,
                    selectedPaths: selectedPaths,
                    emptyMessage: emptyMsg,
                    scrollTopTrigger: scrollTopTrigger,
                    scrollTopAnimatedTrigger: scrollTopAnimatedTrigger,
                    hasSingleActionBar: hasSingleActionBar,
                    onTapParent: {
                        navigateToDirectory(currentDir.deletingLastPathComponent())
                    },
                    onTapFileRow: { item in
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
                    onLongPressFileRow: { item in
                        let gen = UIImpactFeedbackGenerator(style: .medium)
                        gen.impactOccurred()
                        if !isMultiSelect {
                            singleActionFile = nil
                            activeToolbarGlobalRect = .zero
                            isMultiSelect = true
                            selectedPaths.removeAll()
                        }
                        selectedPaths.insert(item.id)
                    },
                    onTapMoreFileRow: { item, rowGlobalRect in
                        let now = ProcessInfo.processInfo.systemUptime
                        let justDismissedSame = (lastDismissedSingleFileId == item.id) && (now - lastDismissedTimestamp < 0.45)
                        lastDismissedSingleFileId = nil
                        lastDismissedSingleTrashId = nil
                        if singleActionFile?.id == item.id || justDismissedSame {
                            singleActionFile = nil
                            activeToolbarGlobalRect = .zero
                        } else {
                            singleActionRowGlobalRect = rowGlobalRect
                            singleActionFile = item
                        }
                    },
                    onTapTrashRow: { item, rowGlobalRect in
                        if isMultiSelect {
                            if selectedPaths.contains(item.trashId) {
                                selectedPaths.remove(item.trashId)
                            } else {
                                selectedPaths.insert(item.trashId)
                            }
                        } else {
                            let now = ProcessInfo.processInfo.systemUptime
                            let justDismissedSame = (lastDismissedSingleTrashId == item.trashId) && (now - lastDismissedTimestamp < 0.45)
                            lastDismissedSingleFileId = nil
                            lastDismissedSingleTrashId = nil
                            if singleActionTrash?.trashId == item.trashId || justDismissedSame {
                                singleActionTrash = nil
                                activeToolbarGlobalRect = .zero
                            } else {
                                singleActionRowGlobalRect = rowGlobalRect
                                singleActionTrash = item
                            }
                        }
                    },
                    onLongPressTrashRow: { item in
                        let gen = UIImpactFeedbackGenerator(style: .medium)
                        gen.impactOccurred()
                        if !isMultiSelect {
                            singleActionTrash = nil
                            activeToolbarGlobalRect = .zero
                            isMultiSelect = true
                            selectedPaths.removeAll()
                        }
                        selectedPaths.insert(item.trashId)
                    },
                    onScrollHideToolbar: {
                        singleActionFile = nil
                        singleActionTrash = nil
                        activeToolbarGlobalRect = .zero
                    }
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemBackground))

            // 浮动操作工具栏：水平边距设为 6pt（列表卡片为 16pt），使工具栏整体比文件列表宽 20pt，层次更分明
            if !isTrashMode && isMultiSelect {
                VStack {
                    Spacer()
                    floatingActionToolbar(items: [
                        ("共享", false, {
                            let chosen = filteredFiles.filter { selectedPaths.contains($0.id) }
                            guard !chosen.isEmpty else {
                                showToast("请先勾选要共享的项目")
                                return
                            }
                            exitMultiSelect()
                            shareItemsViaSystemSheet(chosen)
                        }),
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
                    .padding(.horizontal, 6)
                    .padding(.bottom, 64)
                }
            } else if !isTrashMode, let target = singleActionFile {
                let toolbarHeight: CGFloat = 44
                let containerH = containerGlobalRect.height > 0 ? containerGlobalRect.height : UIScreen.main.bounds.height
                let bottomLimit = max(120, containerH - 64 - toolbarHeight)
                let relMaxY = singleActionRowGlobalRect.maxY - containerGlobalRect.minY
                let topOffset = min(max(relMaxY + 4, 80), bottomLimit)

                floatingActionToolbar(items: [
                    ("共享", false, {
                        singleActionFile = nil
                        activeToolbarGlobalRect = .zero
                        shareItemsViaSystemSheet([target])
                    }),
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
                .padding(.horizontal, 6)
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
                    .padding(.horizontal, 6)
                    .padding(.bottom, 64)
                }
            } else if isTrashMode, let target = singleActionTrash {
                let toolbarHeight: CGFloat = 44
                let containerH = containerGlobalRect.height > 0 ? containerGlobalRect.height : UIScreen.main.bounds.height
                let bottomLimit = max(120, containerH - 64 - toolbarHeight)
                let relMaxY = singleActionRowGlobalRect.maxY - containerGlobalRect.minY
                let topOffset = min(max(relMaxY + 4, 80), bottomLimit)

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
                .padding(.horizontal, 6)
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
        .background(
            GeometryReader { geo in
                let rect = geo.frame(in: .global)
                Color.clear
                    .onAppear {
                        if self.containerGlobalRect != rect {
                            DispatchQueue.main.async {
                                self.containerGlobalRect = rect
                            }
                        }
                    }
                    .onChange(of: rect) { newRect in
                        if self.containerGlobalRect != newRect {
                            DispatchQueue.main.async {
                                self.containerGlobalRect = newRect
                            }
                        }
                    }
            }
        )
        .onAppear {
            reloadData()
        }
        .onDisappear {
            saveFileManagerPrefs()
            if isMultiSelect || singleActionFile != nil || singleActionTrash != nil {
                exitMultiSelect()
            }
        }
        .onChange(of: uiState.selectedTab) { newTab in
            if newTab != 1 {
                exitMultiSelect()
            }
        }
        .onChange(of: uiState.scrollToTopTick) { _ in
            if uiState.scrollToTopTargetTab == 1 {
                scrollTopAnimatedTrigger += 1
            }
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
        FloatingActionToolbarRepresentable(
            items: items,
            dismissOnOutsideTap: trackGlobalFrame,
            onOutsideTap: {
                if let f = singleActionFile {
                    lastDismissedSingleFileId = f.id
                    lastDismissedSingleTrashId = nil
                    lastDismissedTimestamp = ProcessInfo.processInfo.systemUptime
                } else if let t = singleActionTrash {
                    lastDismissedSingleTrashId = t.trashId
                    lastDismissedSingleFileId = nil
                    lastDismissedTimestamp = ProcessInfo.processInfo.systemUptime
                }
                singleActionFile = nil
                singleActionTrash = nil
            }
        )
        .frame(height: 44)
    }
}
