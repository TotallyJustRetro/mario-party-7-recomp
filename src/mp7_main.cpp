// Cruise Navigator host entry point for the statically recompiled MP7 game.
// The disc image is selected by the player at runtime; it is never downloaded
// or included in the repository/build artifact.

#ifdef _WIN32
#  define WIN32_LEAN_AND_MEAN
#  define NOMINMAX
#  include <windows.h>
#endif

// The launcher defines WinMain itself, so keep this host entry point as plain main().

#include "gcrecomp/runtime.h"
#include "gcrecomp/gp/gp.h"
#include "gcrecomp/hw/gc_hw.h"
#include "gcrecomp/hw/os_defs.h"
#include "gcrecomp/audio/audio.h"
#include "gcrecomp/input/input.h"
#include "mp7_disc.h"
#include "mp7_launcher.h"
#include "mp7_stall_diagnostics.h"

#include <array>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <deque>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <limits>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

using namespace gcrecomp;

void register_recompiled_functions(gcrecomp::FuncTable& table);

namespace {

constexpr uint32_t kExpectedGameEntryPoint = 0x80003154u;
constexpr uint32_t kWindowWidth = 1280;
constexpr uint32_t kWindowHeight = 720;
constexpr size_t kDiscHeaderSize = 0x440;
constexpr size_t kDolHeaderSize = 0x100;

struct DiscBootInfo {
    uint64_t image_size = 0;
    uint32_t dol_offset = 0;
    uint32_t fst_offset = 0;
    uint32_t fst_size = 0;
    uint32_t fst_max_size = 0;
    char game_id[7] = {};
};

uint32_t read_be32(const uint8_t* bytes) {
    return (uint32_t(bytes[0]) << 24) | (uint32_t(bytes[1]) << 16) |
           (uint32_t(bytes[2]) << 8) | uint32_t(bytes[3]);
}

bool read_disc_boot_info(const char* image_path, DiscBootInfo& info, std::string& error) {
    std::error_code ec;
    info.image_size = std::filesystem::file_size(image_path, ec);
    if (ec || info.image_size < kDiscHeaderSize) {
        error = "Could not read the GameCube disc header.";
        return false;
    }

    std::ifstream image(image_path, std::ios::binary);
    std::array<uint8_t, kDiscHeaderSize> header{};
    image.read(reinterpret_cast<char*>(header.data()), static_cast<std::streamsize>(header.size()));
    if (!image || static_cast<size_t>(image.gcount()) != header.size()) {
        error = "The selected image ended while reading its disc header.";
        return false;
    }

    std::memcpy(info.game_id, header.data(), 6);
    info.game_id[6] = 0;
    info.dol_offset = read_be32(header.data() + 0x420);
    info.fst_offset = read_be32(header.data() + 0x424);
    info.fst_size = read_be32(header.data() + 0x428);
    info.fst_max_size = read_be32(header.data() + 0x42C);

    if (info.dol_offset < kDiscHeaderSize ||
        uint64_t(info.dol_offset) + kDolHeaderSize > info.image_size) {
        error = "The disc header contains an invalid main DOL offset.";
        return false;
    }
    if (info.fst_size < 12 || info.fst_offset > info.image_size ||
        uint64_t(info.fst_offset) + info.fst_size > info.image_size) {
        error = "The disc header contains an invalid FST range.";
        return false;
    }

    // Some images leave the maximum-size field unset. In that case reserve
    // enough room for the actual FST, rounded up by arena_hi_for_fst().
    if (info.fst_max_size == 0) info.fst_max_size = info.fst_size;
    if (info.fst_max_size < info.fst_size) {
        error = "The disc's FST maximum size is smaller than its actual FST.";
        return false;
    }

    cn_log(0, "[disc] Boot header: %s, DOL=0x%08X, FST=0x%08X (%u/%u bytes).",
           info.game_id, info.dol_offset, info.fst_offset, info.fst_size, info.fst_max_size);
    return true;
}

bool load_dol_into_guest_memory(const DiscBootInfo& disc, Memory& mem,
                                uint32_t& entry_point, std::string& error) {
    std::array<uint8_t, kDolHeaderSize> header{};
    if (disc_read(disc.dol_offset, header.data(), header.size()) != header.size()) {
        error = "Could not read the main DOL header from the selected disc.";
        return false;
    }

    entry_point = read_be32(header.data() + 0xE0);
    if (entry_point != kExpectedGameEntryPoint) {
        char message[256];
        std::snprintf(message, sizeof(message),
                      "This build expects GP7E01 entry point 0x%08X, but the disc DOL reports 0x%08X.",
                      kExpectedGameEntryPoint, entry_point);
        error = message;
        return false;
    }

    const uint32_t fst_base = arena_hi_for_fst(mem.ram_size, disc.fst_max_size);
    const uint64_t ram_end = uint64_t(Memory::MAIN_RAM_BASE) + mem.ram_size;
    if (fst_base < Memory::MAIN_RAM_BASE ||
        uint64_t(fst_base) + disc.fst_max_size > ram_end) {
        error = "The disc's FST reservation does not fit in emulated GameCube RAM.";
        return false;
    }

    // MP7_DOL_MEMORY_MAP_AUDIT: retain the actual DOL layout for overlap checks.
    struct LoadedDolRange {
        std::string name;
        uint32_t start;
        uint64_t end;
    };
    std::vector<LoadedDolRange> loaded_dol_ranges;

    auto load_section = [&](const char* kind, uint32_t index,
                            uint32_t file_offset, uint32_t address, uint32_t size) -> bool {
        if (size == 0) return true;

        const uint64_t file_position = uint64_t(disc.dol_offset) + file_offset;
        const uint64_t guest_end = uint64_t(address) + size;
        constexpr uint32_t kReservedMainThreadAddress = 0x80003800u;
        constexpr uint32_t kReservedMainThreadSize = 0x318u;
        if (address < kReservedMainThreadAddress + kReservedMainThreadSize &&
            guest_end > kReservedMainThreadAddress) {
            cn_log(2, "[memory audit] DOL section overlaps reserved main-thread TCB: %s%u 0x%08X-0x%08llX intersects 0x%08X-0x%08X.",
                   kind, index, address, static_cast<unsigned long long>(guest_end),
                   kReservedMainThreadAddress,
                   kReservedMainThreadAddress + kReservedMainThreadSize);
        }
        for (const auto& previous : loaded_dol_ranges) {
            if (uint64_t(address) < previous.end && guest_end > previous.start) {
                cn_log(2, "[memory audit] DOL section overlap: %s%u 0x%08X-0x%08llX "
                          "intersects %s 0x%08X-0x%08llX.",
                       kind, index, address, static_cast<unsigned long long>(guest_end),
                       previous.name.c_str(), previous.start,
                       static_cast<unsigned long long>(previous.end));
            }
        }
        if (file_position > disc.image_size || size > disc.image_size - file_position ||
            file_position > std::numeric_limits<uint32_t>::max()) {
            error = "A DOL section points outside the selected disc image.";
            return false;
        }
        if (address < Memory::MAIN_RAM_BASE || guest_end > fst_base) {
            error = "A DOL section does not fit below the reserved FST area in GameCube RAM.";
            return false;
        }

        std::vector<uint8_t> section(size);
        if (disc_read(static_cast<uint32_t>(file_position), section.data(), section.size()) != section.size()) {
            error = "Could not read a DOL section from the selected disc.";
            return false;
        }

        std::memcpy(mem.translate(address), section.data(), section.size());
        mem.mark_written(address, size);
        loaded_dol_ranges.push_back({std::string(kind) + std::to_string(index), address, guest_end});
        cn_log(0, "[DOL] Loaded %s%u at 0x%08X (%u bytes).", kind, index, address, size);
        return true;
    };

    for (uint32_t i = 0; i < 7; ++i) {
        if (!load_section("text", i,
                          read_be32(header.data() + i * 4),
                          read_be32(header.data() + 0x48 + i * 4),
                          read_be32(header.data() + 0x90 + i * 4))) return false;
    }
    for (uint32_t i = 0; i < 11; ++i) {
        if (!load_section("data", i,
                          read_be32(header.data() + 0x1C + i * 4),
                          read_be32(header.data() + 0x64 + i * 4),
                          read_be32(header.data() + 0xAC + i * 4))) return false;
    }

    const uint32_t bss_address = read_be32(header.data() + 0xD8);
    const uint32_t bss_size = read_be32(header.data() + 0xDC);
    if (bss_size != 0) {
        const uint64_t bss_end = uint64_t(bss_address) + bss_size;
        if (bss_address < Memory::MAIN_RAM_BASE || bss_end > fst_base) {
            error = "The DOL BSS region does not fit below the reserved FST area in GameCube RAM.";
            return false;
        }

        // Some retail DOLs place initialized small-data sections (.sdata/.sdata2)
        // inside the overall BSS address span. Preserve every loaded section and
        // clear only the unoccupied BSS gaps; a whole-range memset destroys these
        // initialized globals after they have just been loaded from the disc.
        struct BssClearRange {
            uint32_t start;
            uint64_t end;
        };
        std::vector<BssClearRange> bss_clear_ranges;
        bss_clear_ranges.push_back({bss_address, bss_end});

        for (const auto& section : loaded_dol_ranges) {
            if (uint64_t(bss_address) >= section.end || bss_end <= section.start) {
                continue;
            }

            cn_log(0, "[memory audit] DOL BSS intersects loaded section %s 0x%08X-0x%08llX; preserving initialized bytes.",
                   section.name.c_str(), section.start,
                   static_cast<unsigned long long>(section.end));

            std::vector<BssClearRange> remaining_ranges;
            for (const auto& gap : bss_clear_ranges) {
                const uint64_t overlap_start =
                    gap.start > section.start ? gap.start : section.start;
                const uint64_t overlap_end =
                    gap.end < section.end ? gap.end : section.end;

                if (overlap_start >= overlap_end) {
                    remaining_ranges.push_back(gap);
                    continue;
                }

                if (uint64_t(gap.start) < overlap_start) {
                    remaining_ranges.push_back({gap.start, overlap_start});
                }
                if (overlap_end < gap.end) {
                    remaining_ranges.push_back({
                        static_cast<uint32_t>(overlap_end), gap.end
                    });
                }
            }
            bss_clear_ranges.swap(remaining_ranges);
        }

        uint32_t cleared_bss_bytes = 0;
        for (const auto& gap : bss_clear_ranges) {
            const uint32_t gap_size = static_cast<uint32_t>(gap.end - gap.start);
            if (gap_size == 0) continue;
            std::memset(mem.translate(gap.start), 0, gap_size);
            mem.mark_written(gap.start, gap_size);
            cleared_bss_bytes += gap_size;
            cn_log(0, "[DOL] Cleared BSS gap at 0x%08X (%u bytes).",
                   gap.start, gap_size);
        }

        cn_log(0, "[DOL] BSS initialization cleared %u unoccupied bytes out of %u.",
               cleared_bss_bytes, bss_size);
    }

    // mount_disc_image() places the FST at a fixed address. Re-read it from
    // the ISO after loading the DOL, then put it at the address reserved by
    // the disc header's FST maximum-size field.
    std::vector<uint8_t> fst(disc.fst_size);
    if (disc_read(disc.fst_offset, fst.data(), fst.size()) != fst.size()) {
        error = "Could not reload the disc FST after loading the DOL.";
        return false;
    }
    std::memcpy(mem.translate(fst_base), fst.data(), fst.size());
    mem.mark_written(fst_base, disc.fst_size);
    mem.write32(hw::OS_FST_ADDR, fst_base);
    mem.write32(hw::OS_FST_MAX_LEN, disc.fst_size);

    // The initial guest stack must sit below the reserved FST, not at the
    // absolute end of RAM where the FST/apploader reservation lives.
    const uint32_t arena_hi = mem.read32(hw::OS_ARENA_HI);
    if (arena_hi <= Memory::MAIN_RAM_BASE + 0x1000) {
        error = "The disc leaves too little room below the FST for the guest stack.";
        return false;
    }
    g_ctx.r[1] = (arena_hi - 0x100) & ~0xFu;

    cn_log(0, "[DOL] Entry point: 0x%08X.", entry_point);
    cn_log(0, "[DOL] FST relocated to 0x%08X; guest stack r1=0x%08X.",
           fst_base, g_ctx.r[1]);
    return true;
}


#pragma pack(push, 1)
struct CruiseNavigatorRamDumpHeader {
    char magic[8];
    uint32_t version;
    uint32_t header_size;
    uint32_t ram_base;
    uint32_t ram_size;
    uint32_t hw_regs_size;
    uint32_t context_size;
    uint32_t guest_entry_point;
    uint32_t last_dispatch_address;
    uint32_t last_dispatch_lr;
    uint64_t dispatch_count;
    uint64_t context_offset;
    uint64_t ram_offset;
    uint64_t hw_regs_offset;
    uint64_t total_size;
};
#pragma pack(pop)

static_assert(sizeof(CruiseNavigatorRamDumpHeader) == 84,
              "Cruise Navigator RAM dump header layout changed.");

bool write_guest_ram_dump(const PPCContext& context, const Memory& memory,
                          uint32_t guest_entry_point, uint64_t dispatch_count,
                          uint32_t last_dispatch_address, uint32_t last_dispatch_lr,
                          std::string& saved_path, std::string& error) {
    const char* configured_path = std::getenv("GCN_RAM_DUMP");
    if (configured_path && configured_path[0]) {
        saved_path = configured_path;
    } else {
        char log_path[2048] = {};
        if (launcher_get_diagnostic_log_path(log_path, static_cast<int>(sizeof(log_path)))) {
            saved_path = log_path;
            const size_t slash = saved_path.find_last_of("/\\");
            if (slash != std::string::npos) {
                saved_path.resize(slash + 1);
                saved_path += "ramdump.bin";
            } else {
                saved_path = "ramdump.bin";
            }
        } else {
            saved_path = "ramdump.bin";
        }
    }

    if (!memory.ram || memory.ram_size == 0) {
        error = "The emulated GameCube RAM buffer is unavailable.";
        return false;
    }

    const std::filesystem::path output_path(saved_path);
    const std::filesystem::path parent = output_path.parent_path();
    if (!parent.empty()) {
        std::error_code directory_error;
        std::filesystem::create_directories(parent, directory_error);
        std::error_code status_error;
        const bool parent_is_directory = std::filesystem::is_directory(parent, status_error);
        if (directory_error || status_error || !parent_is_directory) {
            const std::error_code& reported_error = directory_error ? directory_error : status_error;
            error = "Could not create the RAM dump directory";
            if (reported_error) error += ": " + reported_error.message();
            return false;
        }
    }

    CruiseNavigatorRamDumpHeader header{};
    std::memcpy(header.magic, "CNMP7RAM", sizeof(header.magic));
    header.version = 1;
    header.header_size = sizeof(header);
    header.ram_base = Memory::MAIN_RAM_BASE;
    header.ram_size = memory.ram_size;
    header.hw_regs_size = sizeof(memory.hw_regs);
    header.context_size = sizeof(context);
    header.guest_entry_point = guest_entry_point;
    header.last_dispatch_address = last_dispatch_address;
    header.last_dispatch_lr = last_dispatch_lr;
    header.dispatch_count = dispatch_count;
    header.context_offset = sizeof(header);
    header.ram_offset = header.context_offset + sizeof(context);
    header.hw_regs_offset = header.ram_offset + memory.ram_size;
    header.total_size = header.hw_regs_offset + sizeof(memory.hw_regs);

    std::ofstream dump(output_path, std::ios::binary | std::ios::trunc);
    if (!dump) {
        error = "Could not open the RAM dump path for writing: " + saved_path;
        return false;
    }

    dump.write(reinterpret_cast<const char*>(&header), sizeof(header));
    dump.write(reinterpret_cast<const char*>(&context), sizeof(context));
    dump.write(reinterpret_cast<const char*>(memory.ram),
               static_cast<std::streamsize>(memory.ram_size));
    dump.write(reinterpret_cast<const char*>(memory.hw_regs), sizeof(memory.hw_regs));
    dump.flush();
    if (!dump) {
        error = "A write failed while saving the RAM dump: " + saved_path;
        dump.close();
        return false;
    }
    dump.close();
    if (!dump) {
        error = "The RAM dump could not be finalized: " + saved_path;
        return false;
    }

    std::error_code size_error;
    const uintmax_t actual_size = std::filesystem::file_size(output_path, size_error);
    if (size_error || actual_size != header.total_size) {
        error = "The RAM dump file size did not match the expected snapshot size: " + saved_path;
        if (size_error) error += " (" + size_error.message() + ")";
        return false;
    }

    return true;
}

void show_error(const char* title, const std::string& message) {
    cn_log_fatal(message.c_str());
#ifdef _WIN32
    char diagnostic_log[2048] = {};
    std::string display_message = message;
    if (launcher_get_diagnostic_log_path(diagnostic_log, static_cast<int>(sizeof(diagnostic_log)))) {
        display_message += "\n\nDiagnostic log:\n";
        display_message += diagnostic_log;
    }
    MessageBoxA(nullptr, display_message.c_str(), title, MB_OK | MB_ICONERROR | MB_SYSTEMMODAL);
#else
    std::fprintf(stderr, "%s: %s\n", title, message.c_str());
#endif
}

#ifdef _WIN32
void host_retrace_hook() {
    // The GP renderer's window and OpenGL context live on the host thread.
    // Guest retraces only advance the independent input and audio subsystems.
    input::input_update();
    audio::audio_update();
}
#endif

enum class GpuDispatchKind {
    WriteGather,
    Sync,
    ReadGuard,
};

struct GpuDispatchRequest {
    GpuDispatchKind kind = GpuDispatchKind::WriteGather;
    uint32_t size = 0;
    uint64_t value = 0;
    uint32_t address = 0;
    uint32_t length = 0;
    std::mutex completion_mutex;
    std::condition_variable completion_cv;
    bool completed = false;
};

std::mutex g_gpu_dispatch_mutex;
std::condition_variable g_gpu_dispatch_cv;
std::deque<std::shared_ptr<GpuDispatchRequest>> g_gpu_dispatch_queue;
std::thread::id g_gpu_render_thread;
void (*g_original_wgp_write)(uint32_t size, uint64_t value) = nullptr;
void (*g_original_gp_sync)() = nullptr;
void (*g_original_read_guard_hook)(uint32_t off, uint32_t len) = nullptr;
std::atomic<uint64_t> g_gpu_queue_request_count{0};
std::atomic<uint64_t> g_gpu_queue_wait_ns{0};
std::atomic<uint64_t> g_gpu_execute_ns{0};

void execute_gpu_request(const GpuDispatchRequest& request) {
    const auto execute_started = std::chrono::steady_clock::now();
    switch (request.kind) {
    case GpuDispatchKind::WriteGather:
        if (g_original_wgp_write) g_original_wgp_write(request.size, request.value);
        break;
    case GpuDispatchKind::Sync:
        if (g_original_gp_sync) g_original_gp_sync();
        break;
    case GpuDispatchKind::ReadGuard:
        if (g_original_read_guard_hook)
            g_original_read_guard_hook(request.address, request.length);
        break;
    }
    const auto execute_elapsed = std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now() - execute_started).count();
    g_gpu_execute_ns.fetch_add(static_cast<uint64_t>(execute_elapsed), std::memory_order_relaxed);
}

