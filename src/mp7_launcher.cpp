// mp7_launcher.cpp — Cruise Navigator native launcher
// Proper SDL2 GPU-accelerated renderer, MP7 ocean theme.
// Replaces the basic software-render draft.

#ifdef _WIN32
#  define SDL_MAIN_HANDLED
#  define WIN32_LEAN_AND_MEAN
#  include <windows.h>
#  include <commdlg.h>
#  include <shlobj.h>
#  include <io.h>
#  pragma comment(lib, "comdlg32.lib")
#  pragma comment(lib, "ole32.lib")
#endif

#include "mp7_launcher.h"
#include "mp7_disc.h"
#include "mp7_sdl2_dynamic.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <stdarg.h>
#include <math.h>
#include <errno.h>
#include <cstdio>
#include <filesystem>
#include <string>
#include <mutex>
#include <array>
#include <fstream>
#include <sstream>
#include <vector>
#include <algorithm>
#include <cctype>
#include <cstring>
#include <cstddef>
#include <cstdlib>
#include <thread>
#include <exception>

// ── config ───────────────────────────────────────────────────────────────────

static char s_cfg[1024];
static char s_saved[4096];
static char s_log_folder[1024];
static char s_game_folder[1024];
static char s_default_game_folder[1024];
static char s_active_log_dir[1024];
static bool s_game_folder_portable = true;

static void cfg_init() {
    if (s_cfg[0]) return;
#ifdef _WIN32
    char exe[1024] = {};
    DWORD length = GetModuleFileNameA(NULL, exe, static_cast<DWORD>(sizeof(exe)));
    if (length > 0 && length < sizeof(exe)) {
        char* p = strrchr(exe, '\\');
        if (p) *p = 0;
        snprintf(s_cfg, sizeof(s_cfg), "%s\\cruise_navigator.cfg", exe);
        snprintf(s_default_game_folder, sizeof(s_default_game_folder), "%s\\MP7", exe);
    } else {
        snprintf(s_cfg, sizeof(s_cfg), "cruise_navigator.cfg");
        snprintf(s_default_game_folder, sizeof(s_default_game_folder), "MP7");
    }
#else
    snprintf(s_cfg, sizeof(s_cfg), "cruise_navigator.cfg");
    snprintf(s_default_game_folder, sizeof(s_default_game_folder), "MP7");
#endif
    strncpy(s_game_folder, s_default_game_folder, sizeof(s_game_folder) - 1);
    s_game_folder[sizeof(s_game_folder) - 1] = 0;
}

static void cfg_load() {
    cfg_init();
    FILE* f = fopen(s_cfg, "r");
    if (!f) return;

    char line[1024];
    while (fgets(line, sizeof(line), f)) {
        size_t n = strlen(line);
        while (n && (line[n-1] == '\n' || line[n-1] == '\r')) line[--n] = 0;

        if (strncmp(line, "disc=", 5) == 0) {
            strncpy(s_saved, line + 5, sizeof(s_saved) - 1);
        } else if (strncmp(line, "log_folder=", 11) == 0) {
            strncpy(s_log_folder, line + 11, sizeof(s_log_folder) - 1);
            s_log_folder[sizeof(s_log_folder) - 1] = 0;
        } else if (strncmp(line, "game_folder=", 12) == 0) {
            const char* saved_folder = line + 12;
            if (strcmp(saved_folder, "portable") == 0) {
                s_game_folder_portable = true;
                strncpy(s_game_folder, s_default_game_folder, sizeof(s_game_folder) - 1);
                s_game_folder[sizeof(s_game_folder) - 1] = 0;
            } else {
                s_game_folder_portable = false;
                strncpy(s_game_folder, saved_folder, sizeof(s_game_folder) - 1);
                s_game_folder[sizeof(s_game_folder) - 1] = 0;
            }
        } else if (!strchr(line, '=') && !s_saved[0]) {
            // Backward compatibility with the original one-line config.
            strncpy(s_saved, line, sizeof(s_saved) - 1);
        }
    }
    fclose(f);
}

static void cfg_save_config() {
    cfg_init();
    FILE* f = fopen(s_cfg, "w");
    if (!f) return;
    fprintf(f, "disc=%s\n", s_saved);
    fprintf(f, "log_folder=%s\n", s_log_folder);
    fprintf(f, "game_folder=%s\n", s_game_folder_portable ? "portable" : s_game_folder);
    fclose(f);
}

// ── log ring ─────────────────────────────────────────────────────────────────

#define CN_LOG_MAX 1024
#define CN_LINE    256
typedef struct { char text[CN_LINE]; int level; } CnLine;
static CnLine s_log[CN_LOG_MAX];
static int s_log_head = 0, s_log_n = 0;
static std::mutex s_log_mutex;

void cn_log(int level, const char* fmt, ...) {
    std::lock_guard<std::mutex> log_lock(s_log_mutex);
    va_list ap; va_start(ap, fmt);
    CnLine* ll = &s_log[s_log_head % CN_LOG_MAX];
    time_t t = time(NULL); struct tm* tm_ = localtime(&t);
    char ts[24]; strftime(ts, sizeof ts, "%H:%M:%S", tm_);
    char body[CN_LINE - 14];
    vsnprintf(body, sizeof body, fmt, ap);
    snprintf(ll->text, CN_LINE, "[%s] %s", ts, body);
    ll->level = level; va_end(ap);
    s_log_head++;
    if (s_log_n < CN_LOG_MAX) s_log_n++;
    fprintf(stderr, "[CN] %s\n", ll->text);
}

void cn_log_fatal(const char* msg) {
    cn_log(2, "FATAL: %s", msg);
    cfg_init();
    char crash[512];
#ifdef _WIN32
    if (s_active_log_dir[0]) {
        snprintf(crash, sizeof crash, "%s\\crash_log.txt", s_active_log_dir);
    } else {
        char exe[512]; GetModuleFileNameA(NULL, exe, sizeof exe);
        char* p = strrchr(exe, '\\'); if (p) *p = 0;
        snprintf(crash, sizeof crash, "%s\\crash_log.txt", exe);
    }
#else
    snprintf(crash, sizeof crash, "crash_log.txt");
#endif
    FILE* f = fopen(crash, "a");
    if (f) {
        time_t t = time(NULL);
        char ts[32]; strftime(ts, sizeof ts, "%Y-%m-%d %H:%M:%S", localtime(&t));
        fprintf(f, "[%s] FATAL: %s\n", ts, msg);
        fclose(f);
    }
}
int cn_log_count() { return s_log_n; }
const char* cn_log_line(int i)  { return s_log[(i) % CN_LOG_MAX].text; }
int         cn_log_level(int i) { return s_log[(i) % CN_LOG_MAX].level; }

// ── file dialog ───────────────────────────────────────────────────────────────

static bool open_dialog(char* out, int len) {
#ifdef _WIN32
    OPENFILENAMEA ofn = {0};
    char buf[MAX_PATH] = {0};
    ofn.lStructSize = sizeof ofn;
    ofn.lpstrFilter = "GameCube Disc Image\0*.iso;*.gcm\0All Files\0*.*\0";
    ofn.lpstrFile   = buf; ofn.nMaxFile = MAX_PATH;
    ofn.lpstrTitle  = "Select Mario Party 7 Disc Image";
    ofn.Flags       = OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST;
    if (!GetOpenFileNameA(&ofn)) return false;
    strncpy(out, buf, len-1); out[len-1] = 0; return true;
#else
    fprintf(stdout, "Disc image path (.iso/.gcm): "); fflush(stdout);
    if (!fgets(out, len, stdin)) return false;
    size_t n = strlen(out);
    while (n && (out[n-1]=='\n'||out[n-1]=='\r')) out[--n] = 0;
    return out[0] != 0;
#endif
}

static bool readable(const char* p) {
    FILE* f = fopen(p, "rb"); if (!f) return false; fclose(f); return true;
}

#ifdef _WIN32
static bool choose_log_folder(char* out, int out_len) {
    if (!out || out_len < 2) return false;
    out[0] = 0;

    HRESULT com_result = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    bool must_uninitialize = SUCCEEDED(com_result);

    BROWSEINFOA bi = {};
    char display_name[MAX_PATH] = {};
    bi.hwndOwner = GetActiveWindow();
    bi.pszDisplayName = display_name;
    bi.lpszTitle = "Choose the folder for Cruise Navigator diagnostic logs";
    bi.ulFlags = BIF_RETURNONLYFSDIRS | BIF_NEWDIALOGSTYLE | BIF_EDITBOX;

    LPITEMIDLIST item = SHBrowseForFolderA(&bi);
    bool ok = false;
    if (item) {
        ok = SHGetPathFromIDListA(item, out) != FALSE;
        CoTaskMemFree(item);
    }

    if (must_uninitialize) CoUninitialize();
    if (!ok || !out[0]) return false;
    out[out_len - 1] = 0;
    return true;
}
static bool choose_game_folder(char* out, int out_len) {
    if (!out || out_len < 2) return false;
    out[0] = 0;

    HRESULT com_result = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    bool must_uninitialize = SUCCEEDED(com_result);

    BROWSEINFOA bi = {};
    char display_name[MAX_PATH] = {};
    bi.hwndOwner = GetActiveWindow();
    bi.pszDisplayName = display_name;
    bi.lpszTitle = "Choose where Cruise Navigator stores Mario Party 7 game data";
    bi.ulFlags = BIF_RETURNONLYFSDIRS | BIF_NEWDIALOGSTYLE | BIF_EDITBOX;

    LPITEMIDLIST item = SHBrowseForFolderA(&bi);
    bool ok = false;
    if (item) {
        ok = SHGetPathFromIDListA(item, out) != FALSE;
        CoTaskMemFree(item);
    }

    if (must_uninitialize) CoUninitialize();
    if (!ok || !out[0]) return false;
    out[out_len - 1] = 0;
    return true;
}
#endif

bool launcher_get_game_data_root(char* out, int out_len) {
    if (!out || out_len < 2) return false;
    out[0] = 0;
    cfg_load();
#ifdef _WIN32
    const int written = snprintf(out, static_cast<size_t>(out_len), "%s\\game_files", s_game_folder);
#else
    const int written = snprintf(out, static_cast<size_t>(out_len), "%s/game_files", s_game_folder);
#endif
    if (written < 0 || written >= out_len) {
        out[0] = 0;
        return false;
    }
    return true;
}


bool launcher_get_diagnostic_log_path(char* out, int out_len) {
    if (!out || out_len < 2) return false;
    out[0] = 0;
#ifdef _WIN32
    if (s_active_log_dir[0]) {
        const int written = std::snprintf(out, static_cast<size_t>(out_len),
                                          "%s\\runtime.log", s_active_log_dir);
        return written >= 0 && written < out_len;
    }
    char exe[MAX_PATH] = {};
    const DWORD length = GetModuleFileNameA(NULL, exe, static_cast<DWORD>(sizeof(exe)));
    if (length == 0 || length >= sizeof(exe)) return false;
    char* slash = strrchr(exe, '\\');
    if (slash) *slash = 0;
    const int written = std::snprintf(out, static_cast<size_t>(out_len),
                                      "%s\\crash\\runtime.log", exe);
    return written >= 0 && written < out_len;
#else
    const int written = std::snprintf(out, static_cast<size_t>(out_len), "runtime.log");
    return written >= 0 && written < out_len;
#endif
}

