// ContentView.swift
import SwiftUI
import UniformTypeIdentifiers
import AVFoundation
import CoreImage
import UIKit
import UIKit.UIGestureRecognizerSubclass

private enum TopVCNavigator {
    static func topMostViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let keyWindow = scenes.flatMap { $0.windows }.first(where: { $0.isKeyWindow })
            ?? scenes.flatMap { $0.windows }.first
        var top = keyWindow?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}

// 为 iOS 14~25 原生 UITabBar 补充按住左右滑动切换标签页能力（iOS 26+ 使用系统自带液态玻璃滑动交互）
private struct TabBarSwipeBridge: UIViewRepresentable {
    @Binding var selectedTab: Int
    var tabCount: Int = 4

    func makeCoordinator() -> Coordinator {
        Coordinator(selectedTab: $selectedTab, tabCount: tabCount)
    }

    func makeUIView(context: Context) -> BridgeProbeView {
        let v = BridgeProbeView()
        v.onWindowAttached = { [weak coordinator = context.coordinator] probe in
            coordinator?.attachToTabBar(from: probe)
        }
        return v
    }

    func updateUIView(_ uiView: BridgeProbeView, context: Context) {
        context.coordinator.selectedTab = $selectedTab
        context.coordinator.attachToTabBar(from: uiView)
    }

    final class BridgeProbeView: UIView {
        var onWindowAttached: ((UIView) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                DispatchQueue.main.async {
                    self.onWindowAttached?(self)
                }
            }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var selectedTab: Binding<Int>
        let tabCount: Int
        private weak var attachedTabBar: UITabBar?
        private var startTab: Int = 0

        init(selectedTab: Binding<Int>, tabCount: Int) {
            self.selectedTab = selectedTab
            self.tabCount = tabCount
        }

        func attachToTabBar(from probe: UIView) {
            // iOS 26+ 原生液态玻璃 TabBar 已自带手指拖动切换交互
            if #available(iOS 26.0, *) { return }
            guard let tabBar = findTabBar(from: probe), attachedTabBar !== tabBar else { return }
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handleTabBarPan(_:)))
            pan.cancelsTouchesInView = false
            pan.delegate = self
            tabBar.addGestureRecognizer(pan)
            attachedTabBar = tabBar
        }

        private func findTabBar(from view: UIView) -> UITabBar? {
            var responder: UIResponder? = view
            while let cur = responder {
                if let tbc = cur as? UITabBarController {
                    return tbc.tabBar
                }
                responder = cur.next
            }
            guard let root = view.window?.rootViewController else { return nil }
            return searchTabBar(in: root.view)
        }

        private func searchTabBar(in root: UIView?) -> UITabBar? {
            guard let root = root else { return nil }
            if let tb = root as? UITabBar { return tb }
            for sub in root.subviews {
                if let found = searchTabBar(in: sub) { return found }
            }
            return nil
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: pan.view)
            return abs(v.x) > abs(v.y) * 1.2
        }

        @objc private func handleTabBarPan(_ gr: UIPanGestureRecognizer) {
            guard let bar = gr.view, bar.bounds.width > 0 else { return }
            switch gr.state {
            case .began:
                startTab = selectedTab.wrappedValue
            case .changed:
                let pt = gr.location(in: bar)
                let idx = Int((pt.x / bar.bounds.width) * CGFloat(tabCount)).clamped(to: 0...(tabCount - 1))
                if idx != selectedTab.wrappedValue {
                    let gen = UIImpactFeedbackGenerator(style: .light)
                    gen.impactOccurred()
                    selectedTab.wrappedValue = idx
                }
            case .ended:
                if selectedTab.wrappedValue == startTab {
                    let dx = gr.translation(in: bar).x
                    if abs(dx) > 24 {
                        let next = dx < 0
                            ? min(selectedTab.wrappedValue + 1, tabCount - 1)
                            : max(selectedTab.wrappedValue - 1, 0)
                        if next != selectedTab.wrappedValue {
                            let gen = UIImpactFeedbackGenerator(style: .light)
                            gen.impactOccurred()
                            selectedTab.wrappedValue = next
                        }
                    }
                }
            default:
                break
            }
        }
    }
}

private extension Int {
    func clamped(to range: ClosedRange<Int>) -> Int {
        return Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}

struct ContentView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var mgr = TransferManager.shared
    @ObservedObject private var storage = StorageManager.shared

    @State private var selectedTab: Int = 0
    @State private var pageDragOffset: CGFloat = 0
    @State private var isPageDragging: Bool = false
    @State private var isSwipingPeerRow = false

    // 设置页：监听端口号输入状态
    @State private var portInput: String = ""
    @State private var portStatusText: String?
    @State private var portStatusIsError: Bool = false

    @State private var ipInput = ""
    @State private var codeInput = ""
    @State private var focusCodeField = false
    @State private var showFilePicker = false
    @State private var showTargetSheet = false
    @State private var showZoomedQr = false
    @State private var showLcSetupAlert = false
    @State private var hasCheckedLcOnLaunch = false
    @State private var pendingUrls: [URL] = []
    @State private var pendingClip: String?
    @State private var selectedTargetIds: Set<String> = []
    @State private var swipedPeerId: String?

    // 已连接设备时点击“填入”的临时编辑覆盖状态
    @State private var isTempFillOverride = false
    @State private var savedLockedIp = ""
    @State private var savedLockedCode = ""

    private var activeConnectedPeers: [PeerInfo] {
        mgr.savedPeers.filter { $0.connected }
    }

    private var isInputsLocked: Bool {
        !activeConnectedPeers.isEmpty && !isTempFillOverride
    }

    private var connectedPeerHighlightColor: Color {
        colorScheme == .dark
            ? Color(red: 0.28, green: 0.76, blue: 1.0)
            : Color(red: 0.0, green: 0.44, blue: 0.85)
    }

    private func dismissKeyboardAndCancelTempOverride() {
        focusCodeField = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        if swipedPeerId != nil {
            swipedPeerId = nil
        }
        if isTempFillOverride {
            isTempFillOverride = false
            ipInput = savedLockedIp
            codeInput = savedLockedCode
        }
    }

    private func syncInputsWithConnectionState() {
        guard !isTempFillOverride else { return }
        if let active = activeConnectedPeers.first {
            ipInput = (active.port > 0 && active.port != Constants.DEFAULT_PORT)
                ? "\(active.ip):\(active.port)"
                : active.ip
            if !active.pairCode.isEmpty {
                codeInput = active.pairCode
            }
        }
    }

