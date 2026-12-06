// MP7 Pixel Engine interrupt bridge.
//
// The GP parser consumes GX commands on the host side. BP 0x45 (Draw Done)
// and BP 0x47/0x48 (draw-sync token) therefore need to latch the corresponding
// PE event in guest-visible registers. The guest's own PE handlers are then
// delivered at a safe point on the currently running guest thread.

#include "mp7_pe.h"

#include <atomic>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>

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

// GP7E01's GXDrawDone helper sleeps on this OS thread queue after issuing
// BP 0x45. The GP FIFO bridge can parse that command before the guest has
// reached OSSleepThread, so publishing the PE Finish event immediately can
// run the handler too early: it sets the completion flag, wakes an empty
// queue, and the guest then goes to sleep forever. Keep the hardware event
// pending until the guest has actually linked a waiter into this queue.
constexpr uint32_t kMp7DrawDoneWaitQueue = 0x802F35FC;

bool mp7_draw_done_waiter_present(Memory* mem, uint32_t* queue_head = nullptr) {
    if (queue_head) *queue_head = 0;
    if (!mem || !mem->ram || kMp7DrawDoneWaitQueue < Memory::MAIN_RAM_BASE) {
        return false;
    }

    const uint64_t offset =
        uint64_t(kMp7DrawDoneWaitQueue) - Memory::MAIN_RAM_BASE;
    if (offset + 4 > mem->ram_size) return false;

    // Read the backing RAM directly: this helper is called from the memory
    // polling hook, so Memory::read32() would recursively tick that hook.
    const uint32_t head = read_be32(mem->ram + offset);
    if (queue_head) *queue_head = head;
    return head != 0;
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

void trace_event(const char* format, ...) {
    static std::atomic<unsigned> trace_count{0};
    const unsigned index = trace_count.fetch_add(1, std::memory_order_relaxed);
    if (!trace_enabled() && index >= 48) return;

    va_list args;
    va_start(args, format);
    std::vfprintf(stderr, format, args);
    va_end(args);
    std::fflush(stderr);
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

bool interrupt_ready(uint32_t interrupt_id, uint16_t control,
                     uint32_t cause, uint32_t mask) {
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

    if (acknowledged) {
        trace_event("[MP7 PE] acknowledge control=0x%04X remaining=0x%04X PI_cause=0x%08X\n",
                    value, next_value, pi_value(mem, kPiCause));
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
    if (!(control & enable_bit)) {
        trace_event("[MP7 PE] suppress intr=0x%02X local_control=0x%04X (source disabled)\n",
                    interrupt_id, control);
        return;
    }

    uint8_t* p = mem->hw_regs + (kPeControl - Memory::HW_REG_BASE);
    write_be16(p, uint16_t(control | status_bit));
    set_pi_cause(mem, pi_bit);

    trace_event("[MP7 PE] raise intr=0x%02X control=0x%04X PI_cause=0x%08X PI_mask=0x%08X\n",
                interrupt_id, pe_control(mem), pi_value(mem, kPiCause),
                pi_value(mem, kPiMask));
}

void mp7_pe_poll(PPCContext*, Memory* mem) {
    if (!mem || !sched::interrupts_enabled()) return;

    // Re-read the device registers for each source. The first handler may
    // acknowledge its own flag, modify a mask, or trigger another PE event.
    constexpr uint32_t interrupt_ids[] = {kOsIntrPeToken, kOsIntrPeFinish};
    for (const uint32_t interrupt_id : interrupt_ids) {
        const uint16_t control = pe_control(mem);
        const uint32_t cause = pi_value(mem, kPiCause);
        const uint32_t mask = pi_value(mem, kPiMask);
        if (!interrupt_ready(interrupt_id, control, cause, mask)) continue;

        if (interrupt_id == kOsIntrPeFinish) {
            uint32_t queue_head = 0;
            if (!mp7_draw_done_waiter_present(mem, &queue_head)) {
                trace_event("[MP7 PE] defer Finish until GP7E01 waiter is queued "
                            "queue=0x%08X head=0x%08X\\n",
                            kMp7DrawDoneWaitQueue, queue_head);
                continue;
            }
        }

        const uint32_t handler = g_interrupts.handlers[interrupt_id];
        if (!handler) {
            trace_event("[MP7 PE] pending intr=0x%02X but no guest handler is registered\n",
                        interrupt_id);
            continue;
        }

        // dispatch_interrupt uses the currently running guest thread's live
        // PPC context, interrupt stack, and masked/no-switch handler context.
        const bool delivered = sched::dispatch_interrupt(interrupt_id, handler, mem);
        trace_event("[MP7 PE] dispatch intr=0x%02X handler=0x%08X delivered=%u control=0x%04X PI_cause=0x%08X\n",
                    interrupt_id, handler, delivered ? 1u : 0u,
                    pe_control(mem), pi_value(mem, kPiCause));
    }
}

} // namespace gcrecomp
