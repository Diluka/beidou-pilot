#include "stdafx.h"
#include "HpMpAlert.h"
#include "NativeParty.h"
#include "NativePartyEvents.h"
#include "NativeBuffs.h"
#include "NativeChatReply.h"
#include "NativeCombatRewards.h"
#include "NativePetFacts.h"
#include "NativeRemoteAttacks.h"

namespace {
constexpr DWORD kSaveGlobalAddr = 0x0049C8E7;
constexpr DWORD kUIStatusBarPtr = 0x00BEBF9C;
constexpr DWORD kHpAlertOffset = 0x80;
constexpr DWORD kMpAlertOffset = 0x84;
constexpr DWORD kClientSocketPtr = 0x00BE7914;
constexpr DWORD kProcessPacketAddr = 0x004965F1;
constexpr WORD kOpcodeSetHpMpAlert = 0x1000;

struct COutPacket {
    int Loopback;

    union {
        unsigned char* Data;
        void* Unk;
        unsigned short* Header;
    };

    unsigned long Size;
    unsigned int Offset;
    int EncryptedByShanda;
};

struct CInPacket {
    bool Loopback;
    int State;
    void* Data;
    std::uint16_t Size;
    std::uint16_t RawSeq;
    std::uint16_t DataLen;
    unsigned int Offset;
    void* Unk;
};

// V17 receive assembly (0x006EC424) and Decode2 (0x0042470C) operate on
// word-sized receive/declared lengths; the sequence word is not part of Size.
static_assert(offsetof(CInPacket, Size) == 0x0C && offsetof(CInPacket, RawSeq) == 0x0E
                  && offsetof(CInPacket, DataLen) == 0x10 && offsetof(CInPacket, Offset) == 0x14,
              "V17 receive packet layout requires Win32");

using SendPacket_t = void(__fastcall*)(void* pThis, void* edx, COutPacket* packet);
static SendPacket_t g_SendPacket = reinterpret_cast<SendPacket_t>(0x0049637B);

static bool TryReadDword(DWORD address, DWORD& out) {
    __try {
        out = *reinterpret_cast<DWORD*>(address);
        return true;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        out = 0;
        return false;
    }
}

static unsigned char ClampAlert(int value) {
    if (value < 0) return 0;
    if (value > 20) return 20;
    return static_cast<unsigned char>(value);
}

static void SendHpMpAlertFromStatusBar() {
    DWORD statusBar = 0;
    if (!TryReadDword(kUIStatusBarPtr, statusBar) || statusBar == 0) {
        return;
    }
    DWORD hpRaw = 0;
    DWORD mpRaw = 0;
    if (!TryReadDword(statusBar + kHpAlertOffset, hpRaw)) {
        return;
    }
    if (!TryReadDword(statusBar + kMpAlertOffset, mpRaw)) {
        return;
    }
    const unsigned char hpAlert = ClampAlert(static_cast<int>(hpRaw));
    const unsigned char mpAlert = ClampAlert(static_cast<int>(mpRaw));
    DWORD socketPtr = 0;
    if (!TryReadDword(kClientSocketPtr, socketPtr) || socketPtr == 0) {
        return;
    }
    unsigned char payload[4] = {static_cast<unsigned char>(kOpcodeSetHpMpAlert & 0xFF),
                                static_cast<unsigned char>((kOpcodeSetHpMpAlert >> 8) & 0xFF), hpAlert, mpAlert};
    COutPacket packet{};
    packet.Loopback = 0;
    packet.Data = payload;
    packet.Size = sizeof(payload);
    packet.Offset = 0;
    packet.EncryptedByShanda = 0;
    g_SendPacket(reinterpret_cast<void*>(socketPtr), nullptr, &packet);
}

static void ApplyHpMpAlertToStatusBar(unsigned char hpAlert, unsigned char mpAlert) {
    DWORD statusBar = 0;
    if (!TryReadDword(kUIStatusBarPtr, statusBar) || statusBar == 0) {
        return;
    }
    Memory::WriteInt(statusBar + kHpAlertOffset, hpAlert);
    Memory::WriteInt(statusBar + kMpAlertOffset, mpAlert);
}

static void HandleHpMpAlertPacket(CInPacket* packet) {
    if (packet == nullptr) {
        return;
    }
    __try {
        if (packet->Data == nullptr || packet->Size < 8) {
            return;
        }
        const unsigned char* data = reinterpret_cast<const unsigned char*>(packet->Data);
        const unsigned short opcode = *reinterpret_cast<const unsigned short*>(data + 4);
        if (opcode != kOpcodeSetHpMpAlert) {
            return;
        }
        // First two bytes are HP/MP alert thresholds; append more settings after if needed.
        const unsigned char hpAlert = ClampAlert(static_cast<int>(data[6]));
        const unsigned char mpAlert = ClampAlert(static_cast<int>(data[7]));
        ApplyHpMpAlertToStatusBar(hpAlert, mpAlert);
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return;
    }
}

using SaveGlobal_t = void(__fastcall*)(void* pThis, void* edx);
static SaveGlobal_t s_SaveGlobal = reinterpret_cast<SaveGlobal_t>(kSaveGlobalAddr);

static void __fastcall SaveGlobal_Hook(void* pThis, void* edx) {
    s_SaveGlobal(pThis, edx);
    SendHpMpAlertFromStatusBar();
}

using ProcessPacket_t = void(__fastcall*)(void* pThis, void* edx, CInPacket* packet);
static ProcessPacket_t s_ProcessPacket = reinterpret_cast<ProcessPacket_t>(kProcessPacketAddr);
static bool s_ReceiveHookInstalled = false;

static void __fastcall ProcessPacket_Hook(void* pThis, void* edx, CInPacket* packet) {
    HandleHpMpAlertPacket(packet);
    // Read-only chat observation; the packet still reaches the original handler
    // unchanged so field chat behavior keeps working.
    BeiDouBridge::NativeChatReply::OnPacket(packet);
    __try {
        if (packet && !packet->Loopback && packet->Data && packet->DataLen >= 2
            && packet->Size >= 4u + packet->DataLen) {
            const auto* data = static_cast<const unsigned char*>(packet->Data) + 4;
            const auto size = packet->DataLen;
            BeiDouBridge::NativeParty::OnPacket(data, size);
            BeiDouBridge::NativePartyEvents::OnPacket(data, size);
            BeiDouBridge::NativeBuffs::OnPacket(data, size);
            if (const auto exp = BeiDouBridge::NativeCombatRewards::Parse(data, size))
                BeiDouBridge::NativeCombatRewards::Record(exp);
            BeiDouBridge::NativeRemoteAttacks::OnPacket(data, size);
            BeiDouBridge::NativePetFacts::Observe(data, size, GetTickCount64());
        }
    } __except (EXCEPTION_EXECUTE_HANDLER) {
    }
    s_ProcessPacket(pThis, edx, packet);
}
} // namespace

void HookSaveGlobal(bool enable) {
    Memory::SetHook(enable, reinterpret_cast<void**>(&s_SaveGlobal), SaveGlobal_Hook);
}

void HookHpMpAlertRecv(bool enable) {
    if (Memory::SetHook(enable, reinterpret_cast<void**>(&s_ProcessPacket), ProcessPacket_Hook))
        s_ReceiveHookInstalled = enable;
}

bool BeiDouBridge::NativeRemoteAttacks::ReceiveHookInstalled() {
    return s_ReceiveHookInstalled;
}