static bool apply_runtime_log_folder(const char* folder, char* error, size_t error_size) {
#ifdef _WIN32
    if (!folder || !folder[0]) {
        snprintf(error, error_size, "No folder was selected.");
        return false;
    }

    DWORD attrs = GetFileAttributesA(folder);
    if (attrs == INVALID_FILE_ATTRIBUTES || !(attrs & FILE_ATTRIBUTE_DIRECTORY)) {
        snprintf(error, error_size, "The selected folder does not exist or cannot be accessed (Windows error %lu).",
                 (unsigned long)GetLastError());
        return false;
    }

    char log_path[MAX_PATH] = {};
    char dump_path[MAX_PATH] = {};
    int log_len = snprintf(log_path, sizeof(log_path), "%s\\runtime.log", folder);
    int dump_len = snprintf(dump_path, sizeof(dump_path), "%s\\ramdump.bin", folder);
    if (log_len < 0 || (size_t)log_len >= sizeof(log_path) ||
        dump_len < 0 || (size_t)dump_len >= sizeof(dump_path)) {
        snprintf(error, error_size, "The selected folder path is too long.");
        return false;
    }

    HANDLE test = CreateFileA(log_path, FILE_APPEND_DATA,
                              FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                              NULL, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (test == INVALID_HANDLE_VALUE) {
        snprintf(error, error_size, "Cannot create runtime.log in that folder (Windows error %lu).",
                 (unsigned long)GetLastError());
        return false;
    }

    char header[1024];
    int header_len = snprintf(header, sizeof(header),
                              "\n=== Cruise Navigator diagnostics redirected ===\n"
                              "[diag] selected log folder: %s\n"
                              "[diag] RAM dump: %s\n",
                              folder, dump_path);
    if (header_len > 0) {
        DWORD written = 0;
        WriteFile(test, header, (DWORD)header_len, &written, NULL);
    }
    CloseHandle(test);

    fflush(stderr);
    if (!freopen(log_path, "a", stderr)) {
        snprintf(error, error_size, "The log file was created, but stderr could not be redirected (CRT errno %d).",
                 errno);
        return false;
    }

    int fd = _fileno(stderr);
    if (fd >= 0) {
        _dup2(fd, 1);
        HANDLE std_handle = (HANDLE)_get_osfhandle(fd);
        if (std_handle != INVALID_HANDLE_VALUE) {
            SetStdHandle(STD_ERROR_HANDLE, std_handle);
            SetStdHandle(STD_OUTPUT_HANDLE, std_handle);
        }
    }
    setvbuf(stdout, NULL, _IONBF, 0);
    setvbuf(stderr, NULL, _IONBF, 0);

    strncpy(s_active_log_dir, folder, sizeof(s_active_log_dir) - 1);
    SetEnvironmentVariableA("GCN_RAM_DUMP", dump_path);
    SetEnvironmentVariableA("GCN_TRACE_DEPTH", "64");
    SetEnvironmentVariableA("GCN_DIAGNOSTIC_DIR", folder);
    _putenv_s("GCN_RAM_DUMP", dump_path);
    _putenv_s("GCN_TRACE_DEPTH", "64");
    _putenv_s("GCN_DIAGNOSTIC_DIR", folder);
    fprintf(stderr, "[diag] runtime log destination changed to: %s\n", folder);
    fflush(stderr);
    return true;
#else
    (void)folder;
    snprintf(error, error_size, "Choosing a diagnostic folder is currently supported on Windows.");
    return false;
#endif
}


// ── SDL2 renderer helpers ─────────────────────────────────────────────────────

struct Col { Uint8 r,g,b,a; };
static const Col C_BG     = {10,  22,  40,  255};
static const Col C_PANEL  = {16,  32,  60,  220};
static const Col C_BORDER = {50,  80,  120, 255};
static const Col C_GOLD   = {245, 200, 66,  255};
static const Col C_WHITE  = {230, 244, 255, 255};
static const Col C_DIM    = {100, 145, 180, 255};
static const Col C_GREEN  = {78,  214, 124, 255};
static const Col C_RED    = {232, 48,  48,  255};
static const Col C_TEAL   = {26,  158, 143, 255};
static const Col C_DARK   = {5,   12,  25,  255};
static const Col C_WARN   = {245, 185, 50,  255};

static void set_col(SDL_Renderer* r, Col c) {
    SDL_SetRenderDrawColor(r, c.r, c.g, c.b, c.a);
}
static void fill_rect(SDL_Renderer* r, int x, int y, int w, int h, Col c) {
    set_col(r, c); SDL_Rect rc={x,y,w,h}; SDL_RenderFillRect(r, &rc);
}
static void draw_rect(SDL_Renderer* r, int x, int y, int w, int h, Col c) {
    set_col(r, c); SDL_Rect rc={x,y,w,h}; SDL_RenderDrawRect(r, &rc);
}
// Rounded rect (approximated with corner cuts)
static void fill_rounded(SDL_Renderer* rend, int x, int y, int w, int h, int rad, Col c) {
    set_col(rend, c);
    SDL_Rect rects[3] = {
        {x+rad, y,     w-rad*2, h},
        {x,     y+rad, rad,     h-rad*2},
        {x+w-rad, y+rad, rad,   h-rad*2}
    };
    for (int i = 0; i < 3; i++) SDL_RenderFillRect(rend, &rects[i]);
    // Fill corners with circles (8-step approximation)
    for (int qx = 0; qx < rad; qx++) {
        int qy = (int)sqrtf((float)(rad*rad - qx*qx));
        SDL_RenderDrawLine(rend, x+rad-qx,       y+rad-qy,   x+rad-qx,       y+rad);
        SDL_RenderDrawLine(rend, x+w-rad+qx,     y+rad-qy,   x+w-rad+qx,     y+rad);
        SDL_RenderDrawLine(rend, x+rad-qx,       y+h-rad,    x+rad-qx,       y+h-rad+qy);
        SDL_RenderDrawLine(rend, x+w-rad+qx,     y+h-rad,    x+w-rad+qx,     y+h-rad+qy);
    }
}

// ── Font atlas (5×7 bitmap, rendered to texture) ──────────────────────────────

static const uint8_t kF[95][7] = {
{0,0,0,0,0,0,0},{4,4,4,4,0,0,4},{10,10,0,0,0,0,0},{10,31,10,31,10,0,0},
{14,21,20,14,5,21,14},{24,25,2,4,8,19,3},{12,18,20,8,20,18,13},{4,4,0,0,0,0,0},
{2,4,8,8,8,4,2},{8,4,2,2,2,4,8},{0,21,14,31,14,21,0},{0,4,4,31,4,4,0},
{0,0,0,0,6,4,8},{0,0,0,31,0,0,0},{0,0,0,0,0,6,6},{1,2,4,8,16,0,0},
{14,17,19,21,25,17,14},{4,12,4,4,4,4,14},{14,17,1,6,8,16,31},{31,1,2,6,1,17,14},
{2,6,10,18,31,2,2},{31,16,30,1,1,17,14},{6,8,16,30,17,17,14},{31,1,2,4,8,8,8},
{14,17,17,14,17,17,14},{14,17,17,15,1,2,12},{0,6,6,0,6,6,0},{0,6,6,0,6,4,8},
{2,4,8,16,8,4,2},{0,0,31,0,31,0,0},{8,4,2,1,2,4,8},{14,17,1,6,4,0,4},
{14,17,1,13,21,21,14},{14,17,17,31,17,17,17},{30,17,17,30,17,17,30},{14,17,16,16,16,17,14},
{30,17,17,17,17,17,30},{31,16,16,30,16,16,31},{31,16,16,30,16,16,16},{14,17,16,23,17,17,14},
{17,17,17,31,17,17,17},{14,4,4,4,4,4,14},{7,2,2,2,2,18,12},{17,18,20,24,20,18,17},
{16,16,16,16,16,16,31},{17,27,21,21,17,17,17},{17,25,25,21,19,19,17},{14,17,17,17,17,17,14},
{30,17,17,30,16,16,16},{14,17,17,17,21,18,13},{30,17,17,30,20,18,17},{15,16,16,14,1,1,30},
{31,4,4,4,4,4,4},{17,17,17,17,17,17,14},{17,17,17,17,17,10,4},{17,17,17,21,21,21,10},
{17,17,10,4,10,17,17},{17,17,10,4,4,4,4},{31,1,2,4,8,16,31},{14,8,8,8,8,8,14},
{16,8,4,2,1,0,0},{14,2,2,2,2,2,14},{4,10,17,0,0,0,0},{0,0,0,0,0,0,31},
{8,4,0,0,0,0,0},{0,0,14,1,15,17,15},{16,16,30,17,17,17,30},{0,0,14,16,16,17,14},
{1,1,15,17,17,17,15},{0,0,14,17,31,16,14},{6,8,8,28,8,8,8},{0,15,17,17,15,1,14},
{16,16,30,17,17,17,17},{4,0,12,4,4,4,14},{2,0,6,2,2,18,12},{16,16,18,20,24,20,18},
{12,4,4,4,4,4,14},{0,0,26,21,21,17,17},{0,0,30,17,17,17,17},{0,0,14,17,17,17,14},
{0,0,30,17,17,30,16},{0,0,15,17,17,15,1},{0,0,22,24,16,16,16},{0,0,14,16,14,1,30},
{8,8,28,8,8,9,6},{0,0,17,17,17,17,15},{0,0,17,17,17,10,4},{0,0,17,17,21,21,10},
{0,0,17,10,4,10,17},{0,0,17,17,15,1,14},{0,0,31,2,4,8,31},{6,8,8,16,8,8,6},
{4,4,4,4,4,4,4},{12,2,2,1,2,2,12},{0,8,21,2,0,0,0}
};

// Build an SDL_Texture atlas: 95 chars × 5px wide × 7px tall at 1× scale.
// At draw time we blit scaled copies.
static SDL_Texture* g_font_tex = NULL;
static void font_init(SDL_Renderer* rend) {
    if (g_font_tex) return;
    // 95 chars in a row: width=95*6, height=7
    const int AW = 95*6, AH = 7;
    SDL_Surface* s = SDL_CreateRGBSurfaceWithFormat(0, AW, AH, 32, SDL_PIXELFORMAT_RGBA32);
    SDL_FillRect(s, nullptr, 0x00000000);
    for (int ch = 0; ch < 95; ch++) {
        for (int row = 0; row < 7; row++) {
            uint8_t bits = kF[ch][row];
            for (int col = 0; col < 5; col++) {
                if (bits & (0x10 >> col)) {
                    SDL_Rect px = {ch*6 + col, row, 1, 1};
                    SDL_FillRect(s, &px, 0xFFFFFFFF);
                }
            }
        }
    }
    g_font_tex = SDL_CreateTextureFromSurface(rend, s);
    SDL_FreeSurface(s);
    SDL_SetTextureBlendMode(g_font_tex, SDL_BLENDMODE_BLEND);
}

static void draw_char(SDL_Renderer* rend, int x, int y, char c, Col col, int sc) {
    if (c < 0x20 || c > 0x7e) c = '?';
    int idx = (uint8_t)c - 0x20;
    SDL_SetTextureColorMod(g_font_tex, col.r, col.g, col.b);
    SDL_SetTextureAlphaMod(g_font_tex, col.a);
    SDL_Rect src = {idx*6, 0, 5, 7};
    SDL_Rect dst = {x, y, 5*sc, 7*sc};
    SDL_RenderCopy(rend, g_font_tex, &src, &dst);
}

static int draw_str(SDL_Renderer* rend, int x, int y, const char* s, Col col, int sc) {
    int ox = x;
    while (*s) {
        if (*s == '\n') { y += 8*sc; x = ox; }
        else { draw_char(rend, x, y, *s, col, sc); x += 6*sc; }
        s++;
    }
    return x;
}

static int str_w(const char* s, int sc) {
    int w = 0;
    while (*s) { if (*s != '\n') w += 6*sc; s++; }
    return w;
}

// ── Animated ocean background ─────────────────────────────────────────────────

static void draw_bg(SDL_Renderer* rend, int W, int H, float t) {
    // Deep gradient (approximated with horizontal bands)
    for (int y = 0; y < H; y++) {
        float v = (float)y / H;
        Uint8 r = (Uint8)(10  + v*8);
        Uint8 g = (Uint8)(22  + v*12);
        Uint8 b = (Uint8)(40  + v*20);
        SDL_SetRenderDrawColor(rend, r, g, b, 255);
        SDL_RenderDrawLine(rend, 0, y, W, y);
    }
    // Animated wave bands
    for (int i = 0; i < 4; i++) {
        float phase = t * 0.4f + i * 1.1f;
        int wy = H - 60 - i*22 + (int)(sinf(phase)*8);
        SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_BLEND);
        SDL_SetRenderDrawColor(rend, 29, 100, 140, 18 + i*8);
        for (int x = 0; x < W; x++) {
            int dy = (int)(sinf(x * 0.018f + phase)*6);
            SDL_Rect wr = {x, wy+dy, 1, 14-i*2};
            SDL_RenderFillRect(rend, &wr);
        }
        SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_NONE);
    }
    // Stars
    srand(42);
    for (int i = 0; i < 40; i++) {
        int sx = rand() % W, sy = rand() % (H/3);
        float blink = 0.5f + 0.5f*sinf(t*1.2f + i*0.7f);
        Uint8 a = (Uint8)(80 + 170*blink);
        SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_BLEND);
        SDL_SetRenderDrawColor(rend, 255, 240, 180, a);
        SDL_RenderDrawPoint(rend, sx, sy);
        SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_NONE);
    }
}

