// MFilesApp.swift
import SwiftUI
import UIKit

@main
struct MFilesApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var bgTask: UIBackgroundTaskIdentifier = .invalid

    init() {
        TransferManager.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                if bgTask != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTask)
                    bgTask = .invalid
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    TransferManager.shared.onAppBecameActive()
                }
            } else if phase == .background {
                bgTask = UIApplication.shared.beginBackgroundTask(withName: "MFilesKeepAlive") {
                    if bgTask != .invalid {
                        UIApplication.shared.endBackgroundTask(bgTask)
                        bgTask = .invalid
                    }
                }
            }
        }
    }
}
