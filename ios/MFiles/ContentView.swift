// ContentView.swift
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct ContentView: View {
    @ObservedObject var mgr = TransferManager.shared
    @State private var ipInput = ""
    @State private var portInput = String(Constants.DEFAULT_PORT)
    @State private var codeInput = ""
    @State private var showFilePicker = false
    @State private var showTargetSheet = false
    @State private var pendingUrls: [URL] = []
    @State private var pendingClip: String?
    @State private var selectedTargetIds: Set<String> = []

    private enum InputField { case ip, port, code }
    @FocusState private var focusedField: InputField?

    private var activeConnectedPeers: [PeerInfo] {
        mgr.savedPeers.filter { $0.connected }
    }

    private var isInputsLocked: Bool {
        !activeConnectedPeers.isEmpty
    }

    private var visibleDiscoveredDevices: [DiscoveredDevice] {
        let connIds = Set(activeConnectedPeers.map { $0.deviceId })
        return mgr.discoveredDevices.filter { !connIds.contains($0.deviceId) }
    }

    private func dismissKeyboard() {
        focusedField = nil
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func syncInputsWithConnectionState() {
        if let active = activeConnectedPeers.first {
            ipInput = active.ip
            portInput = String(active.port)
            if !active.pairCode.isEmpty {
                codeInput = active.pairCode
            }
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            // 顶部本机信息（端口使用 String(...) 避免千分位逗号）
            VStack(alignment: .leading, spacing: 4) {
                Text("本机 IP：\(mgr.getLocalIPAddresses().joined(separator: " / "))")
                    .font(.footnote)
                Text("本机固定配对码：【 \(mgr.identity.pairCode) 】  端口：\(String(Constants.DEFAULT_PORT))")
                    .font(.headline)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color(.secondarySystemBackground))
            .cornerRadius(8)

            // 连接输入栏（收窄 IP 框，加宽配对码框；连接后自动填充并锁定）
            HStack(spacing: 6) {
                TextField("目标 IP", text: $ipInput)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.decimalPad)
                    .focused($focusedField, equals: .ip)
                    .disabled(isInputsLocked)
                    .frame(minWidth: 105, maxWidth: 132)
                TextField("端口", text: $portInput)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.numberPad)
                    .focused($focusedField, equals: .port)
                    .disabled(isInputsLocked)
                    .frame(width: 58)
                TextField("6位配对码", text: $codeInput)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.numberPad)
                    .focused($focusedField, equals: .code)
                    .disabled(isInputsLocked)
                    .frame(width: 96)
                Button("连接") {
                    dismissKeyboard()
                    let port = UInt16(portInput) ?? Constants.DEFAULT_PORT
                    mgr.connectToPeer(
                        ip: ipInput.trimmingCharacters(in: .whitespaces),
                        port: port,
                        pairCode: codeInput.trimmingCharacters(in: .whitespaces)
                    )
                }
                .buttonStyle(.borderedProminent)
                .disabled(isInputsLocked)
            }

            // 操作按钮栏
            HStack(spacing: 10) {
                Button("传送文件") {
                    dismissKeyboard()
                    showFilePicker = true
                }
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity)

                Button("传送剪贴板") {
                    dismissKeyboard()
                    let txt = UIPasteboard.general.string ?? ""
                    if txt.isEmpty {
                        mgr.log("当前剪贴板无文本内容")
                    } else {
                        dispatchSend(urls: [], clip: txt)
                    }
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity)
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

            // 设备列表（局域网发现 + 已配对/在线设备）
            List {
                Section("同层局域网设备（点击填入）") {
                    if visibleDiscoveredDevices.isEmpty {
                        Text("暂无未连接设备（跨路由请直接在上方输入 IP）")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(visibleDiscoveredDevices) { d in
                            Button("\(d.name) (\(d.ip):\(String(d.port)))") {
                                dismissKeyboard()
                                guard !isInputsLocked else { return }
                                ipInput = d.ip
                                portInput = String(d.port)
                                if let saved = mgr.savedPeers.first(where: { $0.deviceId == d.deviceId }), !saved.pairCode.isEmpty {
                                    codeInput = saved.pairCode
                                }
                            }
                        }
                    }
                }

                Section("已配对 / 在线设备") {
                    if mgr.savedPeers.isEmpty {
                        Text("暂无已配对设备")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(mgr.savedPeers) { p in
                            HStack {
                                Text("\(p.connected ? "[已连接]" : "[离线]") \(p.name) (\(p.ip))")
                                    .font(.footnote)
                                Spacer()
                                Button(p.connected ? "断开" : "连接") {
                                    dismissKeyboard()
                                    if p.connected {
                                        mgr.disconnectPeer(p.deviceId)
                                    } else {
                                        mgr.connectToPeer(ip: p.ip, port: p.port, pairCode: p.pairCode)
                                    }
                                }
                                .buttonStyle(.bordered)

                                Button("删除", role: .destructive) {
                                    dismissKeyboard()
                                    mgr.forgetPeer(p.deviceId)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .frame(minHeight: 190, maxHeight: 270)

            // 常驻日志框（最新日志始终在第 1 行）
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(mgr.logs.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(8)
            }
            .frame(minHeight: 110)
            .background(Color(.systemGray6))
            .cornerRadius(8)
        }
        .padding(12)
        .contentShape(Rectangle())
        .onTapGesture {
            dismissKeyboard()
        }
        .onAppear {
            syncInputsWithConnectionState()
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
