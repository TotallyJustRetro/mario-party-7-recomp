#include "mp7_ai.h"

#include "gcrecomp/interrupts.h"
#include "gcrecomp/runtime.h"
#include "gcrecomp/threads.h"

#include <chrono>
#include <cstdint>

namespace gcrecomp {
namespace {

using Clock = std::chrono::steady_clock;

constexpr uint32_t kAiBase = 0xCC006C00u;
constexpr uint32_t kAiControl = kAiBase + 0x00;
constexpr uint32_t kAiVolume = kAiBase + 0x04;
constexpr uint32_t kAiSampleCounter = kAiBase + 0x08;
constexpr uint32_t kAiInterruptTiming = kAiBase + 0x0C;

constexpr uint32_t kPstat = 1u << 0;
constexpr uint32_t kAisfr = 1u << 1;
constexpr uint32_t kAiIntMask = 1u << 2;
constexpr uint32_t kAiInt = 1u << 3;
constexpr uint32_t kAiIntValid = 1u << 4;
constexpr uint32_t kSampleCounterReset = 1u << 5;
constexpr uint32_t kAidfr = 1u << 6;
constexpr uint32_t kStoredControlMask =
    kPstat | kAisfr | kAiIntMask | kAiIntValid | kAidfr;

constexpr uint32_t kAiInterruptId = 8;
constexpr uint32_t kPiCauseRegister = 0xCC003000u;
constexpr uint32_t kPiMaskRegister = 0xCC003004u;
constexpr uint32_t kPiCauseAi = 0x00000020u;
constexpr uint64_t kNanosecondsPerSecond = 1'000'000'000ull;

struct AiState {
    Memory* memory = nullptr;
    uint32_t control = 0;
    uint32_t volume = 0;
    uint32_t sample_counter = 0;
    uint32_t interrupt_timing = 0;
    uint64_t fractional_samples = 0; // numerator remainder, denominator 1e9
    Clock::time_point last_update{};
    bool clock_started = false;
    bool interrupt_delivered = false;
};

AiState& state() {
    static AiState s;
    return s;
}

thread_local bool t_polling_ai = false;

void store_be32(Memory* mem, uint32_t address, uint32_t value) {
    if (!mem || address < Memory::HW_REG_BASE ||
        address + 4 > Memory::HW_REG_BASE + Memory::HW_REG_SIZE) {
        return;
    }
    uint8_t* p = mem->hw_regs + (address - Memory::HW_REG_BASE);
    p[0] = static_cast<uint8_t>(value >> 24);
    p[1] = static_cast<uint8_t>(value >> 16);
    p[2] = static_cast<uint8_t>(value >> 8);
    p[3] = static_cast<uint8_t>(value);
}

uint32_t load_be32(Memory* mem, uint32_t address) {
    if (!mem || address < Memory::HW_REG_BASE ||
        address + 4 > Memory::HW_REG_BASE + Memory::HW_REG_SIZE) {
        return 0;
    }
    const uint8_t* p = mem->hw_regs + (address - Memory::HW_REG_BASE);
    return (static_cast<uint32_t>(p[0]) << 24) |
           (static_cast<uint32_t>(p[1]) << 16) |
           (static_cast<uint32_t>(p[2]) << 8) |
           static_cast<uint32_t>(p[3]);
}

void update_pi_cause(Memory* mem) {
    AiState& s = state();
    uint32_t cause = load_be32(mem, kPiCauseRegister);
    const bool pending = (s.control & (kAiInt | kAiIntMask)) == (kAiInt | kAiIntMask);
    cause = pending ? (cause | kPiCauseAi) : (cause & ~kPiCauseAi);
    store_be32(mem, kPiCauseRegister, cause);
}

void ensure_device(Memory* mem) {
    AiState& s = state();
    if (s.memory == mem) return;
    s = AiState{};
    s.memory = mem;
    s.last_update = Clock::now();
    s.clock_started = true;
    store_be32(mem, kAiControl, 0);
    store_be32(mem, kAiVolume, 0);
    store_be32(mem, kAiSampleCounter, 0);
    store_be32(mem, kAiInterruptTiming, 0);
}

uint32_t sample_rate(const AiState& s) {
    // Dolphin's AI register model: AISFR=0 selects 32 kHz; AISFR=1 selects 48 kHz.
    return (s.control & kAisfr) ? 48'000u : 32'000u;
}

void advance_sample_counter(Memory* mem) {
    AiState& s = state();
    ensure_device(mem);

    const auto now = Clock::now();
    if (!s.clock_started) {
        s.last_update = now;
        s.clock_started = true;
        return;
    }

    const auto elapsed_signed =
        std::chrono::duration_cast<std::chrono::nanoseconds>(now - s.last_update).count();
    s.last_update = now;
    if (elapsed_signed <= 0 || !(s.control & kPstat)) return;

    const uint64_t elapsed_ns = static_cast<uint64_t>(elapsed_signed);
    const uint64_t seconds = elapsed_ns / kNanosecondsPerSecond;
    const uint64_t remainder_ns = elapsed_ns % kNanosecondsPerSecond;
    const uint64_t rate = sample_rate(s);
    const uint64_t fractional_total = remainder_ns * rate + s.fractional_samples;
    const uint64_t whole_samples =
        seconds * rate + fractional_total / kNanosecondsPerSecond;
    s.fractional_samples = fractional_total % kNanosecondsPerSecond;

    if (whole_samples != 0) {
        const uint32_t amount = static_cast<uint32_t>(whole_samples);
        const uint32_t first_sample_after_old = s.sample_counter + 1;
        s.sample_counter += amount;

        // Mirror Dolphin's unsigned wrap-safe sample-counter crossing test.
        const uint32_t distance_to_interrupt =
            s.interrupt_timing - first_sample_after_old;
        const uint32_t samples_after_first =
            s.sample_counter - first_sample_after_old;
        if (distance_to_interrupt <= samples_after_first) {
            s.control |= kAiInt;
        }
    }

    store_be32(mem, kAiControl, s.control & (kStoredControlMask | kAiInt));
    store_be32(mem, kAiSampleCounter, s.sample_counter);
}

} // namespace

bool mp7_ai_is_register(uint32_t address) {
    return address >= kAiControl && address <= kAiInterruptTiming &&
           ((address - kAiBase) & 3u) == 0;
}

uint32_t mp7_ai_read32(Memory* mem, uint32_t address) {
    ensure_device(mem);
    advance_sample_counter(mem);
    update_pi_cause(mem);
    const AiState& s = state();

    switch (address) {
        case kAiControl:
            // SCRESET is a write-only strobe and always reads as zero.
            return s.control & (kStoredControlMask | kAiInt);
        case kAiVolume:
            return s.volume;
        case kAiSampleCounter:
            return s.sample_counter;
        case kAiInterruptTiming:
            return s.interrupt_timing;
        default:
            return 0;
    }
}

void mp7_ai_write32(Memory* mem, uint32_t address, uint32_t value) {
    if (!mp7_ai_is_register(address)) return;
    ensure_device(mem);
    advance_sample_counter(mem);
    AiState& s = state();
    const auto now = Clock::now();

    switch (address) {
        case kAiControl: {
            const bool was_playing = (s.control & kPstat) != 0;
            const bool will_play = (value & kPstat) != 0;
            // AIINT is write-one-to-clear; all other implemented controls are ordinary RW bits.
            const uint32_t pending = ((value & kAiInt) != 0) ? 0u : (s.control & kAiInt);
            s.control = (value & kStoredControlMask) | pending;

            if (value & kSampleCounterReset) {
                s.sample_counter = 0;
                s.fractional_samples = 0;
                s.interrupt_delivered = false;
                s.last_update = now;
            }
            if (was_playing != will_play) {
                s.last_update = now;
                s.fractional_samples = 0;
            }
            if (!(s.control & kAiInt) || !(s.control & kAiIntMask)) {
                s.interrupt_delivered = false;
            }
            store_be32(mem, kAiSampleCounter, s.sample_counter);
            store_be32(mem, kAiControl, s.control & (kStoredControlMask | kAiInt));
            break;
        }
        case kAiVolume:
            s.volume = value;
            store_be32(mem, kAiVolume, value);
            break;
        case kAiSampleCounter:
            // Dolphin permits software writes here; reset the elapsed-time origin as well.
            s.sample_counter = value;
            s.fractional_samples = 0;
            s.last_update = now;
            store_be32(mem, kAiSampleCounter, value);
            break;
        case kAiInterruptTiming:
            s.interrupt_timing = value;
            store_be32(mem, kAiInterruptTiming, value);
            break;
        default:
            break;
    }
    update_pi_cause(mem);
}

void mp7_ai_poll(Memory* mem) {
    if (!mem || t_polling_ai) return;
    t_polling_ai = true;

    advance_sample_counter(mem);
    update_pi_cause(mem);
    AiState& s = state();

    const uint32_t pi_cause = load_be32(mem, kPiCauseRegister);
    const uint32_t pi_mask = load_be32(mem, kPiMaskRegister);
    const bool pi_ai_enabled = (pi_cause & pi_mask & kPiCauseAi) != 0;
    if (!pi_ai_enabled) {
        s.interrupt_delivered = false;
        t_polling_ai = false;
        return;
    }

    if (!s.interrupt_delivered && sched::interrupts_enabled()) {
        const uint32_t handler = g_interrupts.handlers[kAiInterruptId];
        if (handler && sched::dispatch_interrupt(kAiInterruptId, handler, mem)) {
            // The guest's handler may acknowledge AIINT while running.
            s.interrupt_delivered = (s.control & kAiInt) != 0;
        }
    }

    t_polling_ai = false;
}

} // namespace gcrecomp
