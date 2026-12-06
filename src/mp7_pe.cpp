// MP7 Pixel Engine interrupt bridge.
//
// The GP parser consumes GX commands on the host side. BP 0x45 (Draw Done)
// and BP 0x47/0x48 (draw-sync token) therefore need to latch the corresponding
// PE event in guest-visible registers. The guest's own PE handlers are then
// delivered at a safe point on the currently running guest thread.

#include "mp7_pe.h"

#include <cstdio>
#include <cstdlib>
#include <cstdint>

#include "gcrecomp/interrupts.h"
#include "gcrecomp/runtime.h"
#include "gcrecomp/threads.h"

namespace gcrecomp {
namespace {

constexpr uint32_t kPeControl = 0xCC00100A;
constexpr uint32_t kPiCause = 0xCC003000;
constexpr uint32_t kPiMask = 0xCC003004;

constexpr uint32_t kOsIntrPeToken = 0x12;
constexpr uint32_t kOsIntrPeFinish = 0x13;

constexpr uint16_t kPeTokenEnable = 1u << 0;
constexpr uint16_t kPeFinishEnable = 1u << 1;
constexpr uint16_t kPeTokenStatus = 1u << 2;
constexpr uint16_t kPeFinishStatus = 1u << 3;
constexpr uint16_t kPeStatusMask = kPeTokenStatus | kPeFinishStatus;

constexpr uint32_t kPiCausePeToken = 1u << 9;
constexpr uint32_t kPiCausePeFinish = 1u << 10;

uint16_t read_be16(const uint8_t* p) {
    return uint16_t((uint16_t(p[0]) << 8) | p[1]);
}

uint32_t read_be32(const uint8_t* p) {
    return (uint32_t(p[0]) << 24) | (uint32_t(p[1]) << 16) |
           (uint32_t(p[2]) << 8) | uint32_t(p[3]);
}

void write_be16(uint8_t* p, uint16_t value) {
    p[0] = uint8_t(value >> 8);
    p[1] = uint8_t(value);
}

void write_be32(uint8_t* p, uint32_t value) {
    p[0] = uint8_t(value >> 24);
    p[1] = uint8_t(value >> 16);
    p[2] = uint8_t(value >> 8);
    p[3] = uint8_t(value);
}

bool trace_enabled() {
    static const bool enabled = [] {
        const char* value = std::getenv("MP7_PE_TRACE");
        return value && *value && value[0] != '0';
    }();
    return enabled;
}

uint16_t pe_control(Memory* mem) {
    return read_be16(mem->hw_regs + (kPeControl - Memory::HW_REG_BASE));
}

uint32_t pi_value(Memory* mem, uint32_t address) {
    return read_be32(mem->hw_regs + (address - Memory::HW_REG_BASE));
}

void set_pi_cause(Memory* mem, uint32_t bits) {
    uint8_t* p = mem->hw_regs + (kPiCause - Memory::HW_REG_BASE);
    write_be32(p, read_be32(p) | bits);
}

void clear_pi_cause(Memory* mem, uint32_t bits) {
    uint8_t* p = mem->hw_regs + (kPiCause - Memory::HW_REG_BASE);
    write_be32(p, read_be32(p) & ~bits);
}

bool interrupt_ready(Memory* mem, uint32_t interrupt_id,
                     uint16_t control, uint32_t cause, uint32_t mask) {
    if (interrupt_id == kOsIntrPeToken) {
        return (control & (kPeTokenEnable | kPeTokenStatus)) ==
                   (kPeTokenEnable | kPeTokenStatus) &&
               (cause & kPiCausePeToken) && (mask & kPiCausePeToken);
    }
    if (interrupt_id == kOsIntrPeFinish) {
        return (control & (kPeFinishEnable | kPeFinishStatus)) ==
                   (kPeFinishEnable | kPeFinishStatus) &&
               (cause & kPiCausePeFinish) && (mask & kPiCausePeFinish);
    }
    return false;
}

} // namespace

bool mp7_pe_is_control_register(uint32_t address) {
    return address == kPeControl;
}

void mp7_pe_write16(Memory* mem, uint32_t address, uint16_t value) {
    if (!mem || address != kPeControl) return;

    // PE_CONTROL bits 2 and 3 are write-one-to-clear event acknowledgements;
    // bits 0 and 1 are ordinary local interrupt enables. Preserve pending
    // events when the guest writes zero to their acknowledge bits.
    uint8_t* p = mem->hw_regs + (kPeControl - Memory::HW_REG_BASE);
    const uint16_t old_value = read_be16(p);
    const uint16_t pending = uint16_t(
        (old_value & kPeStatusMask) & ~(value & kPeStatusMask));
    const uint16_t next_value = uint16_t((value & ~kPeStatusMask) | pending);
    write_be16(p, next_value);

    uint32_t acknowledged = 0;
    if (value & kPeTokenStatus) acknowledged |= kPiCausePeToken;
    if (value & kPeFinishStatus) acknowledged |= kPiCausePeFinish;
    if (acknowledged) clear_pi_cause(mem, acknowledged);

    if (trace_enabled() && acknowledged) {
        std::fprintf(stderr,
                     "[MP7 PE] acknowledge control=0x%04X remaining=0x%04X PI_cause=0x%08X\n",
                     value, next_value, pi_value(mem, kPiCause));
        std::fflush(stderr);
    }
}

void mp7_pe_raise(Memory* mem, uint32_t interrupt_id) {
    if (!mem) return;

    const uint16_t control = pe_control(mem);
    uint16_t status_bit = 0;
    uint16_t enable_bit = 0;
    uint32_t pi_bit = 0;

    if (interrupt_id == kOsIntrPeToken) {
        status_bit = kPeTokenStatus;
        enable_bit = kPeTokenEnable;
        pi_bit = kPiCausePeToken;
    } else if (interrupt_id == kOsIntrPeFinish) {
        status_bit = kPeFinishStatus;
        enable_bit = kPeFinishEnable;
        pi_bit = kPiCausePeFinish;
    } else {
        return;
    }

    // An event from a locally disabled PE source must not reach the PI.
    if (!(control & enable_bit)) return;

    uint8_t* p = mem->hw_regs + (kPeControl - Memory::HW_REG_BASE);
    write_be16(p, uint16_t(control | status_bit));
    set_pi_cause(mem, pi_bit);

    if (trace_enabled()) {
        static unsigned trace_count = 0;
        if (trace_count++ < 128) {
            std::fprintf(stderr,
                         "[MP7 PE] raise intr=0x%02X control=0x%04X PI_cause=0x%08X PI_mask=0x%08X\n",
                         interrupt_id, pe_control(mem), pi_value(mem, kPiCause),
                         pi_value(mem, kPiMask));
            std::fflush(stderr);
        }
    }
}

void mp7_pe_poll(PPCContext*, Memory* mem) {
    if (!mem || !sched::interrupts_enabled()) return;

    const uint16_t control = pe_control(mem);
    const uint32_t cause = pi_value(mem, kPiCause);
    const uint32_t mask = pi_value(mem, kPiMask);

    // Token is delivered before Finish when both are pending. Each handler
    // acknowledges its own PE status bit; the acknowledgement also clears the
    // matching PI cause bit through mp7_pe_write16.
    for (const uint32_t interrupt_id : {kOsIntrPeToken, kOsIntrPeFinish}) {
        if (!interrupt_ready(mem, interrupt_id, control, cause, mask)) continue;

        const uint32_t handler = g_interrupts.handlers[interrupt_id];
        if (!handler) continue;

        const bool delivered = sched::dispatch_interrupt(interrupt_id, handler, mem);
        if (trace_enabled()) {
            std::fprintf(stderr,
                         "[MP7 PE] dispatch intr=0x%02X handler=0x%08X delivered=%u control=0x%04X PI_cause=0x%08X\n",
                         interrupt_id, handler, delivered ? 1u : 0u,
                         pe_control(mem), pi_value(mem, kPiCause));
            std::fflush(stderr);
        }

        // Read the live hardware registers again after the guest handler:
        // acknowledging one source must not drop another pending PE source.
        const uint16_t live_control = pe_control(mem);
        const uint32_t live_cause = pi_value(mem, kPiCause);
        const uint32_t live_mask = pi_value(mem, kPiMask);
        (void)live_control;
        (void)live_cause;
        (void)live_mask;
    }
}

} // namespace gcrecomp