// The guest runs on a worker thread, while SDL3/OpenGL must stay on the
// thread that created the GP renderer. Synchronous dispatch preserves FIFO
// ordering and prevents the GPU parser from racing guest-memory writes.
void dispatch_gpu_request(const std::shared_ptr<GpuDispatchRequest>& request) {
    if (std::this_thread::get_id() == g_gpu_render_thread) {
        execute_gpu_request(*request);
        return;
    }

    {
        std::lock_guard<std::mutex> lock(g_gpu_dispatch_mutex);
        g_gpu_dispatch_queue.push_back(request);
    }
    g_gpu_dispatch_cv.notify_one();

    const auto wait_started = std::chrono::steady_clock::now();
    g_gpu_queue_request_count.fetch_add(1, std::memory_order_relaxed);
    std::unique_lock<std::mutex> lock(request->completion_mutex);
    request->completion_cv.wait(lock, [&request] { return request->completed; });
    const auto wait_elapsed = std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now() - wait_started).count();
    g_gpu_queue_wait_ns.fetch_add(static_cast<uint64_t>(wait_elapsed), std::memory_order_relaxed);
}

void host_wgp_write(uint32_t size, uint64_t value) {
    auto request = std::make_shared<GpuDispatchRequest>();
    request->kind = GpuDispatchKind::WriteGather;
    request->size = size;
    request->value = value;
    dispatch_gpu_request(request);
}

