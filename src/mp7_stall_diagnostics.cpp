#include "mp7_stall_diagnostics.h"

#include "mp7_ai.h"
#include "mp7_di.h"
#include "gcrecomp/hw/gc_hw.h"
#include "gcrecomp/hw/os_defs.h"
#include "gcrecomp/threads.h"

#include <atomic>
#include <cstdint>
#include <cstdio>

namespace gcrecomp {
namespace {
std::atomic<bool> g_stall_snapshot_requested{false};

uint32_t raw_hw_read(const Memory* mem, uint32_t address) {
    if (!mem || address < Memory::HW_REG_BASE ||
        address + 4 > Memory::HW_REG_BASE + Memory::HW_REG_SIZE) return 0;
    const uint8_t* p = mem->hw_regs + (address - Memory::HW_REG_BASE);
    return (uint32_t(p[0]) << 24) | (uint32_t(p[1]) << 16) |
           (uint32_t(p[2]) << 8) | uint32_t(p[3]);
}

bool valid_guest_range(const Memory* mem, uint32_t address, uint32_t length) {
    return mem && address >= Memory::MAIN_RAM_BASE &&
           uint64_t(address) + length <= mem->ram_end;
}
} // namespace

void mp7_request_stall_snapshot() {
    g_stall_snapshot_requested.store(true, std::memory_order_release);
}

void mp7_service_stall_snapshot(Memory* mem) {
    if (!g_stall_snapshot_requested.exchange(false, std::memory_order_acq_rel) || !mem) return;

    uint32_t dispatch_address = 0, dispatch_lr = 0;
    const uint64_t dispatch_count = last_dispatch(&dispatch_address, &dispatch_lr);
    const PPCContext* guest = last_guest_context();
    const uint32_t current_thread = mem->read32(hw::OS_CURRENT_THREAD);
    const uint32_t queue_head = mem->read32(hw::OS_THREAD_QUEUE);
    const uint32_t queue_tail = mem->read32(hw::OS_THREAD_QUEUE + 4);

    std::fprintf(stderr,
        "\n[stall snapshot] ===== BEGIN (captured on guest thread) =====\n"
        "[stall snapshot] dispatch_count=%llu dispatch_address=0x%08X dispatch_lr=0x%08X guest_function=0x%08X\n",
        static_cast<unsigned long long>(dispatch_count), dispatch_address,
        dispatch_lr, last_guest_function());
    if (guest) {
        std::fprintf(stderr,
            "[stall snapshot] active_context pc=0x%08X lr=0x%08X ctr=0x%08X r1=0x%08X r2=0x%08X r13=0x%08X cr=0x%08X\n",
            guest->pc, guest->lr, guest->ctr, guest->r[1], guest->r[2],
            guest->r[13], guest->cr);
    } else {
        std::fprintf(stderr, "[stall snapshot] active_context unavailable on this poll point\n");
    }

    std::fprintf(stderr,
        "[stall snapshot] scheduler threads=%zu current_tcb=0x%08X queue=[0x%08X,0x%08X] retraces=%llu idle_ns=%llu interrupts_enabled=%u\n",
        sched::thread_count(), current_thread, queue_head, queue_tail,
        static_cast<unsigned long long>(sched::retrace_count()),
        static_cast<unsigned long long>(sched::idle_ns()),
        sched::interrupts_enabled() ? 1u : 0u);

    if (valid_guest_range(mem, current_thread, os::OSThread::SIZE)) {
        std::fprintf(stderr,
            "[stall snapshot] current_tcb state=%u suspend=%u priority=%u queue=0x%08X stack=[0x%08X,0x%08X] saved_pc=0x%08X saved_lr=0x%08X saved_r1=0x%08X saved_r13=0x%08X\n",
            static_cast<unsigned>(mem->read16(current_thread + os::thread_off::STATE)),
            mem->read32(current_thread + os::thread_off::SUSPEND_COUNT),
            mem->read32(current_thread + os::thread_off::PRIORITY),
            mem->read32(current_thread + os::thread_off::QUEUE),
            mem->read32(current_thread + os::thread_off::STACK_END),
            mem->read32(current_thread + os::thread_off::STACK_BASE),
            mem->read32(current_thread + os::ctx_off::SRR0),
            mem->read32(current_thread + os::ctx_off::LR),
            mem->read32(current_thread + os::ctx_off::GPR_BASE + 4),
            mem->read32(current_thread + os::ctx_off::GPR_BASE + 13 * 4));
    } else {
        std::fprintf(stderr, "[stall snapshot] current_tcb outside valid MEM1: 0x%08X\n", current_thread);
    }

    // The last runtime run showed the main thread sleeping on the queue
    // at r13-27620 while its guest loop tests the byte at r13-27624.
    // Capture both from the live context; GCRECOMP_WATCH logs every writer
    // with its recompiled guest-function and register context.
    if (guest && guest->r[13] >= 27624u) {
        const uint32_t signal_addr = guest->r[13] - 27624u;
        const uint32_t wait_queue = guest->r[13] - 27620u;
        if (valid_guest_range(mem, signal_addr, 12)) {
            std::fprintf(stderr,
                "[stall snapshot] observed_wait_signal r13=0x%08X signal_addr=0x%08X value=%02X queue_addr=0x%08X queue_head=0x%08X queue_tail=0x%08X adjacent_words=[%08X,%08X,%08X]\n",
                guest->r[13], signal_addr, mem->read8(signal_addr),
                wait_queue, mem->read32(wait_queue), mem->read32(wait_queue + 4),
                mem->read32(signal_addr), mem->read32(signal_addr + 4),
                mem->read32(signal_addr + 8));
        } else {
            std::fprintf(stderr,
                "[stall snapshot] observed_wait_signal address outside valid MEM1: r13=0x%08X signal_addr=0x%08X\n",
                guest->r[13], signal_addr);
        }
    } else {
        std::fprintf(stderr, "[stall snapshot] observed_wait_signal unavailable: live r13 context missing\n");
    }

    // Earlier main-loop candidates retained for correlation with this separate wait path.
    std::fprintf(stderr,
        "[stall snapshot] main_wait_candidates 2F20=0x%08X 2F2C=0x%08X 2F3C=0x%08X 2F40=0x%08X 2F88=%02X\n",
        mem->read32(0x802F2F20), mem->read32(0x802F2F2C),
        mem->read32(0x802F2F3C), mem->read32(0x802F2F40),
        mem->read8(0x802F2F88));
    std::fprintf(stderr,
        "[stall snapshot] low_memory arena=[0x%08X,0x%08X] fst=0x%08X fst_max=0x%08X PI_cause=0x%08X PI_mask=0x%08X VI_status=0x%08X VI_mask=0x%08X\n",
        mem->read32(hw::OS_ARENA_LO), mem->read32(hw::OS_ARENA_HI),
        mem->read32(hw::OS_FST_ADDR), mem->read32(hw::OS_FST_MAX_LEN),
        raw_hw_read(mem, 0xCC003000), raw_hw_read(mem, 0xCC003004),
        raw_hw_read(mem, 0xCC002000), raw_hw_read(mem, 0xCC002004));

    std::fprintf(stderr,
        "[stall snapshot] DI DISR=%08X DICVR=%08X CMD0=%08X CMD1=%08X CMD2=%08X MAR=%08X LENGTH=%08X CONTROL=%08X IMMBUF=%08X CFG=%08X\n",
        mp7_di_read(mem, 0xCC006000, 4), mp7_di_read(mem, 0xCC006004, 4),
        mp7_di_read(mem, 0xCC006008, 4), mp7_di_read(mem, 0xCC00600C, 4),
        mp7_di_read(mem, 0xCC006010, 4), mp7_di_read(mem, 0xCC006014, 4),
        mp7_di_read(mem, 0xCC006018, 4), mp7_di_read(mem, 0xCC00601C, 4),
        mp7_di_read(mem, 0xCC006020, 4), mp7_di_read(mem, 0xCC006024, 4));
    std::fprintf(stderr,
        "[stall snapshot] AI CONTROL=%08X VOLUME=%08X SAMPLE_COUNTER=%08X INTERRUPT_TIMING=%08X\n",
        mp7_ai_read32(mem, 0xCC006C00), mp7_ai_read32(mem, 0xCC006C04),
        mp7_ai_read32(mem, 0xCC006C08), mp7_ai_read32(mem, 0xCC006C0C));

    sched::write_diagnostic_snapshot(stderr);
    std::fprintf(stderr, "[stall snapshot] ===== END =====\n\n");
    std::fflush(stderr);
}
} // namespace gcrecomp
