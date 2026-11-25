// MFilesApp.swift
import SwiftUI

@main
struct MFilesApp: App {
    @Environment(\.scenePhase) private var scenePhase

    init() {
        TransferManager.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                TransferManager.shared.onAppBecameActive()
            }
        }
    }
}