    private func confirmDeletePeerNative(_ target: PeerInfo) {
        dismissKeyboardAndCancelTempOverride()
        guard let presenter = TopVCNavigator.topMostViewController() else {
            mgr.forgetPeer(target.deviceId)
            return
        }
        let alert = UIAlertController(
            title: "确认删除配对",
            message: "确定要删除已配对设备“\(target.name)”吗？删除后下次连接需要重新输入6位配对码。",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "取消", style: .cancel, handler: nil))
        alert.addAction(UIAlertAction(title: "删除", style: .destructive) { _ in
            mgr.forgetPeer(target.deviceId)
        })
        presenter.present(alert, animated: true, completion: nil)
    }

    private func presentAboutNative() {
        dismissKeyboardAndCancelTempOverride()
        guard let presenter = TopVCNavigator.topMostViewController() else { return }
        var hostVC: UIHostingController<AboutSheetView>?
        let aboutView = AboutSheetView(onClose: {
            hostVC?.dismiss(animated: true, completion: nil)
        })
        let vc = UIHostingController(rootView: aboutView)
        vc.modalPresentationStyle = .formSheet
        hostVC = vc
        presenter.present(vc, animated: true, completion: nil)
    }

    private func presentNativeFolderPicker() {
        dismissKeyboardAndCancelTempOverride()
        NativeFolderPicker.shared.present(
            onPicked: { url in
                if storage.saveAuthorizedRootFolder(url) {
                    mgr.log("已绑定「文件」保存目录：\(storage.displayFolderPath)")
                } else {
                    mgr.log("绑定目录失败，请重新选择「下载」或「我的iPhone」下的目录")
                }
            },
            onCancel: {
                mgr.log("已取消目录选择")
            }
        )
    }

    private func exportPendingFallbackFiles() {
        let files = storage.getPendingFallbackFiles()
        guard !files.isEmpty else {
            mgr.log("当前没有待导出的暂存文件")
            return
        }
        NativeFileExporter.shared.export(urls: files) { _ in
            for f in files {
                try? FileManager.default.removeItem(at: f)
            }
            mgr.log("已将 \(files.count) 个暂存文件导出至「文件」App")
        }
    }

    private func presentQrScannerNative() {
        dismissKeyboardAndCancelTempOverride()
        guard let presenter = TopVCNavigator.topMostViewController() else { return }
        var hostVC: UIHostingController<QrScannerSheet>?
        let scannerView = QrScannerSheet(
            onScanned: { rawCode in
                hostVC?.dismiss(animated: true) {
                    if let info = mgr.decodeEncryptedQrPayload(rawCode) {
                        isTempFillOverride = false
                        ipInput = info.ip
                        codeInput = info.pairCode
                        mgr.log("扫码识别成功：\(info.name.isEmpty ? info.ip : info.name) (\(info.ip):\(String(info.port)))")
                        mgr.connectToPeer(ip: info.ip, port: info.port, pairCode: info.pairCode, isFreshPair: true)
                    } else {
                        mgr.log("无法识别该二维码：非本程序加密二维码")
                    }
                }
            },
            onClose: {
                hostVC?.dismiss(animated: true, completion: nil)
            }
        )
        let vc = UIHostingController(rootView: scannerView)
        vc.modalPresentationStyle = .fullScreen
        hostVC = vc
        presenter.present(vc, animated: true, completion: nil)
    }

    // 为任意页面包裹无回弹抽搐的左右滑动切页容器
    private func swipeablePage<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let pageContent = content()
        return GeometryReader { geo in
            let w = max(geo.size.width, 1)
            pageContent
                .frame(width: w, height: geo.size.height)
                .offset(x: pageDragOffset)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 22, coordinateSpace: .local)
                        .onChanged { value in
                            guard !isSwipingPeerRow, swipedPeerId == nil else { return }
                            let dx = value.translation.width
                            let dy = value.translation.height
                            if !isPageDragging {
                                guard abs(dx) > abs(dy) * 1.45 else { return }
                                isPageDragging = true
                            }
                            let atStart = (selectedTab == 0 && dx > 0)
                            let atEnd = (selectedTab == 3 && dx < 0)
                            pageDragOffset = (atStart || atEnd) ? dx * 0.22 : dx
                        }
                        .onEnded { value in
                            guard isPageDragging else { return }
                            let dx = value.translation.width
                            let predicted = value.predictedEndTranslation.width
                            var nextTab = selectedTab
                            if dx < -w * 0.22 || predicted < -w * 0.45 {
                                nextTab = min(selectedTab + 1, 3)
                            } else if dx > w * 0.22 || predicted > w * 0.45 {
                                nextTab = max(selectedTab - 1, 0)
                            }
                            if nextTab != selectedTab {
                                dismissKeyboardAndCancelTempOverride()
                                let gen = UIImpactFeedbackGenerator(style: .light)
                                gen.impactOccurred()
                                // 从进入方向滑入目标页，避免回弹重播
                                let incomingOffset: CGFloat = (nextTab > selectedTab) ? w * 0.35 : -w * 0.35
                                selectedTab = nextTab
                                pageDragOffset = incomingOffset
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                    pageDragOffset = 0
                                    isPageDragging = false
                                }
                            } else {
                                withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
                                    pageDragOffset = 0
                                    isPageDragging = false
                                }
                            }
                        }
                )
        }
    }

    // MARK: - 第 1 页：主页
    private var homePageView: some View {
        swipeablePage {
            VStack(spacing: 10) {
                // 顶部信息卡片：左侧二维码 + 中间设备名/IP/配对码 + 右侧扫码图标与「关于」入口
                HStack(alignment: .center, spacing: 10) {
                    if let qr = mgr.cachedQrImage {
                        Image(uiImage: qr)
                            .resizable()
                            .interpolation(.none)
                            .frame(width: 88, height: 88)
                            .cornerRadius(6)
                            .onTapGesture {
                                dismissKeyboardAndCancelTempOverride()
                                showZoomedQr = true
                            }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        SeamlessDeviceNameField(
                            placeholder: "设备名称",
                            text: Binding(
                                get: { mgr.deviceName },
                                set: { mgr.previewDeviceName($0) }
                            ),
                            onCommit: {
                                mgr.commitDeviceName()
                            }
                        )
                        .frame(height: 22)
                        .clipped()

                        Text(mgr.localIpDisplay)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(2)

                        Text("配对码：\(mgr.identity.pairCode)")
                            .font(.headline)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: 88, alignment: .leading)

                    VStack(alignment: .trailing, spacing: 8) {
                        Button {
                            presentQrScannerNative()
                        } label: {
                            Image("btn_scan")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 44, height: 44)
                        }

                        Spacer(minLength: 0)

                        Button {
                            presentAboutNative()
                        } label: {
                            Text("关于")
                                .font(.caption.weight(.medium))
                                .foregroundColor(.accentColor)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(Color(.tertiarySystemFill))
                                .cornerRadius(12)
                        }
                    }
                    .frame(height: 88)
                }
                .padding(10)
                .background(Color(.secondarySystemBackground))
                .cornerRadius(8)

                // 连接输入栏
                HStack(spacing: 10) {
                    TextField("目标 IP 地址", text: $ipInput)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                        .keyboardType(.numbersAndPunctuation)
                        .disabled(isInputsLocked)
                        .frame(minWidth: 0, maxWidth: .infinity)

                    FocusableNumberField(
                        placeholder: "6位配对码",
                        text: $codeInput,
                        isFocused: $focusCodeField,
                        isEnabled: !isInputsLocked
                    )
                    .frame(width: 96, height: 34)
                    .clipped()

                    Button("连接") {
                        focusCodeField = false
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        mgr.connectToPeer(
                            ip: ipInput.trimmingCharacters(in: .whitespaces),
                            port: mgr.listenPort,
                            pairCode: codeInput.trimmingCharacters(in: .whitespaces),
                            isFreshPair: true
                        )
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(width: 68)
                    .background(isInputsLocked ? Color.gray.opacity(0.35) : Color.accentColor)
                    .foregroundColor(.white)
                    .cornerRadius(8)
                    .disabled(isInputsLocked)
                }

                // 操作按钮栏（左右各占屏幕一半宽度）
                HStack(spacing: 10) {
                    Button {
                        dismissKeyboardAndCancelTempOverride()
                        showFilePicker = true
                    } label: {
                        Text("传送文件")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(Color.accentColor)
                            .foregroundColor(.white)
                            .cornerRadius(8)
                    }
                    .sheet(isPresented: $showFilePicker) {
                        MultiFilePicker { urls in
                            dispatchSend(urls: urls, clip: nil)
                        }
                    }

                    Button {
                        dismissKeyboardAndCancelTempOverride()
                        let txt = UIPasteboard.general.string ?? ""
                        if txt.isEmpty {
                            mgr.log("当前剪贴板无文本内容")
                        } else {
                            dispatchSend(urls: [], clip: txt)
                        }
                    } label: {
                        Text("传送剪贴板")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(Color(.secondarySystemBackground))
                            .foregroundColor(.accentColor)
                            .cornerRadius(8)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(Color.accentColor.opacity(0.45), lineWidth: 1)
                            )
                    }
                }

                // LiveContainer 专属目录状态与一次性提示栏（原生环境不显示）
                if storage.isLiveContainer {
                    if !storage.hasValidAuthorizedFolder {
                        let fallbackCount = storage.getPendingFallbackFiles().count
                        HStack(spacing: 8) {
                            Text("LC 容器：未绑定「文件」保存目录")
                                .font(.caption)
                                .foregroundColor(.orange)
                                .lineLimit(1)
                            Spacer()
                            if fallbackCount > 0 {
                                Button("导出(\(fallbackCount))") {
                                    exportPendingFallbackFiles()
                                }
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.accentColor.opacity(0.16))
                                .foregroundColor(.accentColor)
                                .cornerRadius(6)
                            }
                            Button("选择目录") {
                                presentNativeFolderPicker()
                            }
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.orange.opacity(0.18))
                            .foregroundColor(.orange)
                            .cornerRadius(6)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color(.secondarySystemBackground))
                        .cornerRadius(8)
                    } else if storage.showOneTimeBoundBanner {
                        HStack(spacing: 8) {
                            Text("已绑定「文件」目录：\(storage.displayFolderPath)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button("更改") {
                                presentNativeFolderPicker()
                            }
                            .font(.caption)
                            .foregroundColor(.accentColor)

                            Button("知道了") {
                                storage.dismissOneTimeBanner()
                            }
                            .font(.caption.weight(.medium))
                            .foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color(.secondarySystemBackground))
                        .cornerRadius(8)
                    }
                }

                // 中下部整体滚动区域：同层局域网设备 + 已配对/在线设备 + 日志框
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        // 同层局域网设备（仅未配对新设备）
                        VStack(alignment: .leading, spacing: 6) {
                            Text("同层局域网设备（点击填入）：")
                                .font(.caption)
                                .foregroundColor(.secondary)

                            VStack(spacing: 6) {
                                if mgr.discoveredDevices.isEmpty {
                                    Text("暂无未配对设备（跨路由请直接在上方输入 IP 或扫码）")
                                        .font(.footnote)
                                        .foregroundColor(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(10)
                                        .background(Color(.secondarySystemBackground))
                                        .cornerRadius(8)
                                } else {
                                    ForEach(mgr.discoveredDevices) { d in
                                        Button {
                                            if !activeConnectedPeers.isEmpty {
                                                if !isTempFillOverride {
                                                    savedLockedIp = ipInput
                                                    savedLockedCode = codeInput
                                                }
                                                isTempFillOverride = true
                                            }
                                            ipInput = (d.port > 0 && d.port != Constants.DEFAULT_PORT)
                                                ? "\(d.ip):\(d.port)"
                                                : d.ip
                                            codeInput = ""
                                            focusCodeField = true
                                        } label: {
                                            HStack {
                                                Text("\(d.name) (\(d.ip))")
                                                    .font(.footnote)
                                                Spacer()
                                                Text("填入")
                                                    .font(.caption)
                                                    .foregroundColor(.accentColor)
                                            }
                                            .padding(10)
                                            .background(Color(.secondarySystemBackground))
                                            .cornerRadius(8)
                                        }
                                        .buttonStyle(PlainButtonStyle())
                                    }
                                }
                            }
                        }

                        // 已配对 / 在线设备（最近连接排在首位，左滑显示删除按钮）
                        VStack(alignment: .leading, spacing: 6) {
                            Text("已配对 / 在线设备（最近连接排在首位）：")
                                .font(.caption)
                                .foregroundColor(.secondary)

                            VStack(spacing: 6) {
                                if mgr.savedPeers.isEmpty {
                                    Text("暂无已配对设备")
                                        .font(.footnote)
                                        .foregroundColor(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(10)
                                        .background(Color(.secondarySystemBackground))
                                        .cornerRadius(8)
                                } else {
                                    ForEach(mgr.savedPeers) { p in
                                        SwipeToDeletePeerRow(
                                            peer: p,
                                            connectedHighlightColor: connectedPeerHighlightColor,
                                            openedPeerId: $swipedPeerId,
                                            isDraggingRow: $isSwipingPeerRow,
                                            onDismissKeyboard: {
                                                dismissKeyboardAndCancelTempOverride()
                                            },
                                            onToggleConnect: {
                                                if p.connected {
                                                    mgr.disconnectPeer(p.deviceId)
                                                } else {
                                                    let port = p.port > 0 ? p.port : Constants.DEFAULT_PORT
                                                    mgr.connectToPeer(ip: p.ip, port: port, pairCode: p.pairCode)
                                                }
                                            },
                                            onDelete: {
                                                confirmDeletePeerNative(p)
                                            }
                                        )
                                    }
                                }
                            }
                        }

                        // 常驻日志框（与上方卡片等宽）
                        VStack(alignment: .leading, spacing: 6) {
                            Text("运行与接收日志（最新在首行）：")
                                .font(.caption)
                                .foregroundColor(.secondary)

                            LazyVStack(alignment: .leading, spacing: 3) {
                                if mgr.logs.isEmpty {
                                    Text("暂无日志")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.secondary)
                                } else {
                                    ForEach(Array(mgr.logs.enumerated()), id: \.offset) { _, line in
                                        Text(line)
                                            .font(.system(size: 11, design: .monospaced))
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                            }
                            .padding(10)
                            .background(Color(.systemGray6))
                            .cornerRadius(8)
                        }
                    }
                    .padding(.bottom, mgr.isTransferring ? 116 : 16)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .background(
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        dismissKeyboardAndCancelTempOverride()
                    }
            )
        }
    }

    // MARK: - 第 2 页：文件（空白占位页面）
    private var filesPageView: some View {
        swipeablePage {
            VStack(alignment: .leading, spacing: 0) {
                Text("文件")
                    .font(.title2.weight(.bold))
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
    }

    // MARK: - 第 3 页：历史（空白占位页面）
    private var historyPageView: some View {
        swipeablePage {
            VStack(alignment: .leading, spacing: 0) {
                Text("历史")
                    .font(.title2.weight(.bold))
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
    }

    // MARK: - 第 4 页：设置（后台保活 + 屏幕常亮 + 监听端口号）
    private var settingsPageView: some View {
        swipeablePage {
            VStack(alignment: .leading, spacing: 14) {
                Text("设置")
                    .font(.title2.weight(.bold))
                    .padding(.horizontal, 16)
                    .padding(.top, 14)

                ScrollView {
                    VStack(spacing: 12) {
                        // 监听端口号卡片（与 Windows 端功能一致）
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("监听端口号")
                                        .font(.subheadline.weight(.semibold))
                                    Text("默认 \(Constants.DEFAULT_PORT)（范围 1024-65535）")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                TextField("\(Constants.DEFAULT_PORT)", text: $portInput)
                                    .textFieldStyle(RoundedBorderTextFieldStyle())
                                    .keyboardType(.numberPad)
                                    .multilineTextAlignment(.center)
                                    .frame(width: 78)

                                Button("保存") {
                                    dismissKeyboardAndCancelTempOverride()
                                    let trimmed = portInput.trimmingCharacters(in: .whitespacesAndNewlines)
                                    guard let p = UInt16(trimmed), p >= 1024, p <= 65535 else {
                                        portStatusIsError = true
                                        portStatusText = "端口号无效，请输入 1024 ~ 65535 之间的数字"
                                        return
                                    }
                                    if mgr.updateListenPort(p) {
                                        portStatusIsError = false
                                        portStatusText = "已保存并监听端口 \(p)"
                                    }
                                }
                                .font(.subheadline.weight(.medium))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(Color.accentColor)
                                .foregroundColor(.white)
                                .cornerRadius(8)
                            }

                            if let status = portStatusText {
                                Text(status)
                                    .font(.caption)
                                    .foregroundColor(portStatusIsError ? .red : .green)
                            }
                        }
                        .padding(14)
                        .background(Color(.secondarySystemBackground))
                        .cornerRadius(12)

                        // 后台保活 + 屏幕常亮卡片
                        VStack(spacing: 0) {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("后台保活")
                                        .font(.subheadline.weight(.semibold))
                                    Text("切到后台或锁屏后维持局域网设备连接")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Toggle("", isOn: $mgr.keepAliveInBackground)
                                    .labelsHidden()
                            }
                            .padding(.vertical, 10)

                            Divider()

                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("屏幕常亮")
                                        .font(.subheadline.weight(.semibold))
                                    Text("保持屏幕唤醒，防止大文件传输中途休眠")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Toggle("", isOn: $mgr.keepScreenOn)
                                    .labelsHidden()
                            }
                            .padding(.vertical, 10)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 4)
                        .background(Color(.secondarySystemBackground))
                        .cornerRadius(12)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        dismissKeyboardAndCancelTempOverride()
                    }
            )
        }
    }

    var body: some View {
        ZStack {
            // 原生系统 TabView（iOS 26 / iOS 27 自动呈现原生液态玻璃导航栏，iOS 14~25 呈现原生标准导航栏）
            TabView(selection: $selectedTab) {
                homePageView
                    .tabItem {
                        Image(systemName: "house.fill")
                        Text("主页")
                    }
                    .tag(0)

                filesPageView
                    .tabItem {
                        Image(systemName: "folder.fill")
                        Text("文件")
                    }
                    .tag(1)

                historyPageView
                    .tabItem {
                        Image(systemName: "clock.arrow.circlepath")
                        Text("历史")
                    }
                    .tag(2)

                settingsPageView
                    .tabItem {
                        Image(systemName: "gearshape.fill")
                        Text("设置")
                    }
                    .tag(3)
            }
            .background(
                TabBarSwipeBridge(selectedTab: $selectedTab)
                    .frame(width: 0, height: 0)
            )

            // 浮动传输进度条（悬浮于原生 TabBar 上方）
            if mgr.isTransferring {
                VStack {
                    Spacer()
                    VStack(spacing: 8) {
                        Text(mgr.progressLabel)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        ProgressView(value: mgr.progressValue)
                            .frame(maxWidth: .infinity)

                        Button {
                            mgr.abortTransfer()
                        } label: {
                            Text("中止传送")
                                .font(.subheadline.weight(.medium))
                                .frame(width: 170, height: 38)
                                .background(Color.red.opacity(mgr.isProgressFinishing ? 0.06 : 0.14))
                                .foregroundColor(Color.red.opacity(mgr.isProgressFinishing ? 0.4 : 1.0))
                                .cornerRadius(8)
                        }
                        .disabled(mgr.isProgressFinishing)
                        .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .padding(12)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(12)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(0.22), radius: 8, x: 0, y: 3)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 58)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if showZoomedQr, let qr = mgr.cachedQrImage {
                ZStack {
                    Color.black.opacity(0.85)
                        .ignoresSafeArea()
                    VStack(spacing: 16) {
                        Text("\(Constants.APP_NAME) \(Constants.APP_VERSION)\n作者 \(Constants.APP_AUTHOR)")
                            .font(.headline)
                            .multilineTextAlignment(.center)
                            .foregroundColor(.white)
                        Image(uiImage: qr)
                            .resizable()
                            .interpolation(.none)
                            .scaledToFit()
                            .frame(width: 280, height: 280)
                            .padding(14)
                            .background(Color.white)
                            .cornerRadius(14)
                        Text("本机固定配对码：\(mgr.identity.pairCode)\n点击任意位置关闭")
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                            .foregroundColor(.white)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    showZoomedQr = false
                }
            }
        }
        .onAppear {
            portInput = "\(mgr.listenPort)"
            UIApplication.shared.isIdleTimerDisabled = mgr.keepScreenOn
            mgr.refreshLocalNetworkInfoIfNeeded()
            syncInputsWithConnectionState()
            if !hasCheckedLcOnLaunch {
                hasCheckedLcOnLaunch = true
                storage.refreshAuthorizationState()
                if storage.isLiveContainer && !storage.hasValidAuthorizedFolder {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                        showLcSetupAlert = true
                    }
                }
            }
        }
        .onChange(of: selectedTab) { _ in
            dismissKeyboardAndCancelTempOverride()
        }
        .onChange(of: mgr.keepScreenOn) { newVal in
            UIApplication.shared.isIdleTimerDisabled = newVal
        }
        .onChange(of: mgr.savedPeers) { _ in
            if activeConnectedPeers.isEmpty {
                isTempFillOverride = false
            }
            syncInputsWithConnectionState()
        }
        .onChange(of: mgr.peerConnectedTick) { _ in
            isTempFillOverride = false
            syncInputsWithConnectionState()
            if showZoomedQr {
                showZoomedQr = false
            }
        }
        .onChange(of: mgr.peerConnectFailedTick) { _ in
            if isTempFillOverride {
                isTempFillOverride = false
                ipInput = savedLockedIp
                codeInput = savedLockedCode
            }
        }
        .sheet(isPresented: $showTargetSheet) {
            NavigationView {
                List(mgr.connectedPeers()) { peer in
                    Button {
                        if selectedTargetIds.contains(peer.deviceId) { selectedTargetIds.remove(peer.deviceId) }
                        else { selectedTargetIds.insert(peer.deviceId) }
                    } label: {
                        HStack {
                            Text("\(peer.name) (\(peer.ip))")
                            Spacer()
                            if selectedTargetIds.contains(peer.deviceId) { Image(systemName: "checkmark") }
                        }
                    }
                }
                .navigationTitle("选择接收设备")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") {
                            let leftover = pendingUrls
                            pendingUrls = []
                            pendingClip = nil
                            showTargetSheet = false
                            StorageManager.shared.cleanupTempFileUrls(leftover)
                        }
                    }
                    ToolbarItemGroup(placement: .confirmationAction) {
                        Button("反选") {
                            let allIds = Set(mgr.connectedPeers().map { $0.deviceId })
                            selectedTargetIds = allIds.subtracting(selectedTargetIds)
                        }
                        Button("确认发送") {
                            let ids = Array(selectedTargetIds)
                            let urlsToSend = pendingUrls
                            let clipToSend = pendingClip
                            pendingUrls = []
                            pendingClip = nil
                            showTargetSheet = false
                            guard !ids.isEmpty else {
                                StorageManager.shared.cleanupTempFileUrls(urlsToSend)
                                return
                            }
                            if !urlsToSend.isEmpty { mgr.sendFiles(urls: urlsToSend, targetIds: ids) }
                            if let c = clipToSend { mgr.sendClipboard(text: c, targetIds: ids) }
                        }
                    }
                }
            }
            .onDisappear {
                if !pendingUrls.isEmpty {
                    let leftover = pendingUrls
                    pendingUrls = []
                    pendingClip = nil
                    StorageManager.shared.cleanupTempFileUrls(leftover)
                }
            }
        }
        .alert(isPresented: $showLcSetupAlert) {
            Alert(
                title: Text("检测到运行于 LiveContainer"),
                message: Text("为使接收的文件可直接显示在系统「文件」App 中，请先选择一个目标目录（推荐在下一步直接点击「下载」或「我的iPhone」后点右上角「打开」）。\n\n程序将自动在该目录下创建「MFiles」目录用于后续读写。\n\n提示：若点击「打开」无反应，请先在 LiveContainer 中长按本应用图标 →「设置」→ 开启「修复文件导入」。"),
                primaryButton: .default(Text("去选择目录")) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        presentNativeFolderPicker()
                    }
                },
                secondaryButton: .cancel(Text("暂不设置"))
            )
        }
    }

    private func dispatchSend(urls: [URL], clip: String?) {
        let active = mgr.connectedPeers()
        if active.isEmpty {
            mgr.log("当前无已连接设备，请先配对连接")
            StorageManager.shared.cleanupTempFileUrls(urls)
            return
        }
        if active.count == 1 {
            if !urls.isEmpty { mgr.sendFiles(urls: urls, targetIds: [active[0].deviceId]) }
            if let c = clip { mgr.sendClipboard(text: c, targetIds: [active[0].deviceId]) }
            return
        }
        pendingUrls = urls
        pendingClip = clip
        selectedTargetIds = Set(active.map { $0.deviceId })
        showTargetSheet = true
    }
}

