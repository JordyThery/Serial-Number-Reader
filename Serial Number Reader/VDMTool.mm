//
// Copyright (C) 2019 osy86. All rights reserved.
// Copyright (C) 2021 The Asahi Linux Contributors
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

#import "VDMTool.h"
#import "AppleHPMLib.h"

#include <IOKit/IOKitLib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <sstream>
#include <string>
#include <vector>

// Portions derived from github.com/AsahiLinux/macvdmtool (Apache-2.0), which
// is based on portions of github.com/osy/ThunderboltPatcher. The VDM payloads
// and ACE2 host-interface command sequences originate there. Reworked to:
//   * send only to the selected device's own USB-C port (found by
//     USBCPort and checked again just before sending), opening no other
//     port: a device the app can't see (a locked iPhone, another Mac on a
//     cable) on another port is never reached;
//   * expose reboot/dfu as a library call returning a status code.

namespace {

struct Failure {
    std::string message;
};

// The command went out, but the device's reply wasn't seen: it may already
// be rebooting (the app then watches for it to come back).
struct ReplyMissed {};

// The device's port changed or vanished between the checks and the send.
struct RecheckFailed {};

// Serialize a trivially-copyable value into a byte stream (little-endian on
// Apple Silicon, matching the controller's expectation).
template <typename T>
void put(std::stringstream &str, const T &value) {
    char data[sizeof(T)];
    memcpy(data, &value, sizeof(T));
    str.write(data, sizeof(T));
}

template <typename T>
void get(std::stringstream &str, T &value) {
    char data[sizeof(T)];
    str.read(data, sizeof(T));
    memcpy(&value, data, sizeof(T));
}

struct HPMPort {
    IOCFPlugInInterface **plugin = nullptr;
    AppleHPMLib **device = nullptr;
    int32_t rid = -1;
    bool inDebugMode = false;

    HPMPort(io_service_t service, int32_t rid) : rid(rid) {
        SInt32 score;
        IOReturn ret = IOCreatePlugInInterfaceForService(
            service, kAppleHPMLibType, kIOCFPlugInInterfaceID, &plugin, &score);
        if (ret != kIOReturnSuccess)
            throw Failure{"IOCreatePlugInInterfaceForService failed."};

        HRESULT res = (*plugin)->QueryInterface(
            plugin, CFUUIDGetUUIDBytes(kAppleHPMLibInterface), (LPVOID *)&device);
        if (res != S_OK)
            throw Failure{"QueryInterface failed."};
    }

    ~HPMPort() {
        if (plugin) {
            // Restore the port only if it was put into debug mode. An error
            // here doesn't change the result (an exception may not leave a
            // destructor: it would end the helper through std::terminate);
            // it's only written to standard error. After a Restart the device
            // may already have dropped off the port, so a failed reset is
            // expected then and must not turn a sent command into a failure.
            // A port that was in debug mode before the helper started is put
            // back too, as upstream macvdmtool does.
            if (inDebugMode) {
                bool reset = false;
                try {
                    reset = command(0, 'DBMa', std::string("\x00", 1)) == 0;
                } catch (...) {
                }
                if (!reset)
                    fprintf(stderr, "The USB-C port couldn’t be taken out of debug mode; unplug and reconnect the device if the port misbehaves.\n");
            }
            IODestroyPlugInInterface(plugin);
        }
    }

    HPMPort(const HPMPort &) = delete;
    HPMPort &operator=(const HPMPort &) = delete;

    std::string readRegister(uint64_t chipAddr, uint8_t dataAddr, int flags = 0) {
        std::string ret;
        ret.resize(64);
        uint64_t rlen = 0;
        IOReturn x = (*device)->Read(device, chipAddr, dataAddr, &ret[0], 64, flags, &rlen);
        if (x != 0)
            throw Failure{"Reading the USB-C port failed."};
        return ret;
    }

    int command(uint64_t chipAddr, uint32_t cmd, std::string args = "") {
        // A failed write would leave stale arguments in the register for the
        // command below: never send the command then.
        if (args.length() && (*device)->Write(device, chipAddr, 9, args.data(), args.length(), 0) != kIOReturnSuccess)
            throw Failure{"Couldn’t write the command to the USB-C port."};
        auto ret = (*device)->Command(device, chipAddr, cmd, 0);
        if (ret)
            return -1;
        auto res = readRegister(chipAddr, 9);
        return res[0] & 0xfu;
    }
};

// Interpret a register read as a NUL-terminated string. The raw buffer is 64
// bytes and may contain no NUL at all — never assume one.
std::string TrimAtNul(std::string value) {
    auto nul = value.find('\0');
    if (nul != std::string::npos)
        value.erase(nul);
    return value;
}

// The Mac's 4-char model code, used as the ACE2 unlock key.
uint32_t GetUnlockKey() {
    CFMutableDictionaryRef matching = IOServiceMatching("IOPlatformExpertDevice");
    if (!matching)
        throw Failure{"IOServiceMatching failed (IOPED)."};
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, matching);
    if (!service)
        throw Failure{"IOServiceGetMatchingService failed (IOPED)."};
    io_name_t deviceName;
    IOReturn r = IORegistryEntryGetName(service, deviceName);
    IOObjectRelease(service);
    if (r != kIOReturnSuccess)
        throw Failure{"IORegistryEntryGetName failed (IOPED)."};
    return (deviceName[0] << 24) | (deviceName[1] << 16) | (deviceName[2] << 8) | deviceName[3];
}

void UnlockAce(HPMPort &inst, int no, uint32_t key) {
    std::stringstream args;
    put(args, key);
    if (inst.command(no, 'LOCK', args.str())) {
        if (inst.command(no, 'Gaid'))
            throw Failure{"Couldn’t unlock the USB-C port."};
        if (inst.command(no, 'LOCK', args.str()))
            throw Failure{"Couldn’t unlock the USB-C port."};
    }
}

