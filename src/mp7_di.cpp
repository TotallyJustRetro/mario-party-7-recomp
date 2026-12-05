// MP7's native DVD driver talks directly to the GameCube DVD Interface (DI).
// gcrecomp has ISO-backed file APIs, but the pinned runtime does not yet model
// DI command execution. This small device bridge supplies the register/DMA and
// interrupt lifecycle needed by the game's own __DVDInterruptHandler.

#include "mp7_di.h"

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <vector>

#include "gcrecomp/interrupts.h"
#include "gcrecomp/runtime.h"
#include "gcrecomp/threads.h"

namespace gcrecomp {
namespace {

constexpr uint32_t kDiBase = 0xCC006000;
constexpr uint32_t kDiEnd = 0xCC006028;
constexpr uint32_t kDisr = kDiBase + 0x00;
constexpr uint32_t kDicvr = kDiBase + 0x04;
constexpr uint32_t kDicmdbuf0 = kDiBase + 0x08;
constexpr uint32_t kDimar = kDiBase + 0x14;
constexpr uint32_t kDilength = kDiBase + 0x18;
constexpr uint32_t kDicr = kDiBase + 0x1C;
constexpr uint32_t kDiimmbuf = kDiBase + 0x20;
constexpr uint32_t kDicfg = kDiBase + 0x24;

constexpr uint32_t kPiCause = 0xCC003000;
constexpr uint32_t kPiMask = 0xCC003004;
constexpr uint32_t kPiCauseDi = 1u << 2;
constexpr int kOsIntrDi = 0x15;

constexpr uint32_t kDisrBreak = 1u << 0;
constexpr uint32_t kDisrDeintMask = 1u << 1;
constexpr uint32_t kDisrDeint = 1u << 2;
constexpr uint32_t kDisrTcintMask = 1u << 3;
constexpr uint32_t kDisrTcint = 1u << 4;
constexpr uint32_t kDisrBrkintMask = 1u << 5;
constexpr uint32_t kDisrBrkint = 1u << 6;
constexpr uint32_t kDisrMasks = kDisrDeintMask | kDisrTcintMask | kDisrBrkintMask;
constexpr uint32_t kDisrFlags = kDisrDeint | kDisrTcint | kDisrBrkint;

constexpr uint32_t kDicvrCvr = 1u << 0;
constexpr uint32_t kDicvrCvrintMask = 1u << 1;
constexpr uint32_t kDicvrCvrint = 1u << 2;

constexpr uint32_t kDicrTstart = 1u << 0;
constexpr uint32_t kDicrDma = 1u << 1;
constexpr uint32_t kDicrRw = 1u << 2;

constexpr uint32_t kDriveErrorNone = 0;
constexpr uint32_t kDriveErrorInvalidCommand = 0x52000;
constexpr uint32_t kDriveErrorRead = 0x31100;
constexpr uint32_t kDiscIdLength = 0x20;

struct DeviceState {
    uint32_t disr = 0;
    uint32_t dicvr_mask_and_flags = 0;
    std::array<uint32_t, 3> command{};
    uint32_t dimar = 0;
    uint32_t dilength = 0;
    uint32_t dicr = 0;
    uint32_t diimmbuf = 0;
    uint32_t dicfg = 1; // boot-ROM descrambler disabled
    uint32_t drive_error = kDriveErrorNone;
    uint8_t drive_state = 6; // DiscIdNotRead while a disc is present
    bool disc_id_read = false;
};

DeviceState& device() {
    static DeviceState state;
    return state;
}

bool trace_enabled() {
    static const bool enabled = [] {
        const char* value = std::getenv("MP7_DI_TRACE");
        return value && *value && value[0] != '0';
    }();
    return enabled;
}

uint32_t read_be32(const uint8_t* p) {
    return (uint32_t(p[0]) << 24) | (uint32_t(p[1]) << 16) |
           (uint32_t(p[2]) << 8) | uint32_t(p[3]);
}

void write_be32(uint8_t* p, uint32_t value) {
    p[0] = uint8_t(value >> 24);
    p[1] = uint8_t(value >> 16);
    p[2] = uint8_t(value >> 8);
    p[3] = uint8_t(value);
}

uint32_t di_interrupt_status(const DeviceState& d) {
    return ((d.disr & kDisrDeint) && (d.disr & kDisrDeintMask)) ||
           ((d.disr & kDisrTcint) && (d.disr & kDisrTcintMask)) ||
           ((d.disr & kDisrBrkint) && (d.disr & kDisrBrkintMask)) ||
           ((d.dicvr_mask_and_flags & kDicvrCvrint) &&
            (d.dicvr_mask_and_flags & kDicvrCvrintMask));
}

void update_pi_cause(Memory* mem) {
    if (!mem) return;
    uint8_t* cause = mem->hw_regs + (kPiCause - Memory::HW_REG_BASE);
    uint32_t value = read_be32(cause);
    if (di_interrupt_status(device())) value |= kPiCauseDi;
    else value &= ~kPiCauseDi;
    write_be32(cause, value);
}

void set_error(DeviceState& d, uint32_t error) {
    d.drive_error = error;
}

void complete_command(Memory* mem, bool success, uint32_t transferred, uint32_t error) {
    DeviceState& d = device();
    d.dicr &= ~kDicrTstart;
    if (success) {
        d.dimar += transferred;
        d.dilength = transferred > d.dilength ? 0 : d.dilength - transferred;
        d.disr |= kDisrTcint;
        set_error(d, kDriveErrorNone);
    } else {
        d.disr |= kDisrDeint;
        set_error(d, error ? error : kDriveErrorRead);
    }
    update_pi_cause(mem);
}

bool transfer_disc_bytes(Memory* mem, uint32_t disc_offset, uint32_t length) {
    if (!mem || !length || !is_disc_mounted()) return false;

    std::vector<uint8_t> bytes(length);
    const size_t got = disc_read(disc_offset, bytes.data(), bytes.size());
    if (got != bytes.size()) {
        if (trace_enabled()) {
            std::fprintf(stderr,
                         "[DI] short disc read offset=%08X requested=%08X received=%zX\n",
                         disc_offset, length, got);
            std::fflush(stderr);
        }
        return false;
    }

    // DIMAR is a physical address. Use the cached MEM1 alias so Memory::write8
    // takes its normal tracked-RAM path and advances the runtime's page stamps.
    const uint64_t physical_end = uint64_t(device().dimar) + length;
    if (physical_end > mem->ram_size) return false;
    const uint32_t cached_destination = Memory::MAIN_RAM_BASE + device().dimar;
    for (uint32_t i = 0; i < length; ++i) mem->write8(cached_destination + i, bytes[i]);
    return true;
}

void execute_command(Memory* mem) {
    DeviceState& d = device();
    const uint32_t command0 = d.command[0];
    const uint8_t opcode = uint8_t(command0 >> 24);
    const uint8_t subcommand = uint8_t(command0);
    const bool dma = (d.dicr & kDicrDma) != 0;
    const bool write_to_disc = (d.dicr & kDicrRw) != 0;
    uint32_t transferred = 0;
    bool success = false;
    uint32_t error = kDriveErrorInvalidCommand;

    static unsigned trace_count = 0;
    if (trace_enabled() && trace_count++ < 128) {
        std::fprintf(stderr,
                     "[DI] start op=%02X sub=%02X cmd1=%08X cmd2=%08X mar=%08X len=%08X ctrl=%X\n",
                     opcode, subcommand, d.command[1], d.command[2], d.dimar, d.dilength, d.dicr);
        std::fflush(stderr);
    }

    if (write_to_disc) {
        complete_command(mem, false, 0, kDriveErrorInvalidCommand);
        return;
    }

    switch (opcode) {
    case 0xA8: // DVDLowRead: sector read or disc-ID read
        if (!dma) break;
        if (subcommand == 0x40) {
            // The drive's Read Disc ID command always reads the first 32 bytes.
            transferred = std::min(kDiscIdLength, d.dilength);
            success = transferred == kDiscIdLength &&
                      transfer_disc_bytes(mem, 0, transferred);
            if (success) {
                d.disc_id_read = true;
                d.drive_state = 1; // ReadyNoReadsMade
            }
        } else if (subcommand == 0x00) {
            const uint32_t source_length = d.command[2];
            transferred = std::min(source_length, d.dilength);
            success = transferred != 0 &&
                      transfer_disc_bytes(mem, d.command[1] << 2, transferred);
            if (success) d.drive_state = 0; // Ready
        }
        break;

    case 0x12: { // DVDLowInquiry
        if (dma && d.dilength >= 12) {
            // Dolphin's DI implementation supplies the three inquiry words
            // below, then completes the entire requested DMA length. MP7 asks
            // for 0x20 bytes; reporting only the 12 payload bytes leaves
            // DILENGTH nonzero and the guest's DVD state machine waiting.
            constexpr std::array<uint8_t, 12> inquiry{
                0x00, 0x00, 0x00, 0x02, 0x20, 0x06, 0x05, 0x26,
                0x41, 0x00, 0x00, 0x00
            };
            const uint32_t cached_destination = Memory::MAIN_RAM_BASE + d.dimar;
            for (uint32_t i = 0; i < inquiry.size(); ++i)
                mem->write8(cached_destination + i, inquiry[i]);

            // The remaining bytes in the inquiry DMA buffer are not part of
            // the defined 12-byte payload, but the device transfer itself
            // completes the full programmed DILENGTH.
            transferred = d.dilength;
            success = true;
        }
        break;
    }

    case 0xE0: { // DVDLowRequestError (immediate-data result)
        const uint32_t drive_state = is_disc_mounted() ? d.drive_state : 2u;
        d.diimmbuf = (drive_state << 24) | d.drive_error;
        d.drive_error = kDriveErrorNone;
        success = true;
        break;
    }

    case 0xAB: // DVDLowSeek
    case 0xE3: // DVDLowStopMotor
    case 0xE4: // DVDLowAudioBufferConfig
        success = true;
        break;

    default:
        break;
    }

    complete_command(mem, success, transferred, error);
    if (trace_enabled() && trace_count <= 128) {
        std::fprintf(stderr, "[DI] done op=%02X success=%d transferred=%08X disr=%08X\n",
                     opcode, success ? 1 : 0, transferred, d.disr);
        std::fflush(stderr);
    }
}

uint32_t read_register(Memory* mem, uint32_t reg) {
    DeviceState& d = device();
    switch (reg) {
    case kDisr:
        return d.disr;
    case kDicvr: {
        const uint32_t cvr = is_disc_mounted() ? 0 : kDicvrCvr;
        return cvr | d.dicvr_mask_and_flags;
    }
    case kDicmdbuf0:
        return d.command[0];
    case kDicmdbuf0 + 4:
        return d.command[1];
    case kDicmdbuf0 + 8:
        return d.command[2];
    case kDimar:
        return d.dimar;
    case kDilength:
        return d.dilength;
    case kDicr:
        return d.dicr;
    case kDiimmbuf:
        return d.diimmbuf;
    case kDicfg:
        return d.dicfg;
    default: {
        const uint8_t* p = mem->hw_regs + (reg - Memory::HW_REG_BASE);
        return read_be32(p);
    }
    }
}

void write_register(Memory* mem, uint32_t reg, uint32_t value) {
    DeviceState& d = device();
    switch (reg) {
    case kDisr: {
        uint32_t flags = d.disr & kDisrFlags;
        if (value & kDisrDeint) flags &= ~kDisrDeint;
        if (value & kDisrTcint) flags &= ~kDisrTcint;
        if (value & kDisrBrkint) flags &= ~kDisrBrkint;
        d.disr = (value & kDisrMasks) | flags;
        if (value & kDisrBreak) {
            d.dicr &= ~kDicrTstart;
            d.disr |= kDisrBrkint;
        }
        break;
    }
    case kDicvr: {
        const uint32_t old_flags = d.dicvr_mask_and_flags & kDicvrCvrint;
        const uint32_t flags = (value & kDicvrCvrint) ? 0 : old_flags;
        d.dicvr_mask_and_flags = (value & kDicvrCvrintMask) | flags;
        break;
    }
    case kDicmdbuf0:
        d.command[0] = value;
        break;
    case kDicmdbuf0 + 4:
        d.command[1] = value;
        break;
    case kDicmdbuf0 + 8:
        d.command[2] = value;
        break;
    case kDimar:
        d.dimar = value & 0x03FFFFE0u;
        break;
    case kDilength:
        d.dilength = value & ~0x1Fu;
        break;
    case kDicr:
        d.dicr = value & 0x7u;
        if (d.dicr & kDicrTstart) execute_command(mem);
        break;
    case kDiimmbuf:
        d.diimmbuf = value;
        break;
    case kDicfg:
        // Read-only on retail hardware.
        break;
    default:
        break;
    }
    update_pi_cause(mem);
}

} // namespace

bool mp7_di_is_register(uint32_t address) {
    return address >= kDiBase && address < kDiEnd;
}

uint32_t mp7_di_read(Memory* mem, uint32_t address, uint32_t size) {
    if (!mem || !mp7_di_is_register(address) || (size != 1 && size != 2 && size != 4))
        return 0;

    const uint32_t first_reg = address & ~3u;
    const uint32_t first_value = read_register(mem, first_reg);
    const uint32_t lane = address & 3u;
    if (lane + size <= 4) {
        const uint32_t value = first_value >> ((4u - lane - size) * 8u);
        if (size == 1) return value & 0xFFu;
        if (size == 2) return value & 0xFFFFu;
        return value;
    }

    // The DI register block is 32-bit aligned; retain defined behavior for an
    // unusual access that straddles adjacent register words.
    uint32_t value = 0;
    for (uint32_t i = 0; i < size; ++i) {
        const uint32_t a = address + i;
        const uint32_t word = read_register(mem, a & ~3u);
        value = (value << 8) | ((word >> ((3u - (a & 3u)) * 8u)) & 0xFFu);
    }
    return value;
}

void mp7_di_write(Memory* mem, uint32_t address, uint32_t value, uint32_t size) {
    if (!mem || !mp7_di_is_register(address) || (size != 1 && size != 2 && size != 4))
        return;

    const uint32_t reg = address & ~3u;
    const uint32_t lane = address & 3u;
    if (lane + size <= 4) {
        const uint32_t shift = (4u - lane - size) * 8u;
        const uint32_t mask = size == 4 ? 0xFFFFFFFFu :
                              (size == 2 ? 0xFFFFu : 0xFFu) << shift;
        const uint32_t old = read_register(mem, reg);
        write_register(mem, reg, (old & ~mask) | ((value << shift) & mask));
        return;
    }

    for (uint32_t i = 0; i < size; ++i) {
        const uint32_t a = address + i;
        const uint32_t r = a & ~3u;
        const uint32_t shift = (3u - (a & 3u)) * 8u;
        const uint32_t old = read_register(mem, r);
        const uint32_t byte = (value >> ((size - 1u - i) * 8u)) & 0xFFu;
        write_register(mem, r, (old & ~(0xFFu << shift)) | (byte << shift));
    }
}

void mp7_di_poll(PPCContext*, Memory* mem) {
    // The scheduler owns the currently running PPCContext. In particular,
    // guest-created threads do not necessarily execute through the global
    // g_ctx used by the main recompiled entry point.
    if (!mem || !sched::interrupts_enabled()) return;

    update_pi_cause(mem);
    if (!di_interrupt_status(device())) return;

    const uint8_t* pi_mask = mem->hw_regs + (kPiMask - Memory::HW_REG_BASE);
    if ((read_be32(pi_mask) & kPiCauseDi) == 0) return;

    const uint32_t handler = g_interrupts.handlers[kOsIntrDi];
    if (!handler) return;

    // Reuse the scheduler's real interrupt entry: separate context, interrupt
    // stack gap, masked interrupts, and no thread switch until the handler exits.
    sched::dispatch_interrupt(kOsIntrDi, handler, mem);
    update_pi_cause(mem);
}

} // namespace gcrecomp