// MARK: - 关于界面与 GitHub Release 检查更新
private struct AboutSheetView: View {
    @Environment(\.presentationMode) private var presentationMode
    var onClose: (() -> Void)? = nil
    @State private var isChecking = false
    @State private var statusMessage: String?
    @State private var newVersionTag: String?
    @State private var releaseUrl: URL?
    @State private var showNewVersionAlert = false

    private let projectUrlString = "https://github.com/softmgr/MFiles-Public"

    private func closeSelf() {
        if let onClose = onClose {
            onClose()
        } else {
            presentationMode.wrappedValue.dismiss()
        }
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 12) {
                Spacer().frame(height: 12)

                if let logo = UIImage(named: "QrLogo") {
                    Image(uiImage: logo)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 80, height: 80)
                        .cornerRadius(18)
                        .shadow(color: Color.black.opacity(0.12), radius: 6, x: 0, y: 3)
                }

                Text(Constants.APP_NAME)
                    .font(.title2.weight(.bold))

                VStack(spacing: 5) {
                    Text("版本：\(Constants.APP_VERSION)")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Text("作者：\(Constants.APP_AUTHOR)")
                        .font(.subheadline)
                        .foregroundColor(.secondary)

                    Button {
                        if let url = URL(string: projectUrlString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        Text(projectUrlString)
                            .font(.footnote)
                            .foregroundColor(.accentColor)
                            .underline()
                    }
                    .padding(.top, 2)

                    Text("Copyright © 2026 softmgr. All rights reserved.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .padding(.top, 2)
                }

                VStack(spacing: 10) {
                    Button {
                        checkGithubUpdate()
                    } label: {
                        HStack(spacing: 8) {
                            if isChecking {
                                ProgressView()
                            }
                            Text(isChecking ? "正在检查更新..." : "检查更新")
                                .font(.subheadline.weight(.semibold))
                        }
                        .frame(width: 200, height: 42)
                        .background(Color.accentColor)
                        .foregroundColor(.white)
                        .cornerRadius(10)
                    }
                    .disabled(isChecking)

                    Button {
                        closeSelf()
                    } label: {
                        Text("关闭")
                            .font(.subheadline.weight(.medium))
                            .frame(width: 200, height: 40)
                            .background(Color(.secondarySystemBackground))
                            .foregroundColor(.primary)
                            .cornerRadius(10)
                    }
                }
                .padding(.top, 10)

                if let msg = statusMessage {
                    Text(msg)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                Spacer()
            }
            .padding()
            .navigationTitle("关于")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        closeSelf()
                    }
                }
            }
            .alert(isPresented: $showNewVersionAlert) {
                Alert(
                    title: Text("发现新版本 \(newVersionTag ?? "")"),
                    message: Text("当前版本：\(Constants.APP_VERSION)\n是否立即前往更新页面下载？"),
                    primaryButton: .default(Text("立即前往")) {
                        if let url = releaseUrl {
                            UIApplication.shared.open(url)
                        }
                    },
                    secondaryButton: .cancel(Text("稍后再说"))
                )
            }
        }
    }

    private func checkGithubUpdate() {
        guard !isChecking,
              let url = URL(string: "https://api.github.com/repos/\(Constants.GITHUB_REPO)/releases/latest") else {
            return
        }
        isChecking = true
        statusMessage = nil

        var req = URLRequest(url: url)
        req.timeoutInterval = 8.0
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

        URLSession.shared.dataTask(with: req) { data, response, error in
            DispatchQueue.main.async {
                isChecking = false
                if let error = error {
                    statusMessage = "检查更新失败：\(error.localizedDescription)"
                    return
                }
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      let data = data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tagName = json["tag_name"] as? String else {
                    statusMessage = "未能获取最新版本信息"
                    return
                }

                let htmlUrlStr = (json["html_url"] as? String) ?? "https://github.com/\(Constants.GITHUB_REPO)/releases"
                if Self.isRemoteVersionNewer(remote: tagName, local: Constants.APP_VERSION) {
                    newVersionTag = tagName
                    releaseUrl = URL(string: htmlUrlStr)
                    statusMessage = "发现新版本：\(tagName)"
                    showNewVersionAlert = true
                } else {
                    statusMessage = "已是最新版"
                }
            }
        }.resume()
    }

    private static func isRemoteVersionNewer(remote: String, local: String) -> Bool {
        func parse(_ v: String) -> [Int] {
            var s = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
            if let dash = s.firstIndex(of: "-") { s = String(s[..<dash]) }
            return s.split(separator: ".").compactMap { Int($0) }
        }
        var r = parse(remote)
        var l = parse(local)
        let n = max(r.count, l.count)
        while r.count < n { r.append(0) }
        while l.count < n { l.append(0) }
        for i in 0..<n {
            if r[i] > l[i] { return true }
            if r[i] < l[i] { return false }
        }
        return false
    }
}

