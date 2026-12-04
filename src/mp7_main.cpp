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

    cn_log(0, "Initializing gcrecomp runtime.");
    if (!runtime_init()) {
        show_error("Cruise Navigator - Runtime Error", "The gcrecomp runtime could not initialize.");
        return 1;
    }

    GameConfig config{};
    std::memcpy(config.game_id, "GP7E", 4);
    std::memcpy(config.company_code, "01", 2);
    init_low_memory(&g_mem, config);

    cn_log(0, "Mounting selected GP7E01 disc image.");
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

    cn_log(0, "Initializing graphics backend (%ux%u).", kWindowWidth, kWindowHeight);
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

    cn_log(0, "Graphics, audio, and input initialization complete.");
    cn_log(0, "Disc and game data ready. Starting Mario Party 7 at 0x80003154.");
    std::printf("[*] Starting Mario Party 7 (GP7E01)...\n");

    // __start initializes the guest CPU state and enters the game's own main
    // loop. GXEnd presents each completed frame; the VI retrace hook above
    // continues servicing native input, audio, and window messages.
    g_func_table.call(kGameEntryPoint, &g_ctx, &g_mem);

    cn_log(2, "The guest entry point returned unexpectedly; shutting down.");
#ifdef _WIN32
    char diagnostic_log[2048] = {};
    launcher_get_diagnostic_log_path(diagnostic_log, static_cast<int>(sizeof(diagnostic_log)));
    char stopped_message[4096] = {};
    std::snprintf(stopped_message, sizeof(stopped_message),
                  "Mario Party 7 stopped because its guest entry point returned unexpectedly.\n\n"
                  "This usually means the guest startup did not reach its normal game loop.\n\n"
                  "Diagnostic log:\n%s",
                  diagnostic_log[0] ? diagnostic_log : "runtime.log (location unavailable)");
    MessageBoxA(nullptr, stopped_message, "Cruise Navigator - Game Stopped",
                MB_OK | MB_ICONWARNING | MB_SYSTEMMODAL);
#endif
    shutdown_runtime(true, audio_ready, input_ready);
    return 1;
}
