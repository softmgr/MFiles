// MFilesApp.swift
import SwiftUI
import UIKit
import UserNotifications

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static let statusNotificationId = "mfiles_running_status"

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .badge, .sound]) { granted, _ in
            if granted {
                Self.postPersistentStatusNotification()
            }
        }
        return true
    }

    static func postPersistentStatusNotification() {
        let pairCode = TransferManager.shared.identity.pairCode
        let port = Constants.DEFAULT_PORT
        let content = UNMutableNotificationContent()
        content.title = "传送门 跨路由传输运行中"
        content.body = "本机固定配对码：\(pairCode) | 端口：\(port)"
        content.sound = nil
        if #available(iOS 15.0, *) {
            content.interruptionLevel = .passive
        }
        let req = UNNotificationRequest(identifier: statusNotificationId, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    // 前台时也允许在通知中心保留该状态通知
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        if #available(iOS 14.0, *) {
            completionHandler([.list])
        } else {
            completionHandler([])
        }
    }

    // 点击通知栏中的“传送门 跨路由传输运行中”时进入 App 并恢复连接
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        DispatchQueue.main.async {
            if UIApplication.shared.applicationState == .active {
                TransferManager.shared.onAppBecameActive()
            }
        }
        completionHandler()
    }

    func applicationWillTerminate(_ application: UIApplication) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.statusNotificationId])
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.statusNotificationId])
    }
}

@main
struct MFilesApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    init() {
        TransferManager.shared.start()
    }

    private func drainSharedExtensionInbox() {
        DispatchQueue.global(qos: .userInitiated).async {
            let count = StorageManager.shared.importPendingSharedBatches { msg in
                TransferManager.shared.log(msg)
            }
            if count > 0 {
                DispatchQueue.main.async {
                    let generator = UIImpactFeedbackGenerator(style: .medium)
                    generator.impactOccurred()
                }
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .onOpenURL { url in
                    if url.scheme?.lowercased() == "mfiles" {
                        drainSharedExtensionInbox()
                    }
                }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                TransferManager.shared.scheduleResumeFromInactive()
                drainSharedExtensionInbox()
            } else if phase == .background {
                TransferManager.shared.onAppEnteredBackground()
            }
        }
    }
}