private struct PeerCardForegroundView: View {
    let peer: PeerInfo
    let connectedHighlightColor: Color
    let onToggleConnect: () -> Void

    var body: some View {
        let isOnlineOrConnected = peer.connected || peer.onlineInLan
        HStack(spacing: 10) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 16))
                .foregroundColor(isOnlineOrConnected ? .green : .secondary)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(peer.name)
                    .font(peer.connected ? .footnote.weight(.semibold) : .footnote)
                    .foregroundColor(peer.connected ? connectedHighlightColor : .primary)
                    .lineLimit(1)
                Text("(\(peer.ip))")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()

            Button {
                onToggleConnect()
            } label: {
                Text(peer.connected ? "断开" : "连接")
                    .font(.footnote.weight(.medium))
                    .frame(width: 78, height: 32)
                    .background(Color(.tertiarySystemFill))
                    .foregroundColor(.accentColor)
                    .cornerRadius(6)
            }
            .buttonStyle(PlainButtonStyle())
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.secondarySystemBackground))
        .edgesIgnoringSafeArea(.all)
    }
}

private struct SwipeToDeletePeerRow: View {
    let peer: PeerInfo
    let connectedHighlightColor: Color
    @Binding var openedPeerId: String?
    @Binding var isDraggingRow: Bool
    let onDismissKeyboard: () -> Void
    let onToggleConnect: () -> Void
    let onDelete: () -> Void

