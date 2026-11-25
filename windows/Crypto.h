// Crypto.h
#pragma once
#include <cstdint>
#include <string>
#include <vector>

class CryptoEngine {
public:
    static CryptoEngine& Instance();
    bool Init(const std::string& psk);
    bool Encrypt(const std::vector<uint8_t>& plaintext, std::vector<uint8_t>& outNonceAndCipherWithTag);
    bool Decrypt(const uint8_t* nonceAndCipherWithTag, size_t totalLen, std::vector<uint8_t>& outPlaintext);
    static std::vector<uint8_t> Sha256(const void* data, size_t len);

private:
    CryptoEngine() = default;
    ~CryptoEngine();
    void* hAesAlg_ = nullptr;
    std::vector<uint8_t> key_;
};