void host_gp_sync() {
    auto request = std::make_shared<GpuDispatchRequest>();
    request->kind = GpuDispatchKind::Sync;
    dispatch_gpu_request(request);
}

void host_read_guard(uint32_t off, uint32_t len) {
    auto request = std::make_shared<GpuDispatchRequest>();
    request->kind = GpuDispatchKind::ReadGuard;
    request->address = off;
    request->length = len;
    dispatch_gpu_request(request);
}

bool install_gpu_dispatch() {
    g_gpu_render_thread = std::this_thread::get_id();
    g_original_wgp_write = g_wgp_write;
    g_original_gp_sync = g_gp_sync;
    g_original_read_guard_hook = g_mem.read_guard_hook;

    if (!g_original_wgp_write) {
        cn_log_fatal("[GX] GP renderer did not install the write-gather FIFO sink.");
        return false;
    }

    g_wgp_write = &host_wgp_write;
    if (g_original_gp_sync) g_gp_sync = &host_gp_sync;
    if (g_original_read_guard_hook) g_mem.read_guard_hook = &host_read_guard;

    cn_log(0, "[GX] GP FIFO sink installed; GPU parsing/rendering is marshalled to the OpenGL window thread.");
    return true;
}

// Called only by the thread that created the GP renderer and its OpenGL context.
void pump_gpu_dispatch_queue() {
    if (std::this_thread::get_id() != g_gpu_render_thread) return;

    for (;;) {
        std::shared_ptr<GpuDispatchRequest> request;
        {
            std::lock_guard<std::mutex> lock(g_gpu_dispatch_mutex);
            if (g_gpu_dispatch_queue.empty()) break;
            request = std::move(g_gpu_dispatch_queue.front());
            g_gpu_dispatch_queue.pop_front();
        }

        execute_gpu_request(*request);
        {
            std::lock_guard<std::mutex> lock(request->completion_mutex);
            request->completed = true;
        }
        request->completion_cv.notify_one();
    }
}