    var body: some View {
        SwipeablePeerCardRepresentable(
            peer: peer,
            connectedHighlightColor: connectedHighlightColor,
            openedPeerId: $openedPeerId,
            isDraggingRow: $isDraggingRow,
            onDismissKeyboard: onDismissKeyboard,
            onToggleConnect: onToggleConnect,
            onDelete: onDelete
        )
        .frame(height: 52)
    }
}

private struct SwipeablePeerCardRepresentable: UIViewRepresentable {
    let peer: PeerInfo
    let connectedHighlightColor: Color
    @Binding var openedPeerId: String?
    @Binding var isDraggingRow: Bool
    let onDismissKeyboard: () -> Void
    let onToggleConnect: () -> Void
    let onDelete: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> SwipeCardContainerView {
        let view = SwipeCardContainerView()
        let coord = context.coordinator
        view.onDragStateChanged = { dragging in
            DispatchQueue.main.async {
                coord.parent.isDraggingRow = dragging
            }
        }
        view.onOpenStateChanged = { isOpen in
            DispatchQueue.main.async {
                if isOpen {
                    if coord.parent.openedPeerId != coord.parent.peer.deviceId {
                        coord.parent.openedPeerId = coord.parent.peer.deviceId
                    }
                } else if coord.parent.openedPeerId == coord.parent.peer.deviceId {
                    coord.parent.openedPeerId = nil
                }
            }
        }
        view.onDeleteTapped = {
            coord.parent.onDelete()
        }
        view.configure(rootView: makeForegroundView(container: view))
        return view
    }

