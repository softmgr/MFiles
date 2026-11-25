// DeviceIdentity.swift
import Foundation
import Security
import UIKit

struct LocalIdentity {
    let deviceId: String
    let pairCode: String
    let deviceName: String
}

enum DeviceIdentity {
    private static let service = "com.mfiles.transfer.identity"
    private static let account = "device_seed_v1"

    static func get() -> LocalIdentity {
        let seedStr = loadOrCreateSeed()
        let hash = CryptoManager.sha256(Data(seedStr.utf8))
        let deviceId = hash.prefix(8).map { String(format: "%02X", $0) }.joined()
        let num = hash.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
        let pairCode = String(format: "%06u", num % 1_000_000)
        return LocalIdentity(deviceId: deviceId, pairCode: pairCode, deviceName: UIDevice.current.name)
    }

    private static func loadOrCreateSeed() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data,
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        let fresh = "MFiles-iOS-\(UUID().uuidString)"
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            kSecValueData as String: Data(fresh.utf8)
        ]
        SecItemAdd(addQuery as CFDictionary, nil)
        return fresh
    }
}
