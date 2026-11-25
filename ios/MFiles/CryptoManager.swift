// CryptoManager.swift
import Foundation
import CryptoKit

enum CryptoManager {
    private static let key: SymmetricKey = {
        let digest = SHA256.hash(data: Data(Constants.PSK_SECRET.utf8))
        return SymmetricKey(data: digest)
    }()

    static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    static func encrypt(_ plain: Data) -> Data? {
        do {
            let nonce = AES.GCM.Nonce()
            let sealed = try AES.GCM.seal(plain, using: key, nonce: nonce)
            var out = Data()
            out.append(contentsOf: nonce)
            out.append(sealed.ciphertext)
            out.append(sealed.tag)
            return out
        } catch {
            return nil
        }
    }

    static func decrypt(_ blob: Data) -> Data? {
        guard blob.count >= 29 else { return nil }
        do {
            let nonceData = blob.prefix(12)
            let tagData = blob.suffix(16)
            let cipherData = blob.dropFirst(12).dropLast(16)
            let nonce = try AES.GCM.Nonce(data: nonceData)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: cipherData, tag: tagData)
            return try AES.GCM.open(box, using: key)
        } catch {
            return nil
        }
    }
}