    func updateUIView(_ uiView: SwipeCardContainerView, context: Context) {
        context.coordinator.parent = self
        uiView.update(rootView: makeForegroundView(container: uiView))
        let shouldBeOpen = (openedPeerId == peer.deviceId)
        if !shouldBeOpen && uiView.isOpenOrOpening {
            uiView.settle(open: false, velocityX: 0)
        }
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: SwipeCardContainerView, context: Context) -> CGSize? {
        return CGSize(width: proposal.width ?? 300, height: 52)
    }

    private func makeForegroundView(container: SwipeCardContainerView) -> PeerCardForegroundView {
        PeerCardForegroundView(
            peer: peer,
            connectedHighlightColor: connectedHighlightColor,
            onToggleConnect: {
                onDismissKeyboard()
                if container.isOpenOrOpening {
                    container.settle(open: false, velocityX: 0)
                    return
                }
                onToggleConnect()
            }
        )
    }

    final class Coordinator {
        var parent: SwipeablePeerCardRepresentable
        init(parent: SwipeablePeerCardRepresentable) {
            self.parent = parent
        }
    }
}

private final class OutsideTouchDismissRecognizer: UIGestureRecognizer {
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
        guard let touch = touches.first, let view = targetView, view.window != nil else {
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

private final class SwipeCardContainerView: UIView, UIGestureRecognizerDelegate {
    private let deleteWidth: CGFloat = 74
    private let deleteButton = UIButton(type: .system)
    private var hostingController: UIHostingController<PeerCardForegroundView>?
    private lazy var panRecognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
    private lazy var tapRecognizer = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
    private var outsideTouchRecognizer: OutsideTouchDismissRecognizer?

    private var currentOffset: CGFloat = 0
    private var panStartOffset: CGFloat = 0
    private var scrollOffsetObs: NSKeyValueObservation?
    private var lastObservedScrollOffset: CGPoint = .zero
    private var lastDeleteTriggerTime: TimeInterval = 0

    var onDragStateChanged: ((Bool) -> Void)?
    var onOpenStateChanged: ((Bool) -> Void)?
    var onDeleteTapped: (() -> Void)?

    var isOpenOrOpening: Bool {
        currentOffset < -1
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        layer.cornerRadius = 8
        if #available(iOS 13.0, *) {
            layer.cornerCurve = .continuous
        }
        backgroundColor = .secondarySystemBackground

        deleteButton.backgroundColor = .systemRed
        deleteButton.setTitle("删除", for: .normal)
        deleteButton.setTitleColor(.white, for: .normal)
        deleteButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        deleteButton.isHidden = true
        deleteButton.addTarget(self, action: #selector(didTapDelete), for: .touchUpInside)
        addSubview(deleteButton)

        panRecognizer.delegate = self
        panRecognizer.cancelsTouchesInView = true
        addGestureRecognizer(panRecognizer)

        // 优先捕获展开态下的所有点击（含红色删除按钮），防止外层 SwiftUI onTapGesture 吞掉事件
        tapRecognizer.delegate = self
        tapRecognizer.cancelsTouchesInView = true
        addGestureRecognizer(tapRecognizer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        scrollOffsetObs?.invalidate()
        removeOutsideTouchMonitor()
    }

    private func installOutsideTouchMonitor() {
        guard let win = window else { return }
        if let existing = outsideTouchRecognizer {
            if existing.view !== win {
                existing.view?.removeGestureRecognizer(existing)
                win.addGestureRecognizer(existing)
            }
            return
        }
        let gr = OutsideTouchDismissRecognizer(target: nil, action: nil)
        gr.targetView = self
        gr.onOutsideTouch = { [weak self] in
            self?.settle(open: false, velocityX: 0)
        }
        win.addGestureRecognizer(gr)
        outsideTouchRecognizer = gr
    }

    private func removeOutsideTouchMonitor() {
        if let gr = outsideTouchRecognizer {
            gr.view?.removeGestureRecognizer(gr)
            outsideTouchRecognizer = nil
        }
    }

    func configure(rootView: PeerCardForegroundView) {
        let hc = UIHostingController(rootView: rootView)
        hc.view.backgroundColor = .secondarySystemBackground
        hc.view.insetsLayoutMarginsFromSafeArea = false
        hc.view.frame = bounds
        addSubview(hc.view)
        hostingController = hc
    }

    func update(rootView: PeerCardForegroundView) {
        hostingController?.rootView = rootView
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        deleteButton.frame = CGRect(x: bounds.width - deleteWidth, y: 0, width: deleteWidth, height: bounds.height)
        if let fg = hostingController?.view {
            fg.bounds = CGRect(origin: .zero, size: bounds.size)
            fg.center = CGPoint(x: bounds.midX + currentOffset, y: bounds.midY)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        scrollOffsetObs?.invalidate()
        scrollOffsetObs = nil
        guard window != nil else {
            removeOutsideTouchMonitor()
            return
        }
        if isOpenOrOpening {
            installOutsideTouchMonitor()
        }

        var parentView = superview
        while let v = parentView {
            if let scrollView = v as? UIScrollView {
                lastObservedScrollOffset = scrollView.contentOffset
                scrollOffsetObs = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] sv, _ in
                    guard let self = self else { return }
                    let dy = abs(sv.contentOffset.y - self.lastObservedScrollOffset.y)
                    self.lastObservedScrollOffset = sv.contentOffset
                    if dy > 1.5 && self.isOpenOrOpening && self.panRecognizer.state != .began && self.panRecognizer.state != .changed {
                        self.settle(open: false, velocityX: 0)
                    }
                }
                break
            }
            parentView = v.superview
        }
    }

    private func applyOffset(_ offset: CGFloat) {
        currentOffset = offset
        deleteButton.isHidden = (offset >= -0.5)
        if let fg = hostingController?.view {
            fg.center = CGPoint(x: bounds.midX + offset, y: bounds.midY)
        }
    }

    func settle(open: Bool, velocityX: CGFloat) {
        let target: CGFloat = open ? -deleteWidth : 0
        let distance = abs(target - currentOffset)
        let springVelocity: CGFloat = distance > 1 ? min(abs(velocityX) / distance, 12.0) : 0

        if open {
            deleteButton.isHidden = false
            installOutsideTouchMonitor()
        } else {
            removeOutsideTouchMonitor()
        }
        onOpenStateChanged?(open)

        UIView.animate(
            withDuration: 0.28,
            delay: 0,
            usingSpringWithDamping: 0.86,
            initialSpringVelocity: springVelocity,
            options: [.allowUserInteraction, .beginFromCurrentState],
            animations: {
                self.currentOffset = target
                if let fg = self.hostingController?.view {
                    fg.center = CGPoint(x: self.bounds.midX + target, y: self.bounds.midY)
                }
            },
            completion: { _ in
                if !open && self.currentOffset >= -0.5 {
                    self.deleteButton.isHidden = true
                }
            }
        )
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if isOpenOrOpening && !deleteButton.isHidden && deleteButton.frame.contains(point) {
            return deleteButton
        }
        return super.hitTest(point, with: event)
    }

    @objc private func didTapDelete() {
        let now = Date().timeIntervalSince1970
        guard now - lastDeleteTriggerTime > 0.35 else { return }
        lastDeleteTriggerTime = now
        settle(open: false, velocityX: 0)
        onDeleteTapped?()
    }

    @objc private func handleTap(_ gr: UITapGestureRecognizer) {
        if gr.state == .ended && isOpenOrOpening {
            settle(open: false, velocityX: 0)
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === tapRecognizer {
            // 触摸落在红色删除按钮上时，直接交给 UIButton 原生 .touchUpInside 处理
            if touch.view is UIControl || deleteButton.frame.contains(touch.location(in: self)) {
                return false
            }
        }
        return true
    }

    @objc private func handlePan(_ gr: UIPanGestureRecognizer) {
        switch gr.state {
        case .began:
            onDragStateChanged?(true)
            removeOutsideTouchMonitor()
            layer.removeAllAnimations()
            hostingController?.view.layer.removeAllAnimations()
            panStartOffset = currentOffset
            onOpenStateChanged?(true)
        case .changed:
            let dx = gr.translation(in: self).x
            let raw = panStartOffset + dx
            let clamped: CGFloat
            if raw > 0 {
                clamped = 0
            } else if raw < -deleteWidth {
                let excess = -deleteWidth - raw
                clamped = -deleteWidth - pow(excess, 0.72)
            } else {
                clamped = raw
            }
            applyOffset(clamped)
        case .ended:
            onDragStateChanged?(false)
            let vx = gr.velocity(in: self).x
            let shouldOpen: Bool
            if vx < -260 {
                shouldOpen = true
            } else if vx > 260 {
                shouldOpen = false
            } else {
                shouldOpen = (currentOffset < -deleteWidth * 0.42)
            }
            settle(open: shouldOpen, velocityX: vx)
        case .cancelled, .failed:
            onDragStateChanged?(false)
            settle(open: currentOffset < -deleteWidth * 0.5, velocityX: 0)
        default:
            break
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === tapRecognizer {
            guard isOpenOrOpening else { return false }
            let pt = tapRecognizer.location(in: self)
            return !deleteButton.frame.contains(pt)
        }
        if gestureRecognizer === panRecognizer {
            let v = panRecognizer.velocity(in: self)
            // 45° 斜滑或纵向滚动直接放弃，交由外层 ScrollView 流畅滚动
            if abs(v.x) <= abs(v.y) * 1.35 {
                return false
            }
            // 关闭状态下仅响应向左滑，不拦截向右边缘滑动
            if currentOffset >= 0 && v.x > 0 {
                return false
            }
            return true
        }
        return true
    }
}

struct SeamlessDeviceNameField: UIViewRepresentable {
    let placeholder: String
    @Binding var text: String
    var onCommit: () -> Void

    func makeUIView(context: Context) -> UITextField {
        let tf = UITextField()
        tf.borderStyle = .none
        tf.backgroundColor = .clear
        tf.font = UIFont.systemFont(ofSize: 13.5, weight: .semibold)
        tf.textColor = .label
        tf.placeholder = placeholder
        tf.returnKeyType = .done
        tf.autocorrectionType = .no
        tf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tf.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tf.delegate = context.coordinator
        tf.addTarget(context.coordinator, action: #selector(Coordinator.textChanged(_:)), for: .editingChanged)
        return tf
    }

    func updateUIView(_ uiView: UITextField, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextField, context: Context) -> CGSize? {
        return CGSize(width: proposal.width ?? 140, height: proposal.height ?? 22)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onCommit: onCommit)
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        @Binding var text: String
        var onCommit: () -> Void

        init(text: Binding<String>, onCommit: @escaping () -> Void) {
            _text = text
            self.onCommit = onCommit
        }

        @objc func textChanged(_ sender: UITextField) {
            let raw = sender.text ?? ""
            let cleaned = TransferManager.sanitizeDeviceName(raw)
            if sender.text != cleaned {
                sender.text = cleaned
            }
            text = cleaned
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            textField.resignFirstResponder()
            return true
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            onCommit()
        }
    }
}

struct FocusableNumberField: UIViewRepresentable {
    let placeholder: String
    @Binding var text: String
    @Binding var isFocused: Bool
    var isEnabled: Bool

    func makeUIView(context: Context) -> UITextField {
        let tf = UITextField()
        tf.borderStyle = .roundedRect
        tf.keyboardType = .numberPad
        tf.placeholder = placeholder
        tf.font = UIFont.systemFont(ofSize: 15)
        tf.adjustsFontSizeToFitWidth = true
        tf.minimumFontSize = 12
        tf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tf.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tf.delegate = context.coordinator
        tf.addTarget(context.coordinator, action: #selector(Coordinator.textChanged(_:)), for: .editingChanged)
        return tf
    }

    func updateUIView(_ uiView: UITextField, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
        uiView.isEnabled = isEnabled
        if isFocused && isEnabled {
            DispatchQueue.main.async {
                if !uiView.isFirstResponder {
                    uiView.becomeFirstResponder()
                }
                let end = uiView.endOfDocument
                uiView.selectedTextRange = uiView.textRange(from: end, to: end)
                self.isFocused = false
            }
        }
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextField, context: Context) -> CGSize? {
        return CGSize(width: proposal.width ?? 96, height: proposal.height ?? 34)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        @Binding var text: String
        init(text: Binding<String>) { _text = text }
        @objc func textChanged(_ sender: UITextField) {
            text = sender.text ?? ""
        }
    }
}

struct MultiFilePicker: UIViewControllerRepresentable {
    var onPicked: ([URL]) -> Void
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onPicked: onPicked) }
    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPicked: ([URL]) -> Void
        init(onPicked: @escaping ([URL]) -> Void) { self.onPicked = onPicked }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPicked(urls)
        }
    }
}

final class NativeFolderPicker: NSObject, UIDocumentPickerDelegate {
    static let shared = NativeFolderPicker()
    private var onPicked: ((URL) -> Void)?
    private var onCancel: (() -> Void)?

