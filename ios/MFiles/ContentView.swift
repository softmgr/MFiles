// ContentView.swift
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct ContentView: View {
    @ObservedObject var mgr = TransferManager.shared
    @State private var ipInput = ""
    @State private var codeInput = ""
    @State private var keepScreenOn = false
    @State private var showFilePicker = false
    @State private var showTargetSheet = false
    @State private var pendingUrls: [URL] = []
    @State private var pendingClip: String?
    @State private var selectedTargetIds: Set<String> = []
    @State private var peerToDelete: PeerInfo?

    private enum InputField { case ip, code }
    @FocusState private var focusedField: InputField?

    private var activeConnectedPeers: [PeerInfo] {
        mgr.savedPeers.filter { $0.connected }
    }

    private var isInputsLocked: Bool {
        !activeConnectedPeers.isEmpty
    }

    private func dismissKeyboard() {
        focusedField = nil
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func syncInputsWithConnectionState() {
        if let active = activeConnectedPeers.first {
            ipInput = active.ip
            if !active.pairCode.isEmpty {
                codeInput = active.pairCode
            }
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            // 顶部本机信息 + 保持屏幕常亮复选框
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("本机 IP：\(mgr.getLocalIPAddresses().joined(separator: " / "))")
                        .font(.footnote)
                        .lineLimit(1)
                    Spacer()
                    Toggle("保持屏幕常亮", isOn: $keepScreenOn)
                        .toggleStyle(.switch)
                        .labelsHidden()
                    Text("屏幕常亮")
                        .font(.footnote)
                }
                Text("本机固定配对码：【 \(mgr.identity.pairCode) 】")
                    .font(.headline)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color(.secondarySystemBackground))
            .cornerRadius(8)

            // 连接输入栏（已移除端口框，拓宽 IP 框、配对码框与连接按钮）
            HStack(spacing: 8) {
                TextField("目标 IP 地址", text: $ipInput)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.decimalPad)
                    .focused($focusedField, equals: .ip)
                    .disabled(isInputsLocked)
                    .frame(maxWidth: .infinity)

                TextField("6位配对码", text: $codeInput)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.numberPad)
                    .focused($focusedField, equals: .code)
                    .disabled(isInputsLocked)
                    .frame(width: 104)

                Button("连接") {
                    dismissKeyboard()
                    mgr.connectToPeer(
                        ip: ipInput.trimmingCharacters(in: .whitespaces),
                        port: Constants.DEFAULT_PORT,
                        pairCode: codeInput.trimmingCharacters(in: .whitespaces)
                    )
                }
                .buttonStyle(.borderedProminent)
                .frame(width: 72)
                .disabled(isInputsLocked)
            }

            // 操作按钮栏（左右各占屏幕一半宽度）
            HStack(spacing: 10) {
                Button {
                    dismissKeyboard()
                    showFilePicker = true
                } label: {
                    Text("传送文件")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    dismissKeyboard()
                    let txt = UIPasteboard.general.string ?? ""
                    if txt.isEmpty {
                        mgr.log("当前剪贴板无文本内容")
                    } else {
                        dispatchSend(urls: [], clip: txt)
                    }
                } label: {
                    Text("传送剪贴板")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
            }

            // 进度条（支持中止）
            if mgr.isTransferring {
                VStack(spacing: 4) {
                    Text(mgr.progressLabel).font(.caption).lineLimit(1)
                    ProgressView(value: mgr.progressValue)
                    Button("中止传送", role: .destructive) { mgr.abortTransfer() }
                        .buttonStyle(.bordered)
                }
                .padding(8)
                .background(Color(.secondarySystemBackground))
                .cornerRadius(8)
            }

            // 中下部整体滚动区域：同层局域网设备 + 已配对/在线设备 + 日志框
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    // 1. 同层局域网设备（仅未配对新设备）
                    VStack(alignment: .leading, spacing: 6) {
                        Text("同层局域网设备（点击填入）：")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        VStack(spacing: 6) {
                            if mgr.discoveredDevices.isEmpty {
                                Text("暂无未配对设备（跨路由请直接在上方输入 IP）")
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(10)
                                    .background(Color(.secondarySystemBackground))
                                    .cornerRadius(8)
                            } else {
                                ForEach(mgr.discoveredDevices) { d in
                                    Button {
                                        dismissKeyboard()
                                        guard !isInputsLocked else { return }
                                        ipInput = d.ip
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
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }

                    // 2. 已配对 / 在线设备（最近连接排在首位，支持 [已连接] / [在线] / [离线] 三态）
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
                                    let statusTag = p.connected ? "[已连接]" : (p.onlineInLan ? "[在线]" : "[离线]")
                                    HStack(spacing: 8) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("\(statusTag) \(p.name)")
                                                .font(.footnote)
                                                .lineLimit(1)
                                            Text("(\(p.ip))")
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Button(p.connected ? "断开" : "连接") {
                                            dismissKeyboard()
                                            if p.connected {
                                                mgr.disconnectPeer(p.deviceId)
                                            } else {
                                                let port = p.port > 0 ? p.port : Constants.DEFAULT_PORT
                                                mgr.connectToPeer(ip: p.ip, port: port, pairCode: p.pairCode)
                                            }
                                        }
                                        .buttonStyle(.bordered)

                                        Button("删除", role: .destructive) {
                                            dismissKeyboard()
                                            peerToDelete = p
                                        }
                                        .buttonStyle(.borderless)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .background(Color(.secondarySystemBackground))
                                    .cornerRadius(8)
                                }
                            }
                        }
                    }

                    // 3. 常驻日志框（左右留出空白边距，方便手指上下滑动整个区域）
                    VStack(alignment: .leading, spacing: 6) {
                        Text("运行与接收日志（最新在首行）：")
                            .font(.caption)
                            .foregroundColor(.secondary)

                        VStack(alignment: .leading, spacing: 3) {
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
                        .padding(.horizontal, 14) // 左右收窄留出手指滑动空白区
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .padding(12)
        .contentShape(Rectangle())
        .onTapGesture {
            dismissKeyboard()
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = keepScreenOn
            syncInputsWithConnectionState()
        }
        .onChange(of: keepScreenOn) { newVal in
            UIApplication.shared.isIdleTimerDisabled = newVal
        }
        .onChange(of: mgr.savedPeers) { _ in
            syncInputsWithConnectionState()
        }
        .sheet(isPresented: $showFilePicker) {
            MultiFilePicker { urls in
                dispatchSend(urls: urls, clip: nil)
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
                        Button("取消") { showTargetSheet = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("确认发送") {
                            let ids = Array(selectedTargetIds)
                            showTargetSheet = false
                            guard !ids.isEmpty else { return }
                            if !pendingUrls.isEmpty { mgr.sendFiles(urls: pendingUrls, targetIds: ids) }
                            if let c = pendingClip { mgr.sendClipboard(text: c, targetIds: ids) }
                        }
                    }
                }
            }
        }
        .alert("确认删除配对", isPresented: Binding(
            get: { peerToDelete != nil },
            set: { if !$0 { peerToDelete = nil } }
        )) {
            Button("取消", role: .cancel) {
                peerToDelete = nil
            }
            Button("删除", role: .destructive) {
                if let target = peerToDelete {
                    mgr.forgetPeer(target.deviceId)
                }
                peerToDelete = nil
            }
        } message: {
            Text("确定要删除已配对设备“\(peerToDelete?.name ?? "")”吗？删除后下次连接需要重新输入6位配对码。")
        }
    }

    private func dispatchSend(urls: [URL], clip: String?) {
        let active = mgr.connectedPeers()
        if active.isEmpty {
            mgr.log("当前无已连接设备，请先配对连接")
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