// ── Button helper ─────────────────────────────────────────────────────────────

struct Btn { int x,y,w,h; bool hovered; bool active; };

static bool btn_hit(const Btn& b, int mx, int my) {
    return mx >= b.x && mx < b.x+b.w && my >= b.y && my < b.y+b.h;
}

static void draw_btn(SDL_Renderer* rend, const Btn& b, const char* label,
                     Col bg, Col fg, int sc=2) {
    Col border = b.hovered ? C_GOLD : C_BORDER;
    // shadow
    SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_BLEND);
    SDL_SetRenderDrawColor(rend, 0,0,0, 60);
    for (int i = 1; i <= 3; i++) {
        SDL_Rect s={b.x+i, b.y+i, b.w, b.h};
        SDL_RenderFillRect(rend, &s);
    }
    SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_NONE);
    // fill
    Col fill_c = b.hovered ? Col{(Uint8)(bg.r+20),(Uint8)(bg.g+20),(Uint8)(bg.b+20),bg.a} : bg;
    if (b.active) fill_c = {(Uint8)(bg.r-20),(Uint8)(bg.g+30),(Uint8)(bg.b-20),bg.a};
    fill_rounded(rend, b.x, b.y, b.w, b.h, 8, fill_c);
    draw_rect(rend, b.x, b.y, b.w, b.h, border);
    // centred label
    int tw = str_w(label, sc);
    draw_str(rend, b.x + (b.w-tw)/2, b.y + (b.h - 7*sc)/2, label, fg, sc);
}

// ── Status dot ───────────────────────────────────────────────────────────────

static void draw_dot(SDL_Renderer* rend, int cx, int cy, int r, Col c) {
    set_col(rend, c);
    for (int y = -r; y <= r; y++)
        for (int x = -r; x <= r; x++)
            if (x*x + y*y <= r*r)
                SDL_RenderDrawPoint(rend, cx+x, cy+y);
}

// ── Input configuration and launcher controller discovery ─────────────────────

static constexpr int kInputControlCount = 20;
static const char* const kInputControlNames[kInputControlCount] = {
    "a", "b", "x", "y", "start", "z", "l", "r",
    "dpad_up", "dpad_down", "dpad_left", "dpad_right",
    "stick_up", "stick_down", "stick_left", "stick_right",
    "cstick_up", "cstick_down", "cstick_left", "cstick_right"
};
static const char* const kInputControlLabels[kInputControlCount] = {
    "A BUTTON", "B BUTTON", "X BUTTON", "Y BUTTON",
    "START", "Z", "L TRIGGER", "R TRIGGER",
    "D-PAD UP", "D-PAD DOWN", "D-PAD LEFT", "D-PAD RIGHT",
    "STICK UP", "STICK DOWN", "STICK LEFT", "STICK RIGHT",
    "C-STICK UP", "C-STICK DOWN", "C-STICK LEFT", "C-STICK RIGHT"
};

struct LauncherInputBindings {
    std::array<std::string, kInputControlCount> keyboard;
    std::array<std::string, kInputControlCount> gamepad;
    std::vector<std::string> top_level_options; // Preserve glyphs/stick_deadzone from input.toml.
};

static LauncherInputBindings default_launcher_input_bindings() {
    LauncherInputBindings b;
    b.keyboard = {{
        "Return|Z", "X|Backspace", "C", "V", "Space", "W", "Q", "E",
        "Up", "Down", "Left", "Right",
        "Up", "Down", "Left", "Right",
        "Up", "Down", "Left", "Right"
    }};
    b.gamepad = {{
        "A", "X", "B", "Y", "Start", "RB", "LT|LB", "RT",
        "D-pad Up", "D-pad Down", "D-pad Left", "D-pad Right",
        "Left Stick Up", "Left Stick Down", "Left Stick Left", "Left Stick Right",
        "Right Stick Up", "Right Stick Down", "Right Stick Left", "Right Stick Right"
    }};
    return b;
}

static std::string input_trim(std::string s) {
    const size_t first = s.find_first_not_of(" \t\r\n");
    if (first == std::string::npos) return {};
    const size_t last = s.find_last_not_of(" \t\r\n");
    return s.substr(first, last - first + 1);
}

static std::string input_parse_toml_value(std::string value) {
    value = input_trim(value);
    if (value.empty()) return {};
    if (value.front() == '"') {
        const size_t end = value.find_last_of('"');
        if (end == 0 || end == std::string::npos) return {};
        return value.substr(1, end - 1);
    }
    if (value.front() == '[') {
        std::string joined;
        size_t pos = 0;
        while ((pos = value.find('"', pos)) != std::string::npos) {
            const size_t end = value.find('"', pos + 1);
            if (end == std::string::npos) break;
            if (!joined.empty()) joined += '|';
            joined += value.substr(pos + 1, end - pos - 1);
            pos = end + 1;
        }
        return joined;
    }
    return {};
}

static void load_launcher_input_bindings(LauncherInputBindings& out) {
    out = default_launcher_input_bindings();
    char root[4096] = {};
    if (!launcher_get_game_data_root(root, static_cast<int>(sizeof(root)))) return;
    const std::filesystem::path path = std::filesystem::path(root) / "input.toml";
    std::ifstream file(path, std::ios::binary);
    if (!file) return;

    enum class Table { None, Keyboard, Gamepad };
    Table table = Table::None;
    std::string line;
    while (std::getline(file, line)) {
        line = input_trim(line);
        if (line.empty() || line[0] == '#') continue;
        if (line.front() == '[' && line.back() == ']') {
            const std::string name = input_trim(line.substr(1, line.size() - 2));
            table = name == "keyboard" ? Table::Keyboard :
                    name == "gamepad" ? Table::Gamepad : Table::None;
            continue;
        }
        const size_t equals = line.find('=');
        if (equals == std::string::npos) continue;
        const std::string key = input_trim(line.substr(0, equals));
        if (table == Table::None) {
            if (key == "glyphs" || key == "stick_deadzone") out.top_level_options.push_back(line);
            continue;
        }
        const std::string value = input_parse_toml_value(line.substr(equals + 1));
        for (int i = 0; i < kInputControlCount; ++i) {
            if (key != kInputControlNames[i]) continue;
            if (table == Table::Keyboard) out.keyboard[i] = value;
            else out.gamepad[i] = value;
            break;
        }
    }
}

