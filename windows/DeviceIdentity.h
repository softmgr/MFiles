// DeviceIdentity.h
#pragma once
#include <string>

struct LocalIdentity {
    std::string deviceId;   // 16位固定硬件哈希ID
    std::string pairCode;   // 6位固定数字配对码
    std::string deviceName; // 计算机名
};

LocalIdentity GetLocalDeviceIdentity();