    func present(onPicked: @escaping (URL) -> Void, onCancel: (() -> Void)? = nil) {
        guard let presenter = TopVCNavigator.topMostViewController() else {
            TransferManager.shared.log("无法获取顶层视图控制器，打开目录选择器失败")
            return
        }
        self.onPicked = onPicked
        self.onCancel = onCancel

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.modalPresentationStyle = .formSheet
        picker.delegate = self
        presenter.present(picker, animated: true) {
            TransferManager.shared.log("已弹出系统目录选择器，请选择目标目录后点击右上角「打开」")
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let picked = urls.first
        let callback = onPicked
        onPicked = nil
        onCancel = nil
        controller.dismiss(animated: true) {
            if let url = picked {
                callback?(url)
            } else {
                TransferManager.shared.log("系统目录选择器返回空路径")
            }
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        let callback = onCancel
        onPicked = nil
        onCancel = nil
        controller.dismiss(animated: true) {
            callback?()
        }
    }
}

final class NativeFileExporter: NSObject, UIDocumentPickerDelegate {
    static let shared = NativeFileExporter()
    private var onCompleted: (([URL]) -> Void)?

    func export(urls: [URL], onCompleted: (([URL]) -> Void)? = nil) {
        guard !urls.isEmpty, let presenter = TopVCNavigator.topMostViewController() else { return }
        self.onCompleted = onCompleted
        let picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
        picker.modalPresentationStyle = .formSheet
        picker.delegate = self
        presenter.present(picker, animated: true, completion: nil)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let cb = onCompleted
        onCompleted = nil
        controller.dismiss(animated: true) {
            cb?(urls)
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        onCompleted = nil
        controller.dismiss(animated: true, completion: nil)
    }
}

final class NativePhotoPickerDelegate: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    static let shared = NativePhotoPickerDelegate()
    var onPicked: ((UIImage) -> Void)?

    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        picker.dismiss(animated: true) {
            if let img = info[.originalImage] as? UIImage {
                self.onPicked?(img)
            }
        }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true, completion: nil)
    }
}

struct QrScannerSheet: View {
    @State private var torchOn = false
    @State private var statusHint = "将取景框对准 传送门 二维码（支持双指缩放 / 点击对焦）"
    var onScanned: (String) -> Void
    var onClose: () -> Void