static bool save_launcher_input_bindings(const LauncherInputBindings& b, std::string& error) {
    char root[4096] = {};
    if (!launcher_get_game_data_root(root, static_cast<int>(sizeof(root)))) {
        error = "The game-data folder is invalid.";
        return false;
    }
    std::error_code ec;
    std::filesystem::create_directories(root, ec);
    if (ec) {
        error = "Cannot create the game-data folder: " + ec.message();
        return false;
    }

    const std::filesystem::path target = std::filesystem::path(root) / "input.toml";
    const std::filesystem::path temporary = target.string() + ".tmp";
    std::ofstream file(temporary, std::ios::binary | std::ios::trunc);
    if (!file) {
        error = "Cannot write input.toml in the game-data folder.";
        return false;
    }

    file << "# Cruise Navigator controller and keyboard bindings\n";
    for (const std::string& option : b.top_level_options) file << option << "\n";
    file << "\n[keyboard]\n";
    for (int i = 0; i < kInputControlCount; ++i)
        file << kInputControlNames[i] << " = \"" << b.keyboard[i] << "\"\n";
    file << "\n[gamepad]\n";
    for (int i = 0; i < kInputControlCount; ++i)
        file << kInputControlNames[i] << " = \"" << b.gamepad[i] << "\"\n";
    file.close();
    if (!file) {
        error = "Writing input.toml failed.";
        std::filesystem::remove(temporary, ec);
        return false;
    }

#ifdef _WIN32
    if (!MoveFileExA(temporary.string().c_str(), target.string().c_str(),
                     MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        error = "Could not replace input.toml (Windows error " + std::to_string(GetLastError()) + ").";
        std::filesystem::remove(temporary, ec);
        return false;
    }
#else
    std::filesystem::rename(temporary, target, ec);
    if (ec) {
        error = "Could not replace input.toml: " + ec.message();
        std::filesystem::remove(temporary, ec);
        return false;
    }
#endif
    return true;
}

struct LauncherController {
    SDL_GameController* handle = nullptr;
    SDL_JoystickID instance = -1;
    std::string name;
};
static std::vector<LauncherController> s_launcher_controllers;
static int s_unmapped_joystick_count = 0;

static void close_launcher_controllers() {
    for (LauncherController& c : s_launcher_controllers)
        if (c.handle) SDL_GameControllerClose(c.handle);
    s_launcher_controllers.clear();
}

static bool open_launcher_controller(int device_index) {
    if (device_index < 0 || device_index >= SDL_NumJoysticks()) return false;
    if (!SDL_IsGameController(device_index)) return false;
    SDL_GameController* handle = SDL_GameControllerOpen(device_index);
    if (!handle) return false;
    SDL_Joystick* joystick = SDL_GameControllerGetJoystick(handle);
    if (!joystick) {
        SDL_GameControllerClose(handle);
        return false;
    }
    const SDL_JoystickID instance = SDL_JoystickInstanceID(joystick);
    for (const LauncherController& existing : s_launcher_controllers) {
        if (existing.instance == instance) {
            SDL_GameControllerClose(handle);
            return true;
        }
    }
    const char* name = SDL_GameControllerName(handle);
    s_launcher_controllers.push_back({handle, instance, name && *name ? name : "Game Controller"});
    cn_log(0, "Controller detected: %s", s_launcher_controllers.back().name.c_str());
    return true;
}

static void refresh_launcher_controllers() {
    close_launcher_controllers();
    s_unmapped_joystick_count = 0;
    const int count = SDL_NumJoysticks();
    for (int i = 0; i < count; ++i) {
        if (!SDL_IsGameController(i)) {
            ++s_unmapped_joystick_count;
            continue;
        }
        open_launcher_controller(i);
    }
    if (count == 0) cn_log(0, "No controller detected by the launcher.");
    else cn_log(0, "Controller scan complete: %d supported, %d without an SDL gamepad mapping.",
                static_cast<int>(s_launcher_controllers.size()), s_unmapped_joystick_count);
}

static void remove_launcher_controller(SDL_JoystickID instance) {
    for (size_t i = 0; i < s_launcher_controllers.size(); ++i) {
        if (s_launcher_controllers[i].instance != instance) continue;
        cn_log(1, "Controller disconnected: %s", s_launcher_controllers[i].name.c_str());
        SDL_GameControllerClose(s_launcher_controllers[i].handle);
        s_launcher_controllers.erase(s_launcher_controllers.begin() + static_cast<std::ptrdiff_t>(i));
        return;
    }
}

static const char* launcher_gamepad_button_name(Uint8 button) {
    switch (button) {
        case SDL_CONTROLLER_BUTTON_A: return "A";
        case SDL_CONTROLLER_BUTTON_B: return "B";
        case SDL_CONTROLLER_BUTTON_X: return "X";
        case SDL_CONTROLLER_BUTTON_Y: return "Y";
        case SDL_CONTROLLER_BUTTON_LEFTSHOULDER: return "LB";
        case SDL_CONTROLLER_BUTTON_RIGHTSHOULDER: return "RB";
        case SDL_CONTROLLER_BUTTON_START: return "Start";
        case SDL_CONTROLLER_BUTTON_BACK: return "Back";
        case SDL_CONTROLLER_BUTTON_LEFTSTICK: return "L3";
        case SDL_CONTROLLER_BUTTON_RIGHTSTICK: return "R3";
        case SDL_CONTROLLER_BUTTON_DPAD_UP: return "D-pad Up";
        case SDL_CONTROLLER_BUTTON_DPAD_DOWN: return "D-pad Down";
        case SDL_CONTROLLER_BUTTON_DPAD_LEFT: return "D-pad Left";
        case SDL_CONTROLLER_BUTTON_DPAD_RIGHT: return "D-pad Right";
        default: return nullptr;
    }
}

static const char* launcher_gamepad_axis_name(Uint8 axis, Sint16 value) {
    constexpr Sint16 threshold = 18000;
    if (axis == SDL_CONTROLLER_AXIS_TRIGGERLEFT && value > threshold) return "LT";
    if (axis == SDL_CONTROLLER_AXIS_TRIGGERRIGHT && value > threshold) return "RT";
    if (std::abs(static_cast<int>(value)) < threshold) return nullptr;
    switch (axis) {
        case SDL_CONTROLLER_AXIS_LEFTX: return value < 0 ? "Left Stick Left" : "Left Stick Right";
        case SDL_CONTROLLER_AXIS_LEFTY: return value < 0 ? "Left Stick Up" : "Left Stick Down";
        case SDL_CONTROLLER_AXIS_RIGHTX: return value < 0 ? "Right Stick Left" : "Right Stick Right";
        case SDL_CONTROLLER_AXIS_RIGHTY: return value < 0 ? "Right Stick Up" : "Right Stick Down";
        default: return nullptr;
    }
}

static Btn launcher_input_rebind_button(int control) {
    const int column = control / 10;
    const int row = control % 10;
    const int x = column == 0 ? 16 : 412;
    const int y = 170 + row * 31;
    return {x + 282, y + 1, 96, 27, false, false};
}

static std::string launcher_input_display_value(const std::string& value) {
    if (value.empty()) return "UNBOUND";
    if (value.size() <= 19) return value;
    return value.substr(0, 16) + "...";
}

// ── End input configuration helpers ───────────────────────────────────────────


// Preparation runs against the already-open launcher window; no second SDL window is created.
static bool prepare_disc_in_launcher(const char* disc_image,
                                     const char* game_root,
                                     SDL_Window* window,
                                     SDL_Renderer* renderer,
                                     char* error_out,
                                     int error_out_size);

// ── Launcher UI ───────────────────────────────────────────────────────────────

bool launcher_run(const char* default_path, char* out, int out_len) {
    if (!out || out_len < 2) return false;
    out[0] = 0;
    cfg_load();

    char iso[512] = {0};
    if (s_saved[0])         strncpy(iso, s_saved,       sizeof iso - 1);
    else if (default_path)  strncpy(iso, default_path,  sizeof iso - 1);
    bool iso_ok = iso[0] && readable(iso);

#ifdef _WIN32
    SDL_SetMainReady();
#endif
    if (SDL_Init(SDL_INIT_VIDEO | SDL_INIT_GAMECONTROLLER | SDL_INIT_JOYSTICK) < 0) {
        fprintf(stderr, "SDL_Init: %s\n", SDL_GetError()); return false;
    }

    const int W = 820, H = 560;
    SDL_Window* win = SDL_CreateWindow(
        "Cruise Navigator — Mario Party 7",
        SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED,
        W, H, SDL_WINDOW_SHOWN | SDL_WINDOW_ALLOW_HIGHDPI);
    if (!win) { SDL_QuitSubSystem(SDL_INIT_VIDEO); return false; }

    SDL_Renderer* rend = SDL_CreateRenderer(win, -1,
        SDL_RENDERER_ACCELERATED | SDL_RENDERER_PRESENTVSYNC);
    if (!rend) {
        // Fallback to software
        rend = SDL_CreateRenderer(win, -1, SDL_RENDERER_SOFTWARE);
    }
    if (!rend) { SDL_DestroyWindow(win); SDL_QuitSubSystem(SDL_INIT_VIDEO); return false; }
    SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_NONE);
    font_init(rend);
    SDL_GameControllerEventState(SDL_ENABLE);
    refresh_launcher_controllers();

    // Button layout
    const int BTN_W = 160, BTN_H = 34;
    const int LY = 286;
    Btn browse_btn = {W - 180, 112, BTN_W, BTN_H, false, false};
    Btn launch_btn = {W - 180, 153, BTN_W, BTN_H, false, false};
    Btn game_folder_btn = {W - 180, 201, BTN_W, BTN_H, false, false};
    Btn log_folder_btn = {W - 180, LY + 3, BTN_W, 28, false, false};
    Btn controls_btn = {W - 180, 238, BTN_W, BTN_H, false, false};

    Btn gamepad_tab_btn = {20, 94, 126, 28, false, false};
    Btn keyboard_tab_btn = {154, 94, 126, 28, false, false};
    Btn scan_controllers_btn = {W - 180, 94, BTN_W, 28, false, false};
    Btn back_controls_btn = {20, H - 46, 116, 28, false, false};
    Btn reset_controls_btn = {W - 180, H - 46, BTN_W, 28, false, false};
    bool show_controls = false;
    bool gamepad_tab = true;
    bool capture_active = false;
    bool capture_is_gamepad = true;
    int capture_control = -1;
    LauncherInputBindings input_bindings = default_launcher_input_bindings();
    std::string input_status = "Changes are saved to input.toml and apply next launch.";
    std::array<Btn, kInputControlCount> input_rebind_buttons{};
    for (int i = 0; i < kInputControlCount; ++i)
        input_rebind_buttons[i] = launcher_input_rebind_button(i);

    bool running = true, result = false;
    float anim = 0.0f;
    Uint32 last_tick = SDL_GetTicks();

    cn_log(0, "Cruise Navigator ready - portable mode");
    cn_log(0, "Game data folder: %s", s_game_folder);
    if (iso_ok)  cn_log(0, "Last disc: %s", iso);
    else         cn_log(0, "Select your Mario Party 7 disc image to begin");

    auto launch_selected_game = [&]() -> bool {
        char game_root[4096] = {};
        if (!launcher_get_game_data_root(game_root, static_cast<int>(sizeof(game_root)))) {
            cn_log(2, "The selected game-data folder path is too long or invalid.");
            return false;
        }

        const std::filesystem::path image_path(iso);
        const std::filesystem::path data_root(game_root);
        if (!mp7_disc_cache_is_current(image_path, data_root)) {
#ifdef _WIN32
            char message[4608] = {};
            std::snprintf(message, sizeof(message),
                          "Cruise Navigator needs to prepare Mario Party 7 game files.\\n\\n"
                          "Destination:\\n%s\\n\\n"
                          "Press OK to begin. The launcher will stay open and show the current file, "
                          "progress bar, and live log.",
                          game_root);
            HWND dialog_owner = GetActiveWindow();
            if (!dialog_owner) dialog_owner = GetForegroundWindow();
            cn_log(0, "Waiting for confirmation to prepare game data.");
            const int answer = MessageBoxA(dialog_owner, message, "Cruise Navigator - Prepare Game",
                                           MB_OKCANCEL | MB_ICONINFORMATION);
            SDL_RestoreWindow(win);
            SDL_ShowWindow(win);
            SDL_RaiseWindow(win);
            if (answer != IDOK) {
                cn_log(0, "Game-data preparation cancelled by user.");
                return false;
            }
            cn_log(0, "Preparation confirmed; keeping launcher window active.");
#endif
        }

        char error[4096] = {};
        if (!prepare_disc_in_launcher(iso, game_root, win, rend, error, static_cast<int>(sizeof(error)))) {
            if (error[0]) {
                cn_log(2, "Game-data preparation failed: %s", error);
            } else {
                cn_log(0, "Returned to launcher without starting the game.");
            }
            return false;
        }

        strncpy(s_saved, iso, sizeof(s_saved) - 1);
        s_saved[sizeof(s_saved) - 1] = 0;
        cfg_save_config();
        cn_log(0, "Game data ready. Starting Mario Party 7...");
        return true;
    };

    while (running) {
        Uint32 now = SDL_GetTicks();
        anim += (now - last_tick) * 0.001f;
        last_tick = now;

        int mx, my;
        SDL_GetMouseState(&mx, &my);
        browse_btn.hovered = btn_hit(browse_btn, mx, my);
        launch_btn.hovered = iso_ok && btn_hit(launch_btn, mx, my);
        game_folder_btn.hovered = btn_hit(game_folder_btn, mx, my);
        log_folder_btn.hovered = btn_hit(log_folder_btn, mx, my);
        controls_btn.hovered = btn_hit(controls_btn, mx, my);
        gamepad_tab_btn.hovered = btn_hit(gamepad_tab_btn, mx, my);
        keyboard_tab_btn.hovered = btn_hit(keyboard_tab_btn, mx, my);
        scan_controllers_btn.hovered = btn_hit(scan_controllers_btn, mx, my);
        back_controls_btn.hovered = btn_hit(back_controls_btn, mx, my);
        reset_controls_btn.hovered = btn_hit(reset_controls_btn, mx, my);
        for (int i = 0; i < kInputControlCount; ++i)
            input_rebind_buttons[i].hovered = btn_hit(input_rebind_buttons[i], mx, my);

        SDL_Event e;
        while (SDL_PollEvent(&e)) {
            if (e.type == SDL_QUIT) {
                running = false;
                continue;
            }
            if (e.type == SDL_CONTROLLERDEVICEADDED) {
                open_launcher_controller(e.cdevice.which);
            } else if (e.type == SDL_CONTROLLERDEVICEREMOVED) {
                remove_launcher_controller(e.cdevice.which);
            }

            if (show_controls) {
                if (capture_active) {
                    if (e.type == SDL_KEYDOWN && e.key.keysym.scancode == SDL_SCANCODE_ESCAPE) {
                        capture_active = false;
                        capture_control = -1;
                        input_status = "Binding capture cancelled.";
                        continue;
                    }
                    if (capture_is_gamepad && e.type == SDL_CONTROLLERBUTTONDOWN) {
                        const char* name = launcher_gamepad_button_name(e.cbutton.button);
                        if (name && capture_control >= 0) {
                            const std::string previous = input_bindings.gamepad[capture_control];
                            input_bindings.gamepad[capture_control] = name;
                            std::string error;
                            if (save_launcher_input_bindings(input_bindings, error)) {
                                input_status = std::string(kInputControlLabels[capture_control]) + " bound to " + name + ".";
                            } else {
                                input_bindings.gamepad[capture_control] = previous;
                                input_status = "Save failed: " + error;
                            }
                            capture_active = false;
                            capture_control = -1;
                        }
                        continue;
                    }
                    if (capture_is_gamepad && e.type == SDL_CONTROLLERAXISMOTION) {
                        const char* name = launcher_gamepad_axis_name(e.caxis.axis, e.caxis.value);
                        if (name && capture_control >= 0) {
                            const std::string previous = input_bindings.gamepad[capture_control];
                            input_bindings.gamepad[capture_control] = name;
                            std::string error;
                            if (save_launcher_input_bindings(input_bindings, error)) {
                                input_status = std::string(kInputControlLabels[capture_control]) + " bound to " + name + ".";
                            } else {
                                input_bindings.gamepad[capture_control] = previous;
                                input_status = "Save failed: " + error;
                            }
                            capture_active = false;
                            capture_control = -1;
                        }
                        continue;
                    }
                    if (!capture_is_gamepad && e.type == SDL_KEYDOWN && !e.key.repeat) {
                        const SDL_Scancode scancode = e.key.keysym.scancode;
                        if (scancode != SDL_SCANCODE_UNKNOWN &&
                            scancode != SDL_SCANCODE_F1 && scancode != SDL_SCANCODE_F10 &&
                            capture_control >= 0) {
                            const char* name = SDL_GetScancodeName(scancode);
                            if (name && *name) {
                                const std::string previous = input_bindings.keyboard[capture_control];
                                input_bindings.keyboard[capture_control] = name;
                                std::string error;
                                if (save_launcher_input_bindings(input_bindings, error)) {
                                    input_status = std::string(kInputControlLabels[capture_control]) + " bound to " + name + ".";
                                } else {
                                    input_bindings.keyboard[capture_control] = previous;
                                    input_status = "Save failed: " + error;
                                }
                                capture_active = false;
                                capture_control = -1;
                            }
                        }
                        continue;
                    }
                } else {
                    if (e.type == SDL_KEYDOWN && e.key.keysym.scancode == SDL_SCANCODE_ESCAPE) {
                        show_controls = false;
                        continue;
                    }
                    if (e.type == SDL_MOUSEBUTTONDOWN && e.button.button == SDL_BUTTON_LEFT) {
                        if (btn_hit(back_controls_btn, e.button.x, e.button.y)) {
                            show_controls = false;
                        } else if (btn_hit(gamepad_tab_btn, e.button.x, e.button.y)) {
                            gamepad_tab = true;
                            input_status = "Select a control and press a controller button or move a stick.";
                        } else if (btn_hit(keyboard_tab_btn, e.button.x, e.button.y)) {
                            gamepad_tab = false;
                            input_status = "Select a control and press the keyboard key to assign.";
                        } else if (btn_hit(scan_controllers_btn, e.button.x, e.button.y)) {
                            refresh_launcher_controllers();
                        } else if (btn_hit(reset_controls_btn, e.button.x, e.button.y)) {
                            const std::vector<std::string> preserved_options = input_bindings.top_level_options;
                            input_bindings = default_launcher_input_bindings();
                            input_bindings.top_level_options = preserved_options;
                            std::string error;
                            if (save_launcher_input_bindings(input_bindings, error))
                                input_status = "Default keyboard and controller bindings restored.";
                            else
                                input_status = "Save failed: " + error;
                        } else {
                            for (int i = 0; i < kInputControlCount; ++i) {
                                if (!btn_hit(input_rebind_buttons[i], e.button.x, e.button.y)) continue;
                                capture_active = true;
                                capture_is_gamepad = gamepad_tab;
                                capture_control = i;
                                input_status = std::string("Waiting for ") +
                                    (gamepad_tab ? "a controller input for " : "a keyboard key for ") +
                                    kInputControlLabels[i] + "...";
                                break;
                            }
                        }
                    }
                }
                continue;
            }

            switch (e.type) {
            case SDL_KEYDOWN:
                if (e.key.keysym.sym == SDLK_ESCAPE) { running = false; }
                else if (e.key.keysym.sym == SDLK_RETURN || e.key.keysym.sym == SDLK_KP_ENTER) {
                    if (iso_ok && launch_selected_game()) { result = true; running = false; }
                }
                else if (e.key.keysym.sym == SDLK_b || e.key.keysym.sym == SDLK_o)
                    goto do_browse;
                else if (e.key.keysym.sym == SDLK_c) {
                    load_launcher_input_bindings(input_bindings);
                    show_controls = true;
                }
                break;
            case SDL_MOUSEBUTTONDOWN:
                if (e.button.button == SDL_BUTTON_LEFT) {
                    if (btn_hit(browse_btn, e.button.x, e.button.y)) {
                        do_browse:
                        if (open_dialog(iso, sizeof iso)) {
                            iso_ok = readable(iso);
                            cn_log(iso_ok?0:2, iso_ok?"Disc selected: %s":"Cannot read: %s", iso);
                        }
                    } else if (iso_ok && btn_hit(launch_btn, e.button.x, e.button.y)) {
                        if (launch_selected_game()) { result = true; running = false; }
                    } else if (btn_hit(game_folder_btn, e.button.x, e.button.y)) {
#ifdef _WIN32
                        char selected_folder[1024] = {};
                        if (choose_game_folder(selected_folder, sizeof(selected_folder))) {
                            strncpy(s_game_folder, selected_folder, sizeof(s_game_folder) - 1);
                            s_game_folder[sizeof(s_game_folder) - 1] = 0;
                            s_game_folder_portable = false;
                            cfg_save_config();
                            cn_log(0, "Game data folder changed to: %s", s_game_folder);
                        }
#else
                        cn_log(1, "Game data folder selection is currently supported on Windows builds.");
#endif
                    } else if (btn_hit(controls_btn, e.button.x, e.button.y)) {
                        load_launcher_input_bindings(input_bindings);
                        refresh_launcher_controllers();
                        gamepad_tab = true;
                        show_controls = true;
                        input_status = "Select a control and press a controller button or move a stick.";
                    } else if (btn_hit(log_folder_btn, e.button.x, e.button.y)) {
#ifdef _WIN32
                        char selected_folder[MAX_PATH] = {};
                        if (choose_log_folder(selected_folder, sizeof(selected_folder))) {
                            char error[512] = {};
                            if (apply_runtime_log_folder(selected_folder, error, sizeof(error))) {
                                strncpy(s_log_folder, selected_folder, sizeof(s_log_folder) - 1);
                                cfg_save_config();
                                cn_log(0, "Diagnostic output folder: %s", s_log_folder);
                            } else {
                                cn_log(2, "Could not use diagnostic folder: %s", error);
                                MessageBoxA(win ? GetActiveWindow() : NULL, error,
                                            "Cruise Navigator log folder",
                                            MB_OK | MB_ICONERROR);
                            }
                        }
#else
                        cn_log(1, "Log folder selection is currently supported on Windows builds.");
#endif
                    }
                }
                break;
            }
        }

        if (show_controls) {
            draw_bg(rend, W, H, anim);
            fill_rect(rend, 0, 0, W, 5, C_GOLD);
            SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_BLEND);
            SDL_SetRenderDrawColor(rend, C_PANEL.r, C_PANEL.g, C_PANEL.b, 225);
            SDL_Rect header = {0, 5, W, 70};
            SDL_RenderFillRect(rend, &header);
            SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_NONE);
            draw_str(rend, 24, 18, "INPUT CONFIGURATION", C_GOLD, 3);
            draw_str(rend, 24, 50, "Controller and keyboard bindings for Mario Party 7", C_DIM, 1);

            SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_BLEND);
            SDL_SetRenderDrawColor(rend, 8, 18, 34, 220);
            SDL_Rect panel = {12, 82, W - 24, H - 140};
            SDL_RenderFillRect(rend, &panel);
            SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_NONE);
            draw_rect(rend, 12, 82, W - 24, H - 140, C_BORDER);

            draw_btn(rend, gamepad_tab_btn, "GAMEPAD", gamepad_tab ? C_TEAL : C_PANEL,
                     gamepad_tab ? C_DARK : C_WHITE, 1);
            draw_btn(rend, keyboard_tab_btn, "KEYBOARD", !gamepad_tab ? C_TEAL : C_PANEL,
                     !gamepad_tab ? C_DARK : C_WHITE, 1);
            draw_btn(rend, scan_controllers_btn, "SCAN CONTROLLERS", C_PANEL, C_WHITE, 1);

            char device_line[180] = {};
            if (!s_launcher_controllers.empty()) {
                std::snprintf(device_line, sizeof(device_line), "CONNECTED: %s",
                              s_launcher_controllers.front().name.c_str());
                if (s_launcher_controllers.size() > 1) {
                    char extra[48] = {};
                    std::snprintf(extra, sizeof(extra), "  (+%d more)", int(s_launcher_controllers.size()) - 1);
                    std::strncat(device_line, extra, sizeof(device_line) - std::strlen(device_line) - 1);
                }
            } else if (s_unmapped_joystick_count > 0) {
                std::snprintf(device_line, sizeof(device_line),
                              "FOUND %d JOYSTICK(S), BUT SDL2 HAS NO GAMEPAD MAPPING FOR THEM",
                              s_unmapped_joystick_count);
            } else {
                std::snprintf(device_line, sizeof(device_line), "NO SUPPORTED CONTROLLER DETECTED - CONNECT ONE AND SCAN");
            }
            draw_str(rend, 22, 130, device_line, s_launcher_controllers.empty() ? C_WARN : C_GREEN, 1);

            draw_str(rend, 24, 151, "GAMECUBE CONTROL", C_TEAL, 1);
            draw_str(rend, 174, 151, "CURRENT BINDING", C_TEAL, 1);
            draw_str(rend, 306, 151, "ACTION", C_TEAL, 1);
            draw_str(rend, 420, 151, "GAMECUBE CONTROL", C_TEAL, 1);
            draw_str(rend, 570, 151, "CURRENT BINDING", C_TEAL, 1);
            draw_str(rend, 702, 151, "ACTION", C_TEAL, 1);

            for (int i = 0; i < kInputControlCount; ++i) {
                const Btn& button = input_rebind_buttons[i];
                const int column_x = (i / 10 == 0) ? 16 : 412;
                const int row_y = 170 + (i % 10) * 31;
                fill_rect(rend, column_x, row_y, 382, 29,
                          capture_active && capture_control == i ? Col{75, 62, 24, 245} : Col{12, 27, 48, 220});
                draw_rect(rend, column_x, row_y, 382, 29, C_BORDER);
                draw_str(rend, column_x + 8, row_y + 10, kInputControlLabels[i], C_WHITE, 1);
                const std::string& binding = gamepad_tab ? input_bindings.gamepad[i] : input_bindings.keyboard[i];
                const std::string shown = launcher_input_display_value(binding);
                draw_str(rend, column_x + 126, row_y + 10, shown.c_str(), binding.empty() ? C_WARN : C_DIM, 1);
                draw_btn(rend, button, capture_active && capture_control == i ? "WAITING" : "REMAP",
                         capture_active && capture_control == i ? C_WARN : C_PANEL,
                         capture_active && capture_control == i ? C_DARK : C_WHITE, 1);
            }

            draw_str(rend, 22, 492, input_status.c_str(), capture_active ? C_WARN : C_GOLD, 1);
            draw_str(rend, 22, 505, "Changes are saved to MP7/input.toml and apply the next time you launch the game.", C_DIM, 1);
            draw_btn(rend, back_controls_btn, "BACK", C_PANEL, C_WHITE, 1);
            draw_btn(rend, reset_controls_btn, "RESET DEFAULTS", C_PANEL, C_WHITE, 1);
            SDL_RenderPresent(rend);
            continue;
        }

        // ── Draw ────────────────────────────────────────────────────────────
        draw_bg(rend, W, H, anim);

        // Gold top rail
        fill_rect(rend, 0, 0, W, 5, C_GOLD);

        // ── Header panel ──
        SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_BLEND);
        SDL_SetRenderDrawColor(rend, C_PANEL.r, C_PANEL.g, C_PANEL.b, 220);
        SDL_Rect hdr_r = {0, 5, W, 70};
        SDL_RenderFillRect(rend, &hdr_r);
        SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_NONE);

        // Animated star
        float pulse = 0.85f + 0.15f*sinf(anim*2.2f);
        Col star_col = {(Uint8)(245*pulse), (Uint8)(200*pulse), (Uint8)(66*pulse), 255};
        draw_str(rend, 16, 14, "*", star_col, 4);

        // Title - large
        draw_str(rend, 72, 14, "Cruise Navigator", C_GOLD, 3);
        draw_str(rend, 72, 46, "Mario Party 7 Recompiled  |  GP7E01  |  v0.1-alpha", C_DIM, 1);
        draw_str(rend, W - 112, 18, "PORTABLE", C_GREEN, 1);

        // ── ROM Panel ──
        SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_BLEND);
        SDL_SetRenderDrawColor(rend, 16, 32, 60, 210);
        SDL_Rect rom_r = {12, 88, W-24, 160};
        SDL_RenderFillRect(rend, &rom_r);
        SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_NONE);
        draw_rect(rend, 12, 88, W-24, 136, C_BORDER);
        draw_str(rend, 24, 97, "GAME DISC", C_TEAL, 1);

        // Path display
        SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_BLEND);
        SDL_SetRenderDrawColor(rend, 5, 12, 25, 180);
        SDL_Rect path_r = {24, 112, W - 24 - BTN_W - 32, 28};
        SDL_RenderFillRect(rend, &path_r);
        draw_rect(rend, 24, 112, W - 24 - BTN_W - 32, 28,
                  iso_ok ? Col{40,120,70,255} : C_BORDER);
        SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_NONE);

        // Truncate path display to fit
        char disp[128] = {0};
        if (iso[0]) {
            const char* base = iso;
            // Show filename only if path is long
            const char* sl = strrchr(iso, '\\');
            const char* sl2 = strrchr(iso, '/');
            if (sl2 > sl) sl = sl2;
            if (sl) base = sl + 1;
            snprintf(disp, sizeof disp, "%s", base);
        } else {
            snprintf(disp, sizeof disp, "No disc image selected...");
        }
        draw_str(rend, 32, 119, disp, iso_ok ? C_GREEN : C_DIM, 1);

        // Disc status and launch action
        draw_dot(rend, 36, 165, 5, iso_ok ? C_GREEN : C_RED);
        draw_str(rend, 46, 160, iso_ok
            ? "Ready  -  GP7E01 (Mario Party 7, USA)"
            : "Select a raw .iso or .gcm file",
            iso_ok ? C_GREEN : C_WARN, 1);

        // The selected folder is the portable data root; game_files is created inside it.
        draw_str(rend, 24, 189, "GAME DATA LOCATION", C_TEAL, 1);
        draw_str(rend, 164, 189, "(game_files will be created inside)", C_DIM, 1);
        SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_BLEND);
        SDL_SetRenderDrawColor(rend, 5, 12, 25, 180);
        SDL_Rect game_folder_r = {24, 204, W - 24 - BTN_W - 32, 30};
        SDL_RenderFillRect(rend, &game_folder_r);
        draw_rect(rend, game_folder_r.x, game_folder_r.y, game_folder_r.w, game_folder_r.h, C_BORDER);
        SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_NONE);

        char folder_disp[112] = {};
        const size_t folder_len = strlen(s_game_folder);
        if (folder_len > 92) {
            snprintf(folder_disp, sizeof(folder_disp), "...%s", s_game_folder + folder_len - 89);
        } else {
            snprintf(folder_disp, sizeof(folder_disp), "%s", s_game_folder);
        }
        draw_str(rend, 32, 214, folder_disp, C_WHITE, 1);

        // Buttons
        draw_btn(rend, browse_btn, "Browse...", C_PANEL, C_WHITE, 2);
        Col lc = iso_ok ? C_GREEN : C_BORDER;
        Col lf = iso_ok ? C_DARK  : C_DIM;
        draw_btn(rend, launch_btn, iso_ok ? "Launch!" : "No disc", lc, lf, 2);
        draw_btn(rend, game_folder_btn, "CHOOSE FOLDER", C_PANEL, C_WHITE, 1);
        draw_btn(rend, controls_btn, "CONTROLS", C_TEAL, C_DARK, 1);

        // ── Log panel ──
        SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_BLEND);
        SDL_SetRenderDrawColor(rend, 5, 12, 25, 200);
        SDL_Rect log_r = {12, LY, W-24, H - LY - 42};
        SDL_RenderFillRect(rend, &log_r);
        SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_NONE);
        draw_rect(rend, 12, LY, W-24, H - LY - 42, C_BORDER);
        draw_str(rend, 24, LY+8, "LOG OUTPUT:", C_DIM, 1);

        char log_folder_label[128] = {};
        const char* log_folder_display = s_log_folder[0] ? s_log_folder : "Default (beside EXE)";
        const char* folder_slash = strrchr(log_folder_display, '\\');
        const char* folder_slash2 = strrchr(log_folder_display, '/');
        if (folder_slash2 && (!folder_slash || folder_slash2 > folder_slash)) folder_slash = folder_slash2;
        const char* folder_name = folder_slash ? folder_slash + 1 : log_folder_display;
        snprintf(log_folder_label, sizeof(log_folder_label), "%s", folder_name);
        if (strlen(folder_name) > 70) {
            strcpy(log_folder_label + 67, "...");
        }
        draw_str(rend, 112, LY+8, log_folder_label, C_GOLD, 1);
        draw_btn(rend, log_folder_btn, "CHANGE FOLDER", C_PANEL, C_WHITE, 1);

        const int LPAD = 24, LLINE = 12;
        int ly_start = LY + 36;
        int max_lines = (H - LY - 42 - 36) / LLINE;
        int from = s_log_n > max_lines ? s_log_n - max_lines : 0;
        for (int i = from; i < s_log_n; i++) {
            const CnLine* ll = &s_log[i % CN_LOG_MAX];
            Col lc2 = C_DIM;
            if (ll->level == 2)             lc2 = C_RED;
            else if (ll->level == 1)        lc2 = C_WARN;
            else if (strstr(ll->text,"OK")) lc2 = C_GREEN;
            else if (strstr(ll->text,"[OS]")) lc2 = {176,122,252,255};
            int lx = ly_start + (i - from) * LLINE;
            if (lx + 7 > H - 42) break;
            draw_str(rend, LPAD, lx, ll->text, lc2, 1);
        }

        // ── Bottom hint bar ──
        SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_BLEND);
        SDL_SetRenderDrawColor(rend, 8, 18, 36, 230);
        SDL_Rect bot_r = {0, H-36, W, 36};
        SDL_RenderFillRect(rend, &bot_r);
        SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_NONE);
        draw_str(rend, 16, H-26, "[B] Browse   [Enter] Launch   [C] Controls   [Esc] Quit", C_DIM, 1);
        // Version right-aligned
        const char* ver = "Cruise Navigator v0.1";
        draw_str(rend, W - str_w(ver, 1) - 16, H-26, ver, C_BORDER, 1);

        SDL_RenderPresent(rend);
    }

    if (g_font_tex) { SDL_DestroyTexture(g_font_tex); g_font_tex = NULL; }
    close_launcher_controllers();
    SDL_DestroyRenderer(rend);
    SDL_DestroyWindow(win);
    SDL_QuitSubSystem(SDL_INIT_GAMECONTROLLER | SDL_INIT_JOYSTICK | SDL_INIT_VIDEO);

    if (result && iso[0]) {
        strncpy(out, iso, out_len-1); out[out_len-1] = 0;
        strncpy(s_saved, out, sizeof(s_saved) - 1);
        cfg_save_config();
        cn_log(0, "Launching: %s", out);
    }
    return result;
}