void shutdown_runtime(bool graphics_ready, bool audio_ready, bool input_ready) {
#ifdef _WIN32
    g_retrace_hook = nullptr;
#endif
    // GP owns SDL3/OpenGL resources and also clears the FIFO/read-guard hooks.
    if (graphics_ready) gp::shutdown();
    if (input_ready) input::input_shutdown();
    if (audio_ready) audio::audio_shutdown();
    runtime_shutdown();
}

}  // namespace

int main(int argc, char** argv) {
    std::printf("\n  Cruise Navigator - Mario Party 7 Recompiled\n\n");
    cn_log(0, "Host entry point started (argc=%d).", argc);

    char disc_image[4096] = {};
    if (argc > 1 && argv[1] && argv[1][0]) {
        std::snprintf(disc_image, sizeof(disc_image), "%s", argv[1]);
    } else {
        // The existing Cruise Navigator UI persists the selected path and
        // redirects runtime diagnostics before this entry point is called.
        if (!launcher_run(nullptr, disc_image, static_cast<int>(sizeof(disc_image)))) {
            std::printf("No disc selected. Exiting.\n");
            return 0;
        }
    }

    char game_root_buffer[4096] = {};
    if (!launcher_get_game_data_root(game_root_buffer, sizeof(game_root_buffer))) {
        show_error("Cruise Navigator - Storage Location Error",
                   "The selected game-data folder path is too long or could not be resolved.");
        return 1;
    }
    const std::filesystem::path game_root(game_root_buffer);
    // The interactive launcher prepares the game files inside its own window.
    // This also handles direct command-line launches that bypass the launcher.
    std::string extraction_error;
    if (!mp7_prepare_disc_files(disc_image, game_root, nullptr, &extraction_error)) {
        show_error("Cruise Navigator - Disc Error", extraction_error);
        return 1;
    }

    // Keep the startup memory audit focused on the low-memory current-thread
    // pointer and the original main-thread TCB reservation. Diagnostic only.
#ifdef _WIN32
    _putenv_s("GCRECOMP_WATCH", "0x800000E4:4,0x80003800:0x318,0x803FF000:0x318,0x802F35F8:1");
    _putenv_s("GCRECOMP_WATCH_MAX", "512");
#else
    setenv("GCRECOMP_WATCH", "0x800000E4:4,0x80003800:0x318,0x803FF000:0x318,0x802F35F8:1", 1);
    setenv("GCRECOMP_WATCH_MAX", "512", 1);
#endif

    cn_log(0, "Initializing gcrecomp runtime.");
    if (!runtime_init()) {
        show_error("Cruise Navigator - Runtime Error", "The gcrecomp runtime could not initialize.");
        return 1;
    }

    DiscBootInfo boot_info{};
    std::string boot_info_error;
    if (!read_disc_boot_info(disc_image, boot_info, boot_info_error)) {
        show_error("Cruise Navigator - Disc Header Error", boot_info_error);
        return 1;
    }
    if (std::strncmp(boot_info.game_id, "GP7E01", 6) != 0) {
        show_error("Cruise Navigator - Disc Error",
                   "This build currently supports the Mario Party 7 USA disc (GP7E01).");
        return 1;
    }

    GameConfig config{};
    std::memcpy(config.game_id, boot_info.game_id, 4);
    std::memcpy(config.company_code, boot_info.game_id + 4, 2);
    config.fst_max_size = boot_info.fst_max_size;
    init_low_memory(&g_mem, config);

    cn_log(0, "Mounting selected GP7E01 disc image.");
    if (!mount_disc_image(disc_image, &g_mem)) {
        show_error("Cruise Navigator - Disc Error", "The selected GP7E01 disc image could not be mounted.");
        runtime_shutdown();
        return 1;
    }

    std::string dol_error;
    uint32_t dol_entry_point = 0;
    if (!load_dol_into_guest_memory(boot_info, g_mem, dol_entry_point, dol_error)) {
        show_error("Cruise Navigator - DOL Loading Error", dol_error);
        runtime_shutdown();
        return 1;
    }

    // GP7E01's text0 section occupies 0x80003100-0x800056C0, overlapping
    // gcrecomp's generic bootstrap OSThread at 0x80003800. The DOL loader
    // overwrites that memory, and later scheduler state writes would land in
    // the game's text section. Relocate the bootstrap TCB into the unused
    // gap immediately below OS_ARENA_LO (the DOL/BSS ends below 0x80300000).
    constexpr uint32_t kMp7BootstrapThreadAddress = 0x803FF000u;
    const uint32_t previous_bootstrap_thread = g_mem.read32(hw::OS_CURRENT_THREAD);
    const uint32_t bootstrap_thread_end =
        kMp7BootstrapThreadAddress + os::OSThread::SIZE;
    if (kMp7BootstrapThreadAddress < Memory::MAIN_RAM_BASE ||
        bootstrap_thread_end > g_mem.read32(hw::OS_ARENA_LO)) {
        show_error("Cruise Navigator - Thread Setup Error",
                   "The safe bootstrap thread reservation does not fit below the game arena.");
        runtime_shutdown();
        return 1;
    }
    g_mem.write32(hw::OS_CURRENT_THREAD, kMp7BootstrapThreadAddress);
    g_mem.write16(kMp7BootstrapThreadAddress + os::thread_off::STATE,
                  os::OSThread::STATE_RUNNING);
    g_mem.write32(kMp7BootstrapThreadAddress + os::thread_off::PRIORITY, 16);
    g_mem.write32(kMp7BootstrapThreadAddress + os::thread_off::BASE_PRIORITY, 16);
    cn_log(0, "[memory audit] Relocated bootstrap OSThread 0x%08X -> 0x%08X; "
               "DOL text0 overlaps the original reservation.",
           previous_bootstrap_thread, kMp7BootstrapThreadAddress);

    set_game_root(game_root.string());
    register_os_functions();
    register_recompiled_functions(g_func_table);

    // Small-data anchors from the GP7E01 DOL analysis.
    g_ctx.r[2] = 0x802F21E0u;   // SDA2
    g_ctx.r[13] = 0x802FA1E0u;  // SDA
    cn_log(0, "[diag] OS_CURRENT_THREAD before guest entry=0x%08X.", g_mem.read32(0x800000E4u));
    cn_log(0, "[DOL] Initial registers: r1=0x%08X r2=0x%08X r13=0x%08X.",
           g_ctx.r[1], g_ctx.r[2], g_ctx.r[13]);

    cn_log(0, "Initializing GP GX command-stream renderer (%ux%u).", kWindowWidth, kWindowHeight);
    const std::string graphics_data_dir = game_root.string();
    gp::Config graphics_config{};
    graphics_config.window_width = static_cast<int>(kWindowWidth);
    graphics_config.window_height = static_cast<int>(kWindowHeight);
    graphics_config.data_dir = graphics_data_dir.c_str();
    if (!gp::init(graphics_config)) {
        gp::shutdown();
        show_error("Cruise Navigator - Graphics Error",
                   "The GameCube GP renderer could not initialize its SDL3/OpenGL 3.3 window.");
        runtime_shutdown();
        return 1;
    }
    if (!install_gpu_dispatch()) {
        gp::shutdown();
        show_error("Cruise Navigator - Graphics Error",
                   "The GP renderer initialized, but its GX write-gather FIFO sink is unavailable.");
        runtime_shutdown();
        return 1;
    }

#ifdef _WIN32
    if (HWND game_window = FindWindowW(nullptr, L"tos-recomp")) {
        SetWindowTextW(game_window, L"Mario Party 7 - Cruise Navigator");
    }
#endif

    const bool audio_ready = audio::audio_init(32000, 2);
    const bool input_ready = input::input_init();
    if (!audio_ready) cn_log(1, "Audio initialization failed; continuing without audio.");
    if (!input_ready) cn_log(1, "Input initialization failed; controller input may be unavailable.");

#ifdef _WIN32
    g_retrace_hook = &host_retrace_hook;
#endif

    cn_log(0, "Graphics, audio, and input initialization complete.");
    cn_log(0, "Disc and game data ready. Starting Mario Party 7 at 0x%08X.", dol_entry_point);
    std::printf("[*] Starting Mario Party 7 (GP7E01)...\n");

    // The GP renderer and its OpenGL context belong to this host thread. The
    // guest worker sends FIFO writes through a synchronous queue, allowing this
    // thread to parse GX commands, draw frames, and pump SDL3 events safely.
    std::atomic<bool> guest_finished{false};
    std::thread guest_thread([&]() {
        cn_log(0, "[host] Guest execution thread started at 0x%08X.", dol_entry_point);
        run_guest_context(dol_entry_point, &g_ctx, &g_mem);
        guest_finished.store(true, std::memory_order_release);
    });

    uint64_t previous_dispatch = 0;
    uint32_t previous_guest_address = 0;
    uint32_t previous_guest_lr = 0;
    uint64_t previous_gpu_commands = 0;
    uint64_t previous_gpu_draws = 0;
    uint64_t previous_gpu_vertices = 0;
    uint64_t previous_gpu_frames = 0;
    uint64_t previous_gpu_queue_requests = 0;
    uint64_t previous_gpu_queue_wait_ns = 0;
    uint64_t previous_gpu_execute_ns = 0;
    unsigned stalled_watchdog_samples = 0;
    bool stall_snapshot_requested = false;
    auto next_watchdog = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    while (!guest_finished.load(std::memory_order_acquire)) {
        if (!gp::pump_events()) {
            cn_log(0, "Game window close requested.");
            ExitProcess(0);
        }
        pump_gpu_dispatch_queue();

        const auto now = std::chrono::steady_clock::now();
        if (now >= next_watchdog) {
            uint32_t last_address = 0;
            uint32_t last_lr = 0;
            const uint64_t dispatch = last_dispatch(&last_address, &last_lr);
            const gp::Stats& gpu = gp::stats();
            const uint64_t frames = gp::frames_presented();
            cn_log(0, "[watchdog] Guest dispatch=%llu last=0x%08X LR=0x%08X%s; GX commands=%llu draws=%llu vertices=%llu frames=%llu.",
                   static_cast<unsigned long long>(dispatch), last_address, last_lr,
                   dispatch == previous_dispatch ? " (no new indirect dispatch)" : "",
                   static_cast<unsigned long long>(gpu.commands),
                   static_cast<unsigned long long>(gpu.draws),
                   static_cast<unsigned long long>(gpu.vertices),
                   static_cast<unsigned long long>(frames));

            const uint64_t queue_requests = g_gpu_queue_request_count.load(std::memory_order_relaxed);
            const uint64_t queue_wait_ns = g_gpu_queue_wait_ns.load(std::memory_order_relaxed);
            const uint64_t execute_ns = g_gpu_execute_ns.load(std::memory_order_relaxed);
            const uint64_t queue_requests_delta = queue_requests - previous_gpu_queue_requests;
            const uint64_t queue_wait_ns_delta = queue_wait_ns - previous_gpu_queue_wait_ns;
            const uint64_t execute_ns_delta = execute_ns - previous_gpu_execute_ns;
            cn_log(0, "[watchdog] GPU handoff: queued=%llu blocked_ms=%.1f execute_ms=%.1f avg_block_us=%.1f.",
                   static_cast<unsigned long long>(queue_requests_delta),
                   static_cast<double>(queue_wait_ns_delta) * 1e-6,
                   static_cast<double>(execute_ns_delta) * 1e-6,
                   queue_requests_delta ? static_cast<double>(queue_wait_ns_delta) /
                       static_cast<double>(queue_requests_delta) * 1e-3 : 0.0);
            previous_gpu_queue_requests = queue_requests;
            previous_gpu_queue_wait_ns = queue_wait_ns;
            previous_gpu_execute_ns = execute_ns;

            const bool same_guest_site =
                last_address != 0 && last_address == previous_guest_address &&
                last_lr == previous_guest_lr;
            const bool same_render_state =
                gpu.commands == previous_gpu_commands &&
                gpu.draws == previous_gpu_draws &&
                gpu.vertices == previous_gpu_vertices &&
                frames == previous_gpu_frames;
            if (dispatch != 0 && same_guest_site && same_render_state) {
                ++stalled_watchdog_samples;
            } else {
                stalled_watchdog_samples = 0;
            }

            // This indicates a suspected startup stall, not its cause. Read the
            // guest RAM only after the guest thread reaches its next poll point.
            if (!stall_snapshot_requested && stalled_watchdog_samples >= 2) {
                mp7_request_stall_snapshot();
                stall_snapshot_requested = true;
                cn_log(1, "[watchdog] Guest site and GX counters stayed unchanged across multiple samples; queued a guest-thread diagnostic snapshot.");
            }

            previous_dispatch = dispatch;
            previous_guest_address = last_address;
            previous_guest_lr = last_lr;
            previous_gpu_commands = gpu.commands;
            previous_gpu_draws = gpu.draws;
            previous_gpu_vertices = gpu.vertices;
            previous_gpu_frames = frames;
            next_watchdog = now + std::chrono::seconds(2);
        }
        // Wake promptly when the guest queues a synchronous GPU request instead of
        // polling the queue after Sleep(1). Keep a short timeout so SDL events are
        // still checked regularly while the guest is idle.
        {
            std::unique_lock<std::mutex> lock(g_gpu_dispatch_mutex);
            g_gpu_dispatch_cv.wait_for(lock, std::chrono::milliseconds(1), [] {
                return !g_gpu_dispatch_queue.empty();
            });
        }
    }
    pump_gpu_dispatch_queue();

    guest_thread.join();
    uint32_t dump_last_address = 0;
    uint32_t dump_last_lr = 0;
    const uint64_t dump_dispatch_count = last_dispatch(&dump_last_address, &dump_last_lr);
    std::string ram_dump_path;
    std::string ram_dump_error;
    const bool ram_dump_saved = write_guest_ram_dump(
        g_ctx, g_mem, dol_entry_point, dump_dispatch_count,
        dump_last_address, dump_last_lr, ram_dump_path, ram_dump_error);
    if (ram_dump_saved) {
        const uint64_t dump_size = sizeof(CruiseNavigatorRamDumpHeader) +
                                   sizeof(g_ctx) + g_mem.ram_size + sizeof(g_mem.hw_regs);
        cn_log(0, "[diag] RAM dump saved: %s (%llu bytes).",
               ram_dump_path.c_str(), static_cast<unsigned long long>(dump_size));
    } else {
        cn_log(2, "[diag] RAM dump FAILED: %s",
               ram_dump_error.empty() ? "unknown write error" : ram_dump_error.c_str());
    }
    cn_log(2, "The guest entry point returned unexpectedly; shutting down.");
#ifdef _WIN32
    char diagnostic_log[2048] = {};
    launcher_get_diagnostic_log_path(diagnostic_log, static_cast<int>(sizeof(diagnostic_log)));
    char dump_status[2048] = {};
    if (ram_dump_saved) {
        std::snprintf(dump_status, sizeof(dump_status), "Saved to:\n%s", ram_dump_path.c_str());
    } else {
        std::snprintf(dump_status, sizeof(dump_status), "FAILED:\n%s",
                      ram_dump_error.empty() ? "Unknown write error" : ram_dump_error.c_str());
    }
    char stopped_message[4096] = {};
    std::snprintf(stopped_message, sizeof(stopped_message),
                  "Mario Party 7 stopped because its guest entry point returned unexpectedly.\n\n"
                  "This usually means the guest startup did not reach its normal game loop.\n\n"
                  "Diagnostic log:\n%s\n\nRAM dump:\n%s",
                  diagnostic_log[0] ? diagnostic_log : "runtime.log (location unavailable)",
                  dump_status);
    MessageBoxA(nullptr, stopped_message, "Cruise Navigator - Game Stopped",
                MB_OK | MB_ICONWARNING | MB_SYSTEMMODAL);
#endif
    shutdown_runtime(true, audio_ready, input_ready);
    return 1;
}