    private func openNativePhotoLibrary() {
        guard let topVC = TopVCNavigator.topMostViewController() else { return }
        let picker = UIImagePickerController()
        picker.sourceType = .photoLibrary
        NativePhotoPickerDelegate.shared.onPicked = { image in
            if let text = detectQrInImage(image) {
                onScanned(text)
            } else {
                statusHint = "所选图片中未检测到有效二维码"
            }
        }
        picker.delegate = NativePhotoPickerDelegate.shared
        topVC.present(picker, animated: true, completion: nil)
    }

    var body: some View {
        ZStack {
            CameraQrPreviewView(torchOn: $torchOn) { code in
                onScanned(code)
            }
            .ignoresSafeArea()

            // 原生样式取景框遮罩
            GeometryReader { geo in
                let box = min(geo.size.width, geo.size.height) * 0.66
                ZStack {
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                    RoundedRectangle(cornerRadius: 16)
                        .frame(width: box, height: box)
                        .blendMode(.destinationOut)
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(Color.green, lineWidth: 2.5)
                        .frame(width: box, height: box)
                }
                .compositingGroup()
                .allowsHitTesting(false)
            }

            VStack {
                Text(statusHint)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.65))
                    .cornerRadius(8)
                    .padding(.horizontal, 16)
                    .padding(.top, 20)

                Spacer()

                HStack(spacing: 0) {
                    Button {
                        onClose()
                    } label: {
                        Text("取消")
                            .font(.subheadline)
                            .lineLimit(1)
                            .frame(width: 104, height: 38)
                            .foregroundColor(.white)
                            .background(Color.black.opacity(0.65))
                            .cornerRadius(8)
                    }

                    Spacer()

                    Button {
                        torchOn.toggle()
                    } label: {
                        Text(torchOn ? "关灯" : "手电筒")
                            .font(.subheadline)
                            .lineLimit(1)
                            .frame(width: 104, height: 38)
                            .foregroundColor(.white)
                            .background(Color.black.opacity(0.65))
                            .cornerRadius(8)
                    }

                    Spacer()

                    Button {
                        openNativePhotoLibrary()
                    } label: {
                        Text("从照片选择")
                            .font(.subheadline)
                            .lineLimit(1)
                            .frame(width: 104, height: 38)
                            .foregroundColor(.white)
                            .background(Color.black.opacity(0.65))
                            .cornerRadius(8)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 34)
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = TransferManager.shared.keepScreenOn
        }
    }

    private func detectQrInImage(_ image: UIImage) -> String? {
        guard let ciImg = CIImage(image: image) else { return nil }
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        let features = detector?.features(in: ciImg) as? [CIQRCodeFeature]
        return features?.first?.messageString
    }
}

struct CameraQrPreviewView: UIViewControllerRepresentable {
    @Binding var torchOn: Bool
    var onFound: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerVC {
        let vc = ScannerVC()
        vc.onFound = onFound
        return vc
    }

    func updateUIViewController(_ uiViewController: ScannerVC, context: Context) {
        uiViewController.setTorch(enabled: torchOn)
    }

    final class ScannerVC: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onFound: ((String) -> Void)?
        private let session = AVCaptureSession()
        private var videoDevice: AVCaptureDevice?
        private var previewLayer: AVCaptureVideoPreviewLayer?
        private var didEmit = false
        private var isConfigured = false
        private var baseZoom: CGFloat = 1.0

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black

            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.addSublayer(layer)
            previewLayer = layer

            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            view.addGestureRecognizer(pinch)

            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            view.addGestureRecognizer(tap)

            checkCameraAndSetup()
        }

        private func checkCameraAndSetup() {
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            if status == .authorized {
                setupAndStartSession()
            } else if status == .notDetermined {
                AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                    if granted {
                        DispatchQueue.main.async {
                            self?.setupAndStartSession()
                        }
                    }
                }
            }
        }

        private func setupAndStartSession() {
            guard !isConfigured else {
                if !didEmit && !session.isRunning {
                    DispatchQueue.global(qos: .userInitiated).async {
                        self.session.startRunning()
                    }
                }
                return
            }
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else { return }
            videoDevice = device
            session.addInput(input)

            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            isConfigured = true

            if !didEmit && !session.isRunning {
                DispatchQueue.global(qos: .userInitiated).async {
                    self.session.startRunning()
                }
            }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            if isConfigured && !didEmit && !session.isRunning {
                DispatchQueue.global(qos: .userInitiated).async {
                    self.session.startRunning()
                }
            }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            if session.isRunning {
                DispatchQueue.global(qos: .userInitiated).async {
                    self.session.stopRunning()
                }
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            previewLayer?.frame = view.bounds
        }

        func setTorch(enabled: Bool) {
            guard let dev = videoDevice, dev.hasTorch else { return }
            try? dev.lockForConfiguration()
            dev.torchMode = enabled ? .on : .off
            dev.unlockForConfiguration()
        }

        @objc private func handlePinch(_ gr: UIPinchGestureRecognizer) {
            guard let dev = videoDevice else { return }
            if gr.state == .began {
                baseZoom = dev.videoZoomFactor
            }
            let maxZoom = min(dev.activeFormat.videoMaxZoomFactor, 6.0)
            let desired = max(1.0, min(baseZoom * gr.scale, maxZoom))
            try? dev.lockForConfiguration()
            dev.videoZoomFactor = desired
            dev.unlockForConfiguration()
        }

        @objc private func handleTap(_ gr: UITapGestureRecognizer) {
            guard let dev = videoDevice, let layer = previewLayer else { return }
            let pt = gr.location(in: view)
            let devicePt = layer.captureDevicePointConverted(fromLayerPoint: pt)
            try? dev.lockForConfiguration()
            if dev.isFocusPointOfInterestSupported {
                dev.focusPointOfInterest = devicePt
                dev.focusMode = .autoFocus
            }
            if dev.isExposurePointOfInterestSupported {
                dev.exposurePointOfInterest = devicePt
                dev.exposureMode = .autoExpose
            }
            dev.unlockForConfiguration()
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !didEmit,
                  let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  let str = obj.stringValue, !str.isEmpty else { return }
            didEmit = true
            session.stopRunning()
            onFound?(str)
        }
    }
}