// ── First-run disc preparation progress window ────────────────────────────────

struct DiscProgressView {
    SDL_Window* window = nullptr;
    SDL_Renderer* renderer = nullptr;
    bool finished = false;
    bool failed = false;
    Uint32 last_tick = 0;
    float animation = 0.0f;
    uint64_t bytes_completed = 0;
    uint64_t bytes_total = 0;
    size_t files_completed = 0;
    size_t files_total = 0;
    std::string stage = "Starting";
    std::string current_file;
    std::string last_logged_stage;
    std::string last_logged_file;
    std::string error;
};

struct DiscPreparationShared {
    std::mutex mutex;
    bool done = false;
    bool succeeded = false;
    bool extracted_now = false;
    uint64_t bytes_completed = 0;
    uint64_t bytes_total = 0;
    size_t files_completed = 0;
    size_t files_total = 0;
    std::string stage = "Starting";
    std::string current_file;
    std::string error;
};

static void render_disc_progress(DiscProgressView& view) {
    if (!view.renderer) return;

    const int W = 820, H = 560;
    const Uint32 now = SDL_GetTicks();
    if (view.last_tick) view.animation += (now - view.last_tick) * 0.001f;
    view.last_tick = now;

    SDL_Renderer* rend = view.renderer;
    draw_bg(rend, W, H, view.animation);
    fill_rect(rend, 0, 0, W, 5, C_GOLD);

    SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_BLEND);
    SDL_SetRenderDrawColor(rend, C_PANEL.r, C_PANEL.g, C_PANEL.b, 225);
    SDL_Rect header = {0, 5, W, 76};
    SDL_RenderFillRect(rend, &header);
    SDL_SetRenderDrawBlendMode(rend, SDL_BLENDMODE_NONE);

    draw_str(rend, 24, 18, "CRUISE NAVIGATOR", C_GOLD, 2);
    draw_str(rend, 24, 48, "PREPARING MARIO PARTY 7", C_WHITE, 1);
    draw_str(rend, W - 130, 28, view.failed ? "FAILED" : (view.finished ? "READY" : "WORKING"),
             view.failed ? C_RED : C_GREEN, 1);

    fill_rounded(rend, 18, 96, W - 36, 154, 10, C_PANEL);
    draw_rect(rend, 18, 96, W - 36, 154, C_BORDER);
    draw_str(rend, 34, 112, "CURRENT OPERATION", C_TEAL, 1);

    char stage_text[160] = {};
    std::snprintf(stage_text, sizeof(stage_text), "%s", view.stage.c_str());
    draw_str(rend, 34, 132, stage_text, view.failed ? C_RED : C_WHITE, 2);

    draw_str(rend, 34, 169, "CURRENT FILE", C_DIM, 1);
    char file_text[116] = {};
    if (view.current_file.size() > 108) {
        std::snprintf(file_text, sizeof(file_text), "...%s",
                      view.current_file.c_str() + view.current_file.size() - 105);
    } else {
        std::snprintf(file_text, sizeof(file_text), "%s",
                      view.current_file.empty() ? "Preparing disc file table..." : view.current_file.c_str());
    }
    draw_str(rend, 34, 185, file_text, C_WHITE, 1);

    double ratio = 0.0;
    if (view.bytes_total > 0) {
        ratio = static_cast<double>(view.bytes_completed) / static_cast<double>(view.bytes_total);
    } else if (view.files_total > 0) {
        ratio = static_cast<double>(view.files_completed) / static_cast<double>(view.files_total);
    } else if (view.finished && !view.failed) {
        ratio = 1.0;
    }
    if (ratio < 0.0) ratio = 0.0;
    if (ratio > 1.0) ratio = 1.0;
    const unsigned percent = static_cast<unsigned>(ratio * 100.0);

    fill_rounded(rend, 24, 270, W - 48, 30, 8, C_DARK);
    draw_rect(rend, 24, 270, W - 48, 30, C_BORDER);
    const int bar_width = static_cast<int>((W - 52) * ratio);
    if (bar_width > 0) fill_rect(rend, 26, 272, bar_width, 26, C_TEAL);

    char progress_text[256] = {};
    const double copied_mb = static_cast<double>(view.bytes_completed) / (1024.0 * 1024.0);
    const double total_mb = static_cast<double>(view.bytes_total) / (1024.0 * 1024.0);
    std::snprintf(progress_text, sizeof(progress_text),
                  "%u%%   |   %.1f / %.1f MB   |   %zu / %zu files",
                  percent, copied_mb, total_mb, view.files_completed, view.files_total);
    draw_str(rend, 28, 310, progress_text, C_GOLD, 1);

    fill_rounded(rend, 18, 344, W - 36, 166, 10, C_DARK);
    draw_rect(rend, 18, 344, W - 36, 166, C_BORDER);
    draw_str(rend, 32, 356, "LIVE LOG", C_TEAL, 1);

    const int visible = 10;
    const int start = s_log_head >= visible ? s_log_head - visible : 0;
    int drawn = 0;
    for (int index = start; index < s_log_head && drawn < visible; ++index) {
        const CnLine* line = &s_log[index % CN_LOG_MAX];
        Col color = C_DIM;
        if (line->level == 2) color = C_RED;
        else if (line->level == 1) color = C_WARN;
        draw_str(rend, 32, 376 + drawn * 12, line->text, color, 1);
        ++drawn;
    }
    if (drawn == 0) draw_str(rend, 32, 376, "Waiting for disc preparation...", C_DIM, 1);

    const char* hint = view.failed
        ? "Preparation failed - press Enter to return to launcher."
        : (view.finished
            ? "Preparation complete - press ENTER to launch, ESC to return."
            : "Preparing game data - the launcher will remain open.");
    draw_str(rend, 22, H - 26, hint, view.failed ? C_RED : C_DIM, 1);
    SDL_RenderPresent(rend);
}

