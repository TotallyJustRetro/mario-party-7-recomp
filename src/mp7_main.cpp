// Cruise Navigator host entry point for the statically recompiled MP7 game.
// The disc image is selected by the player at runtime; it is never downloaded
// or included in the repository/build artifact.

#ifdef _WIN32
#  define WIN32_LEAN_AND_MEAN
#  define NOMINMAX
#  include <windows.h>
#endif

// The launcher defines WinMain itself, so keep this host entry point as plain main().
#define SDL_MAIN_HANDLED
#include <SDL.h>

#include "gcrecomp/runtime.h"
#include "gcrecomp/gx/gx.h"
#include "gcrecomp/audio/audio.h"
#include "gcrecomp/input/input.h"
#include "mp7_disc.h"
#include "mp7_launcher.h"

#include <cstdio>
#include <cstring>
#include <filesystem>
#include <string>

using namespace gcrecomp;

void register_recompiled_functions(gcrecomp::FuncTable& table);

namespace {

constexpr uint32_t kGameEntryPoint = 0x80003154u;
constexpr uint32_t kWindowWidth = 1280;
constexpr uint32_t kWindowHeight = 720;

void show_error(const char* title, const std::string& message) {
    cn_log_fatal(message.c_str());
#ifdef _WIN32
    MessageBoxA(nullptr, message.c_str(), title, MB_OK | MB_ICONERROR | MB_SYSTEMMODAL);
#else
    std::fprintf(stderr, "%s: %s\n", title, message.c_str());
#endif
}

std::filesystem::path game_data_root() {
#ifdef _WIN32
    char local_app_data[32768] = {};
    const DWORD length = GetEnvironmentVariableA("LOCALAPPDATA", local_app_data,
                                                  static_cast<DWORD>(sizeof(local_app_data)));
    if (length > 0 && length < sizeof(local_app_data)) {
        return std::filesystem::path(local_app_data) /
               "TotallyJustRetro" / "CruiseNavigator" / "MP7" / "game_files";
    }
#endif
    return std::filesystem::current_path() / "CruiseNavigatorData" / "MP7" / "game_files";
}

#ifdef _WIN32
void host_retrace_hook() {
    // gcrecomp calls this from its VI-retrace scheduler hook. The guest game
    // owns the main loop, so this is where the native window queue is serviced.
    MSG message{};
    while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
        if (message.message == WM_QUIT) {
            cn_log(0, "Game window closed.");
            ExitProcess(0);
        }
        TranslateMessage(&message);
        DispatchMessageW(&message);
    }

    input::input_update();
    audio::audio_update();
}
#endif

void shutdown_runtime(bool graphics_ready, bool audio_ready, bool input_ready) {
#ifdef _WIN32
    g_retrace_hook = nullptr;
#endif
    if (input_ready) input::input_shutdown();
    if (audio_ready) audio::audio_shutdown();
    if (graphics_ready) gx::GXShutdownBackend();
    runtime_shutdown();
}

}  // namespace

int main(int argc, char** argv) {
    std::printf("\n  Cruise Navigator - Mario Party 7 Recompiled\n\n");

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

    const std::filesystem::path game_root = game_data_root();
#ifdef _WIN32
    if (!mp7_disc_cache_is_current(disc_image, game_root)) {
        const std::string message =
            "Cruise Navigator needs to prepare the game files on this PC. On the first launch, "
            "it will extract the disc contents to:\n\n" + game_root.string() +
            "\n\nThis may take a few minutes and requires enough free disk space. "
            "The files stay on this PC and are not uploaded.";
        MessageBoxA(nullptr, message.c_str(), "Cruise Navigator - Preparing Game", MB_OK | MB_ICONINFORMATION);
    }
#endif
    std::string extraction_error;
    if (!mp7_prepare_disc_files(disc_image, game_root, nullptr, &extraction_error)) {
        show_error("Cruise Navigator - Disc Error", extraction_error);
        return 1;
    }

    if (!runtime_init()) {
        show_error("Cruise Navigator - Runtime Error", "The gcrecomp runtime could not initialize.");
        return 1;
    }

    GameConfig config{};
    std::memcpy(config.game_id, "GP7E", 4);
    std::memcpy(config.company_code, "01", 2);
    init_low_memory(&g_mem, config);

    if (!mount_disc_image(disc_image, &g_mem)) {
        show_error("Cruise Navigator - Disc Error", "The selected GP7E01 disc image could not be mounted.");
        runtime_shutdown();
        return 1;
    }

    set_game_root(game_root.string());
    register_os_functions();
    register_recompiled_functions(g_func_table);

    // These are the small-data anchors from the GP7E01 DOL analysis.
    g_ctx.r[2] = 0x802F21E0u;   // SDA2
    g_ctx.r[13] = 0x802FA1E0u;  // SDA

    gx::GXInit();
    if (!gx::GXInitBackend(nullptr, kWindowWidth, kWindowHeight)) {
        show_error("Cruise Navigator - Graphics Error", "The Direct3D 11 graphics backend could not initialize.");
        runtime_shutdown();
        return 1;
    }

#ifdef _WIN32
    if (HWND game_window = FindWindowW(L"gcrecomp", nullptr)) {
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

    cn_log(0, "Disc and game data ready. Starting Mario Party 7 at 0x80003154.");
    std::printf("[*] Starting Mario Party 7 (GP7E01)...\n");

    // __start initializes the guest CPU state and enters the game's own main
    // loop. GXEnd presents each completed frame; the VI retrace hook above
    // continues servicing native input, audio, and window messages.
    g_func_table.call(kGameEntryPoint, &g_ctx, &g_mem);

    cn_log(1, "The guest entry point returned; shutting down.");
    shutdown_runtime(true, audio_ready, input_ready);
    return 0;
}