void DoVDM(HPMPort &inst, int no, std::vector<uint32_t> vdm) {
    auto rs = inst.readRegister(no, 0x4d);
    uint8_t rxst = rs[0];

    std::stringstream args;
    put(args, (uint8_t)(((3 << 4) | vdm.size())));
    for (uint32_t i : vdm)
        put(args, i);

    if (inst.command(no, 'VDMs', args.str()))
        throw Failure{"Couldn’t send the command to the device."};

    int i;
    for (i = 0; i < 16; i++) {
        rs = inst.readRegister(no, 0x4d);
        if ((uint8_t)rs[0] != rxst)
            break;
    }
    if (i >= 16)
        throw ReplyMissed{};

    uint32_t vdmhdr;
    std::stringstream reply;
    reply.str(rs);
    get(reply, rxst);
    get(reply, vdmhdr);

    if (vdmhdr != (vdm[0] | 0x40))
        throw Failure{"The device rejected the command."};
}

void DoReboot(HPMPort &inst, int no) {
    DoVDM(inst, no, {0x5ac8012, 0x105, 0x80000000});
}

void DoDFU(HPMPort &inst, int no) {
    DoVDM(inst, no, {0x5ac8012, 0x106, 0x80010000});
}

// Whether a device is connected to this port (register 0x3f, bit 0).
bool IsConnected(io_service_t service, int32_t rid) {
    HPMPort inst(service, rid);
    return inst.readRegister(0, 0x3f)[0] & 1;
}

// Put a single port into debug (DBMa) mode and run the action. `recheck`,
// when given, runs just before the command is sent; NO means nothing is sent.
void RunOnPort(io_service_t service, int32_t rid, const std::string &action, uint32_t key,
               BOOL (^recheck)(void) = nil) {
    HPMPort inst(service, rid);
    int no = 0;

    auto status = TrimAtNul(inst.readRegister(no, 0x03));
    if (status != "DBMa") {
        UnlockAce(inst, no, key);
        // From here the port may have entered debug mode even if verification
        // fails below — always restore it on teardown.
        inst.inDebugMode = true;
        if (inst.command(no, 'DBMa', std::string("\x01", 1)))
            throw Failure{"Couldn’t prepare the USB-C port."};
        status = TrimAtNul(inst.readRegister(no, 0x03));
        if (status != "DBMa")
            throw Failure{"Couldn’t prepare the USB-C port."};
    } else {
        inst.inDebugMode = true;
    }

    if (recheck && !recheck())
        throw RecheckFailed{};

    if (action == "reboot")
        DoReboot(inst, no);
    else if (action == "dfu")
        DoDFU(inst, no);
    else
        throw Failure{"Unknown action."};
}

} // namespace

NSString *const VDMToolReplyMissed =
    @"The command was sent, but the device’s reply was missed.";
NSString *const VDMToolPortChanged =
    @"The device’s USB-C port changed before the command was sent, so nothing was sent. Try again.";
NSString *const VDMToolPortNotConnected =
    @"The device’s USB-C port reports no connection, so nothing was sent. Reconnect the cable and try again.";

@implementation VDMTool

+ (int32_t)runWithAction:(NSString *)action
    onControllerWithEntryID:(uint64_t)entryID
                    recheck:(BOOL (^)(void))recheck {
    std::string act = action.UTF8String;
    if (act != "reboot" && act != "dfu") {
        fprintf(stderr, "Unknown action: %s\n", act.c_str());
        return 1;
    }

    try {
        uint32_t key = GetUnlockKey();

        // Only this one port controller: no other port is opened.
        io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(entryID));
        if (!service || !IOObjectConformsTo(service, "AppleHPM")) {
            if (service) IOObjectRelease(service);
            fprintf(stderr, "%s\n", VDMToolPortChanged.UTF8String);
            return 5;
        }
        int32_t rid = -1;
        CFNumberRef data = (CFNumberRef)IORegistryEntryCreateCFProperty(service, CFSTR("RID"), kCFAllocatorDefault, 0);
        if (data) {
            CFNumberGetValue(data, kCFNumberSInt32Type, &rid);
            CFRelease(data);
        }

        // The last check on that port: the controller itself reports a connection.
        // A port controller that can't be opened or read is a different
        // problem from "no connection": its own message is the last line
        // (the app shows that one) and the exit code is 3, as for the other
        // port failures. Exit 2 only when the register was read and says so.
        bool connected = false;
        try {
            connected = IsConnected(service, rid);
        } catch (const Failure &f) {
            IOObjectRelease(service);
            fprintf(stderr, "%s\n", f.message.c_str());
            return 3;
        }
        if (!connected) {
            IOObjectRelease(service);
            fprintf(stderr, "%s\n", VDMToolPortNotConnected.UTF8String);
            return 2;
        }

        int32_t code = 0;
        try {
            RunOnPort(service, rid, act, key, recheck);
            printf("Sent '%s' on port RID %d\n", act.c_str(), rid);
        } catch (const ReplyMissed &) {
            fprintf(stderr, "%s\n", VDMToolReplyMissed.UTF8String);
            code = 6;
        } catch (const RecheckFailed &) {
            fprintf(stderr, "%s\n", VDMToolPortChanged.UTF8String);
            code = 5;
        } catch (const Failure &f) {
            fprintf(stderr, "%s\n", f.message.c_str());
            code = 3;
        }
        IOObjectRelease(service);
        return code;
    } catch (const Failure &f) {
        fprintf(stderr, "%s\n", f.message.c_str());
        return 1;
    } catch (...) {
        fprintf(stderr, "Something unexpected went wrong.\n");
        return 1;
    }
}

@end