static void update_disc_progress(void* user_data,
                                 const char* stage,
                                 uint64_t completed_bytes,
                                 uint64_t total_bytes,
                                 size_t completed_files,
                                 size_t total_files,
                                 const char* current_file) {
    DiscPreparationShared* shared = static_cast<DiscPreparationShared*>(user_data);
    if (!shared) return;

    // The worker thread only copies progress data. All SDL drawing and event
    // handling stays on the launcher's main/UI thread.
    std::lock_guard<std::mutex> lock(shared->mutex);
    shared->stage = stage ? stage : "Preparing game data";
    shared->bytes_completed = completed_bytes;
    shared->bytes_total = total_bytes;
    shared->files_completed = completed_files;
    shared->files_total = total_files;
    shared->current_file = current_file ? current_file : "";
}

static void copy_progress_state(DiscProgressView& view, DiscPreparationShared& shared) {
    std::lock_guard<std::mutex> lock(shared.mutex);
    view.stage = shared.stage;
    view.bytes_completed = shared.bytes_completed;
    view.bytes_total = shared.bytes_total;
    view.files_completed = shared.files_completed;
    view.files_total = shared.files_total;
    view.current_file = shared.current_file;
}

static bool prepare_disc_in_launcher(const char* disc_image,
                                     const char* game_root,
                                     SDL_Window* window,
                                     SDL_Renderer* renderer,
                                     char* error_out,
                                     int error_out_size) {
    if (error_out && error_out_size > 0) error_out[0] = 0;
    if (!disc_image || !disc_image[0] || !game_root || !game_root[0] || !window || !renderer) {
        if (error_out && error_out_size > 0) {
            std::snprintf(error_out, static_cast<size_t>(error_out_size),
                          "The disc image, destination, or launcher window is missing.");
        }
        return false;
    }

    const std::filesystem::path image_path(disc_image);
    const std::filesystem::path data_root(game_root);
    const bool already_prepared = mp7_disc_cache_is_current(image_path, data_root);

    DiscProgressView view;
    view.window = window;
    view.renderer = renderer;
    view.last_tick = SDL_GetTicks();

    bool succeeded = already_prepared;
    bool extracted_now = false;
    std::string preparation_error;

    if (already_prepared) {
        cn_log(0, "Game-data cache is already prepared: %s", game_root);
        view.stage = "Game data already prepared";
        view.bytes_completed = 1;
        view.bytes_total = 1;
        view.files_completed = 1;
        view.files_total = 1;
        view.current_file = "Cached game files are ready.";
    } else {
        DiscPreparationShared shared;
    SDL_SetWindowTitle(window, "Cruise Navigator - Preparing Mario Party 7");
    cn_log(0, "Preparing Mario Party 7 game files from: %s", disc_image);
    cn_log(0, "Destination: %s", game_root);

    std::thread worker([&]() {
        bool extracted = false;
        std::string error;
        bool succeeded = false;
        try {
            succeeded = mp7_prepare_disc_files(image_path, data_root, &extracted,
                                               &error, update_disc_progress, &shared);
        } catch (const std::exception& exception) {
            error = std::string("Unexpected error during disc preparation: ") + exception.what();
        } catch (...) {
            error = "Unknown exception during disc preparation.";
        }

        {
            std::lock_guard<std::mutex> lock(shared.mutex);
            shared.succeeded = succeeded;
            shared.extracted_now = extracted;
            shared.error = error;
            shared.done = true;
            if (!succeeded && shared.stage != "Preparation failed") {
                shared.stage = "Preparation failed";
                shared.current_file = error;
            }
            if (succeeded) {
                shared.stage = "Preparation complete";
                shared.bytes_completed = shared.bytes_total;
                shared.files_completed = shared.files_total;
                shared.current_file = extracted
                    ? "Game files are ready. Starting Mario Party 7..."
                    : "Existing game-data cache is ready.";
            }
        }
    });

    while (true) {
        SDL_Event event;
        while (SDL_PollEvent(&event)) {
            if (event.type == SDL_QUIT ||
                (event.type == SDL_WINDOWEVENT && event.window.event == SDL_WINDOWEVENT_CLOSE)) {
                // Do not destroy the launcher while the background operation owns
                // the preparation state. Finish the task and then return control.
            }
        }

        copy_progress_state(view, shared);
        if (view.stage != view.last_logged_stage) {
            cn_log(0, "[prepare] %s", view.stage.c_str());
            view.last_logged_stage = view.stage;
        }
        if (!view.current_file.empty() && view.current_file != view.last_logged_file &&
            (view.files_completed == 0 || view.files_completed % 25 == 0 ||
             view.files_completed == view.files_total)) {
            cn_log(0, "[disc] %s (%zu/%zu)", view.current_file.c_str(),
                   view.files_completed, view.files_total);
            view.last_logged_file = view.current_file;
        }

        render_disc_progress(view);
        bool done = false;
        {
            std::lock_guard<std::mutex> lock(shared.mutex);
            done = shared.done;
        }
        // A Windows exception can terminate the worker thread without unwinding
        // through its C++ lambda (for example, a stack overflow). Detect that
        // case so the launcher does not wait forever for shared.done.
        if (!done && WaitForSingleObject(worker.native_handle(), 0) == WAIT_OBJECT_0) {
            std::lock_guard<std::mutex> lock(shared.mutex);
            if (!shared.done) {
                shared.succeeded = false;
                shared.error =
                    "The disc-preparation worker stopped unexpectedly. Check crash/runtime.log for details.";
                shared.stage = "Preparation worker stopped";
                shared.current_file = shared.error;
                shared.done = true;
            }
            done = true;
        }
        if (done) break;
        SDL_Delay(16);
    }

    worker.join();
    {
        std::lock_guard<std::mutex> lock(shared.mutex);
        succeeded = shared.succeeded;
        extracted_now = shared.extracted_now;
        preparation_error = shared.error;
        view.stage = shared.stage;
        view.bytes_completed = shared.bytes_completed;
        view.bytes_total = shared.bytes_total;
        view.files_completed = shared.files_completed;
        view.files_total = shared.files_total;
        view.current_file = shared.current_file;
    }

    }

    view.finished = true;
    view.failed = !succeeded;
    if (succeeded) {
        view.stage = already_prepared ? "Game data already prepared" : "Preparation complete";
        view.current_file = already_prepared
            ? "Cached game files are ready."
            : (extracted_now
                ? "Game files are prepared. You can now launch Mario Party 7."
                : "Existing game-data cache is ready.");
        cn_log(0, "Game data preparation completed successfully.");
    } else {
        view.stage = "Preparation failed";
        view.error = preparation_error;
        view.current_file = preparation_error;
        cn_log(2, "Disc preparation failed: %s",
               preparation_error.empty() ? "Unknown preparation error." : preparation_error.c_str());
    }
    render_disc_progress(view);

    // Keep the same launcher window open until the user chooses what to do.
    bool finished_interaction = false;
    bool launch_game = false;
    while (!finished_interaction) {
        SDL_Event event;
        while (SDL_PollEvent(&event)) {
            if (event.type == SDL_KEYDOWN) {
                if (succeeded && (event.key.keysym.sym == SDLK_RETURN ||
                                  event.key.keysym.sym == SDLK_KP_ENTER)) {
                    launch_game = true;
                    finished_interaction = true;
                } else if (event.key.keysym.sym == SDLK_ESCAPE ||
                           (!succeeded && (event.key.keysym.sym == SDLK_RETURN ||
                                           event.key.keysym.sym == SDLK_KP_ENTER))) {
                    finished_interaction = true;
                }
            } else if (event.type == SDL_MOUSEBUTTONDOWN &&
                       event.button.button == SDL_BUTTON_LEFT) {
                if (succeeded) {
                    launch_game = true;
                    finished_interaction = true;
                } else {
                    finished_interaction = true;
                }
            } else if (event.type == SDL_QUIT ||
                       (event.type == SDL_WINDOWEVENT && event.window.event == SDL_WINDOWEVENT_CLOSE)) {
                finished_interaction = true;
                launch_game = false;
            }
        }
        if (!finished_interaction) {
            render_disc_progress(view);
            SDL_Delay(16);
        }
    }

    SDL_SetWindowTitle(window, "Cruise Navigator - Mario Party 7");
    if (!succeeded && error_out && error_out_size > 0) {
        std::snprintf(error_out, static_cast<size_t>(error_out_size), "%s",
                      preparation_error.c_str());
    }
    return succeeded && launch_game;
}

