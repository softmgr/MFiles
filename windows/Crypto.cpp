// Crypto.cpp
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <bcrypt.h>
#include "Crypto.h"

#pragma comment(lib, "bcrypt.lib")

CryptoEngine& CryptoEngine::Instance() {
    static CryptoEngine inst;
    return inst;
}

CryptoEngine::~CryptoEngine() {
    if (hAesAlg_) {
        BCryptCloseAlgorithmProvider(static_cast<BCRYPT_ALG_HANDLE>(hAesAlg_), 0);
        hAesAlg_ = nullptr;
    }
}

std::vector<uint8_t> CryptoEngine::Sha256(const void* data, size_t len) {
    std::vector<uint8_t> hash(32, 0);
    BCRYPT_ALG_HANDLE hAlg = nullptr;
    BCRYPT_HASH_HANDLE hHash = nullptr;
    if (BCryptOpenAlgorithmProvider(&hAlg, BCRYPT_SHA256_ALGORITHM, nullptr, 0) == 0) {
        if (BCryptCreateHash(hAlg, &hHash, nullptr, 0, nullptr, 0, 0) == 0) {
            BCryptHashData(hHash, const_cast<PUCHAR>(static_cast<const uint8_t*>(data)), static_cast<ULONG>(len), 0);
            BCryptFinishHash(hHash, hash.data(), 32, 0);
            BCryptDestroyHash(hHash);
        }
        BCryptCloseAlgorithmProvider(hAlg, 0);
    }
    return hash;
}

bool CryptoEngine::Init(const std::string& psk) {
    key_ = Sha256(psk.data(), psk.size());
    BCRYPT_ALG_HANDLE hAlg = nullptr;
    if (BCryptOpenAlgorithmProvider(&hAlg, BCRYPT_AES_ALGORITHM, nullptr, 0) != 0) {
        return false;
    }
    if (BCryptSetProperty(hAlg, BCRYPT_CHAINING_MODE,
        reinterpret_cast<PUCHAR>(const_cast<wchar_t*>(BCRYPT_CHAIN_MODE_GCM)),
        sizeof(BCRYPT_CHAIN_MODE_GCM), 0) != 0) {
        BCryptCloseAlgorithmProvider(hAlg, 0);
        return false;
    }
    hAesAlg_ = hAlg;
    return true;
}

bool CryptoEngine::Encrypt(const std::vector<uint8_t>& plaintext, std::vector<uint8_t>& outData) {
    if (!hAesAlg_ || plaintext.empty()) return false;
    uint8_t nonce[12];
    if (BCryptGenRandom(nullptr, nonce, sizeof(nonce), BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0) {
        return false;
    }
    BCRYPT_KEY_HANDLE hKey = nullptr;
    if (BCryptGenerateSymmetricKey(static_cast<BCRYPT_ALG_HANDLE>(hAesAlg_), &hKey,
        nullptr, 0, key_.data(), static_cast<ULONG>(key_.size()), 0) != 0) {
        return false;
    }

    uint8_t tag[16] = { 0 };
    BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO authInfo;
    BCRYPT_INIT_AUTH_MODE_INFO(authInfo);
    authInfo.pbNonce = nonce;
    authInfo.cbNonce = sizeof(nonce);
    authInfo.pbTag   = tag;
    authInfo.cbTag   = sizeof(tag);

    std::vector<uint8_t> cipher(plaintext.size());
    ULONG cbResult = 0;
    NTSTATUS status = BCryptEncrypt(
        hKey,
        const_cast<PUCHAR>(plaintext.data()), static_cast<ULONG>(plaintext.size()),
        &authInfo, nullptr, 0,
        cipher.data(), static_cast<ULONG>(cipher.size()),
        &cbResult, 0);
    BCryptDestroyKey(hKey);
    if (status != 0) return false;

    outData.clear();
    outData.reserve(12 + cbResult + 16);
    outData.insert(outData.end(), nonce, nonce + 12);
    outData.insert(outData.end(), cipher.begin(), cipher.begin() + cbResult);
    outData.insert(outData.end(), tag, tag + 16);
    return true;
}

bool CryptoEngine::Decrypt(const uint8_t* data, size_t totalLen, std::vector<uint8_t>& outPlaintext) {
    if (!hAesAlg_ || totalLen < 12 + 16 + 1) return false;
    const uint8_t* nonce  = data;
    size_t cipherLen      = totalLen - 12 - 16;
    const uint8_t* cipher = data + 12;
    const uint8_t* tag    = data + 12 + cipherLen;

    BCRYPT_KEY_HANDLE hKey = nullptr;
    if (BCryptGenerateSymmetricKey(static_cast<BCRYPT_ALG_HANDLE>(hAesAlg_), &hKey,
        nullptr, 0, key_.data(), static_cast<ULONG>(key_.size()), 0) != 0) {
        return false;
    }

    BCRYPT_AUTHENTICATED_CIPHER_MODE_INFO authInfo;
    BCRYPT_INIT_AUTH_MODE_INFO(authInfo);
    authInfo.pbNonce = const_cast<PUCHAR>(nonce);
    authInfo.cbNonce = 12;
    authInfo.pbTag   = const_cast<PUCHAR>(tag);
    authInfo.cbTag   = 16;

    outPlaintext.resize(cipherLen);
    ULONG cbResult = 0;
    NTSTATUS status = BCryptDecrypt(
        hKey,
        const_cast<PUCHAR>(cipher), static_cast<ULONG>(cipherLen),
        &authInfo, nullptr, 0,
        outPlaintext.data(), static_cast<ULONG>(outPlaintext.size()),
        &cbResult, 0);
    BCryptDestroyKey(hKey);
    if (status != 0) return false;
    outPlaintext.resize(cbResult);
    return true;
}