// ── Windows entry / diagnostic redirect ──────────────────────────────────────

#ifdef _WIN32
static bool ensure_diagnostic_directory(const char* path, DWORD* error_code) {
    if (CreateDirectoryA(path, NULL)) return true;

    DWORD code = GetLastError();
    if (code == ERROR_ALREADY_EXISTS) {
        DWORD attrs = GetFileAttributesA(path);
        if (attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY)) {
            return true;
        }
        code = ERROR_DIRECTORY;
    }

    if (error_code) *error_code = code;
    return false;
}

static bool make_temp_diagnostic_paths(char* dir, size_t dir_size,
                                       char* log_path, size_t log_size,
                                       char* dump_path, size_t dump_size,
                                       DWORD* error_code) {
    char temp[MAX_PATH] = {};
    DWORD n = GetTempPathA((DWORD)sizeof(temp), temp);
    if (n == 0 || n >= sizeof(temp)) {
        if (error_code) *error_code = n == 0 ? GetLastError() : ERROR_INSUFFICIENT_BUFFER;
        return false;
    }

    int written = snprintf(dir, dir_size, "%sCruiseNavigator-crash", temp);
    if (written < 0 || (size_t)written >= dir_size) {
        if (error_code) *error_code = ERROR_INSUFFICIENT_BUFFER;
        return false;
    }
    if (!ensure_diagnostic_directory(dir, error_code)) return false;

    written = snprintf(log_path, log_size, "%s\\runtime.log", dir);
    if (written < 0 || (size_t)written >= log_size) {
        if (error_code) *error_code = ERROR_INSUFFICIENT_BUFFER;
        return false;
    }
    written = snprintf(dump_path, dump_size, "%s\\ramdump.bin", dir);
    if (written < 0 || (size_t)written >= dump_size) {
        if (error_code) *error_code = ERROR_INSUFFICIENT_BUFFER;
        return false;
    }
    return true;
}

static bool redirect_runtime_log() {
    char exe[MAX_PATH] = {};
    char dir[MAX_PATH] = {};
    char crash_dir[MAX_PATH] = {};
    char log_path[MAX_PATH] = {};
    char dump_path[MAX_PATH] = {};
    const char* failure_stage = NULL;
    DWORD failure_code = ERROR_SUCCESS;
    bool using_temp_fallback = false;

    DWORD exe_len = GetModuleFileNameA(NULL, exe, (DWORD)sizeof(exe));
    if (exe_len == 0 || exe_len >= sizeof(exe)) {
        failure_stage = "GetModuleFileNameA";
        failure_code = exe_len == 0 ? GetLastError() : ERROR_INSUFFICIENT_BUFFER;
    } else {
        // Use the previously selected folder immediately on later launches.
        if (s_log_folder[0]) {
            DWORD attrs = GetFileAttributesA(s_log_folder);
            if (attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY)) {
                strncpy(crash_dir, s_log_folder, sizeof(crash_dir) - 1);
            } else {
                failure_stage = "saved log folder";
                failure_code = attrs == INVALID_FILE_ATTRIBUTES ? GetLastError() : ERROR_DIRECTORY;
            }
        }

        // First launch (or no custom folder): default to a crash folder beside the EXE.
        if (!failure_stage && !crash_dir[0]) {
            strncpy(dir, exe, sizeof(dir) - 1);
            char* slash = strrchr(dir, '\\');
            if (!slash) slash = strrchr(dir, '/');
            if (!slash) {
                failure_stage = "locating executable directory";
                failure_code = ERROR_BAD_PATHNAME;
            } else {
                *slash = 0;
                int written = snprintf(crash_dir, sizeof(crash_dir), "%s\\crash", dir);
                if (written < 0 || (size_t)written >= sizeof(crash_dir)) {
                    failure_stage = "building crash directory path";
                    failure_code = ERROR_INSUFFICIENT_BUFFER;
                } else if (!ensure_diagnostic_directory(crash_dir, &failure_code)) {
                    failure_stage = "CreateDirectoryA(crash)";
                }
            }
        }
    }

    if (!failure_stage) {
        int a = snprintf(log_path, sizeof(log_path), "%s\\runtime.log", crash_dir);
        int b = snprintf(dump_path, sizeof(dump_path), "%s\\ramdump.bin", crash_dir);
        if (a < 0 || (size_t)a >= sizeof(log_path) ||
            b < 0 || (size_t)b >= sizeof(dump_path)) {
            failure_stage = "building diagnostic file paths";
            failure_code = ERROR_INSUFFICIENT_BUFFER;
        }
    }

    if (failure_stage) {
        using_temp_fallback = true;
        if (!make_temp_diagnostic_paths(crash_dir, sizeof(crash_dir),
                                        log_path, sizeof(log_path),
                                        dump_path, sizeof(dump_path),
                                        &failure_code)) {
            char message[1024];
            snprintf(message, sizeof(message),
                     "Cruise Navigator could not initialize diagnostics.\n"
                     "Stage: %s\nWindows error: %lu\n"
                     "The temporary diagnostics directory could not be created either.",
                     failure_stage, (unsigned long)failure_code);
            MessageBoxA(NULL, message, "Cruise Navigator startup error",
                        MB_OK | MB_ICONERROR | MB_SYSTEMMODAL);
            return false;
        }
    }

    HANDLE log_handle = CreateFileA(log_path, FILE_APPEND_DATA,
                                    FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                    NULL, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (log_handle == INVALID_HANDLE_VALUE && !using_temp_fallback) {
        failure_stage = "CreateFileA(runtime.log)";
        failure_code = GetLastError();
        using_temp_fallback = true;
        if (make_temp_diagnostic_paths(crash_dir, sizeof(crash_dir),
                                       log_path, sizeof(log_path),
                                       dump_path, sizeof(dump_path),
                                       &failure_code)) {
            log_handle = CreateFileA(log_path, FILE_APPEND_DATA,
                                     FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                     NULL, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
        }
    }

    if (log_handle == INVALID_HANDLE_VALUE) {
        DWORD code = GetLastError();
        char message[1024];
        snprintf(message, sizeof(message),
                 "Cruise Navigator could not open its diagnostic log.\n"
                 "Path: %s\nWindows error: %lu",
                 log_path, (unsigned long)code);
        MessageBoxA(NULL, message, "Cruise Navigator startup error",
                    MB_OK | MB_ICONERROR | MB_SYSTEMMODAL);
        return false;
    }

    SetFilePointer(log_handle, 0, NULL, FILE_END);
    char startup[2048];
    int startup_len = snprintf(
        startup, sizeof(startup),
        "\n=== Cruise Navigator startup %s %s ===\n"
        "[diag] executable: %s\n"
        "[diag] diagnostic directory: %s\n"
        "[diag] log: %s\n"
        "[diag] RAM dump: %s\n",
        __DATE__, __TIME__, exe, crash_dir, log_path, dump_path);
    if (startup_len > 0) {
        DWORD written = 0;
        WriteFile(log_handle, startup, (DWORD)startup_len, &written, NULL);
    }

    if (using_temp_fallback) {
        char fallback_line[512];
        snprintf(fallback_line, sizeof(fallback_line),
                 "[diag] WARNING: preferred diagnostics location failed at %s "
                 "(Windows error %lu); using TEMP fallback.\n",
                 failure_stage ? failure_stage : "unknown stage",
                 (unsigned long)failure_code);
        DWORD written = 0;
        WriteFile(log_handle, fallback_line, (DWORD)strlen(fallback_line), &written, NULL);
    }
    CloseHandle(log_handle);

    strncpy(s_active_log_dir, crash_dir, sizeof(s_active_log_dir) - 1);
    SetEnvironmentVariableA("GCN_RAM_DUMP", dump_path);
    SetEnvironmentVariableA("GCN_TRACE_DEPTH", "64");
    SetEnvironmentVariableA("GCN_DIAGNOSTIC_DIR", crash_dir);
    _putenv_s("GCN_RAM_DUMP", dump_path);
    _putenv_s("GCN_TRACE_DEPTH", "64");
    _putenv_s("GCN_DIAGNOSTIC_DIR", crash_dir);
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX);

    if (!freopen(log_path, "a", stderr)) {
        int crt_error = errno;
        HANDLE h = CreateFileA(log_path, FILE_APPEND_DATA,
                               FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                               NULL, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
        if (h != INVALID_HANDLE_VALUE) {
            char line[256];
            int n = snprintf(line, sizeof(line),
                             "[diag] freopen(stderr) failed; CRT errno=%d\n", crt_error);
            DWORD written = 0;
            if (n > 0) WriteFile(h, line, (DWORD)n, &written, NULL);
            CloseHandle(h);
        }
        char message[1024];
        snprintf(message, sizeof(message),
                 "Cruise Navigator created its startup log, but could not redirect runtime output.\n"
                 "Log: %s\nCRT error: %d",
                 log_path, crt_error);
        MessageBoxA(NULL, message, "Cruise Navigator startup error",
                    MB_OK | MB_ICONERROR | MB_SYSTEMMODAL);
        return false;
    }

    int fd = _fileno(stderr);
    if (fd >= 0) {
        _dup2(fd, 1);
        HANDLE h = (HANDLE)_get_osfhandle(fd);
        if (h != INVALID_HANDLE_VALUE) {
            SetStdHandle(STD_ERROR_HANDLE, h);
            SetStdHandle(STD_OUTPUT_HANDLE, h);
        }
    }
    setvbuf(stdout, NULL, _IONBF, 0);
    setvbuf(stderr, NULL, _IONBF, 0);

    if (using_temp_fallback) {
        char message[1024];
        snprintf(message, sizeof(message),
                 "Cruise Navigator could not use its preferred diagnostics location.\n"
                 "Stage: %s\nWindows error: %lu\n"
                 "Diagnostics are being saved here instead:\n%s",
                 failure_stage ? failure_stage : "unknown stage",
                 (unsigned long)failure_code, log_path);
        MessageBoxA(NULL, message, "Cruise Navigator diagnostics moved",
                    MB_OK | MB_ICONWARNING | MB_SYSTEMMODAL);
    }

    fprintf(stderr, "[diag] runtime output redirection ready\n");
    fflush(stderr);
    return true;
}

static LONG WINAPI cruise_unhandled_exception_filter(EXCEPTION_POINTERS* exception_info) {
    const DWORD code = exception_info && exception_info->ExceptionRecord
        ? exception_info->ExceptionRecord->ExceptionCode : 0;
    void* address = exception_info && exception_info->ExceptionRecord
        ? exception_info->ExceptionRecord->ExceptionAddress : nullptr;

    char log_path[MAX_PATH * 2] = {};
    if (s_active_log_dir[0]) {
        std::snprintf(log_path, sizeof(log_path), "%s\\runtime.log", s_active_log_dir);
    } else {
        std::snprintf(log_path, sizeof(log_path), "runtime.log");
    }

    char message[2048] = {};
    std::snprintf(message, sizeof(message),
                  "Cruise Navigator encountered an unhandled Windows exception.\n\n"
                  "Exception code: 0x%08lX\n"
                  "Instruction address: %p\n\n"
                  "The failing thread was stopped. The launcher may remain open, but this operation cannot continue.\n"
                  "Diagnostic log:\n%s",
                  static_cast<unsigned long>(code), address, log_path);

    if (stderr) {
        std::fprintf(stderr, "[fatal] %s\n", message);
        std::fflush(stderr);
    }
    MessageBoxA(nullptr, message, "Cruise Navigator - Fatal Error",
                MB_OK | MB_ICONERROR | MB_SYSTEMMODAL);
    return EXCEPTION_EXECUTE_HANDLER;
}

extern int main(int argc, char** argv);
extern int __argc; extern char** __argv;
int WINAPI WinMain(HINSTANCE,HINSTANCE,LPSTR,int) {
    cfg_load();
    if (!redirect_runtime_log()) return 1;
    SetUnhandledExceptionFilter(cruise_unhandled_exception_filter);
    return main(__argc, __argv);
}
#endif
