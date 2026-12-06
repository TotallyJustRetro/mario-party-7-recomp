# Protect the shared GameCube PAD state used by the host SDL3 input thread and guest PADRead thread.
# The original upstream code writes g_pad from gp::input::update() while PADRead reads it concurrently.
set(_mp7_pad_header "\${gcrecomp_SOURCE_DIR}/include/gcrecomp/runtime.h")
file(READ "\${_mp7_pad_header}" _mp7_pad_header_text)
if(NOT _mp7_pad_header_text MATCHES "MP7_PAD_STATE_SYNC_API")
    set(_mp7_pad_api_old [=[extern PadState g_pad[4];]=])
    set(_mp7_pad_api_new [=[extern PadState g_pad[4];
// MP7_PAD_STATE_SYNC_API: lock-protected bridge between host input and guest PADRead.
PadState get_pad_state(uint32_t port);
void get_pad_states(PadState out[4]);
void set_pad_input_state(uint32_t port, const PadState& state);
void set_pad_rumble(uint32_t port, bool rumble);]=])
    string(REPLACE "\${_mp7_pad_api_old}" "\${_mp7_pad_api_new}"
        _mp7_pad_header_text "\${_mp7_pad_header_text}")
    if(NOT _mp7_pad_header_text MATCHES "MP7_PAD_STATE_SYNC_API")
        message(FATAL_ERROR "Could not expose the thread-safe GameCube pad-state API.")
    endif()
    file(WRITE "\${_mp7_pad_header}" "\${_mp7_pad_header_text}")
endif()

set(_mp7_pad_source "\${gcrecomp_SOURCE_DIR}/src/os/pad_funcs.cpp")
file(READ "\${_mp7_pad_source}" _mp7_pad_text)
if(NOT _mp7_pad_text MATCHES "MP7_PAD_STATE_SYNC_IMPL")
    set(_mp7_pad_include_old [=[#include <cstring>]=])
    set(_mp7_pad_include_new [=[#include <cstring>
#include <mutex> // MP7_PAD_STATE_SYNC_IMPL]=])
    string(REPLACE "\${_mp7_pad_include_old}" "\${_mp7_pad_include_new}"
        _mp7_pad_text "\${_mp7_pad_text}")

    set(_mp7_pad_global_old [=[PadState g_pad[4] = {connected_pad(), {}, {}, {}};]=])
    set(_mp7_pad_global_new [=[PadState g_pad[4] = {connected_pad(), {}, {}, {}};

namespace {
std::mutex g_pad_state_mutex;
}

PadState get_pad_state(uint32_t port) {
    if (port >= 4) return {};
    std::lock_guard<std::mutex> lock(g_pad_state_mutex);
    return g_pad[port];
}

void get_pad_states(PadState out[4]) {
    if (!out) return;
    std::lock_guard<std::mutex> lock(g_pad_state_mutex);
    for (uint32_t port = 0; port < 4; ++port) out[port] = g_pad[port];
}

void set_pad_input_state(uint32_t port, const PadState& state) {
    if (port >= 4) return;
    std::lock_guard<std::mutex> lock(g_pad_state_mutex);
    const bool rumble = state.connected && g_pad[port].rumble;
    g_pad[port] = state;
    g_pad[port].rumble = rumble;
}

void set_pad_rumble(uint32_t port, bool rumble) {
    if (port >= 4) return;
    std::lock_guard<std::mutex> lock(g_pad_state_mutex);
    g_pad[port].rumble = rumble && g_pad[port].connected;
} // MP7_PAD_STATE_SYNC_IMPL]=])
    string(REPLACE "\${_mp7_pad_global_old}" "\${_mp7_pad_global_new}"
        _mp7_pad_text "\${_mp7_pad_text}")

    set(_mp7_pad_read_old [=[    const uint32_t status = ctx->r[3];
    for (uint32_t port = 0; port < 4; ++port) {]=])
    set(_mp7_pad_read_new [=[    const uint32_t status = ctx->r[3];
    PadState pad_snapshot[4]{};
    get_pad_states(pad_snapshot);
    for (uint32_t port = 0; port < 4; ++port) {]=])
    string(REPLACE "\${_mp7_pad_read_old}" "\${_mp7_pad_read_new}"
        _mp7_pad_text "\${_mp7_pad_text}")
    string(REPLACE "        const PadState& s = g_pad[port];"
        "        const PadState& s = pad_snapshot[port];"
        _mp7_pad_text "\${_mp7_pad_text}")
    string(REPLACE "    if (chan < 4) g_pad[chan].rumble = command == 1;"
        "    if (chan < 4) set_pad_rumble(chan, command == 1);"
        _mp7_pad_text "\${_mp7_pad_text}")

    if(NOT _mp7_pad_text MATCHES "get_pad_states\\(PadState out")
        message(FATAL_ERROR "Could not install thread-safe accessors for gcrecomp PAD state.")
    endif()
    if(NOT _mp7_pad_text MATCHES "get_pad_states\\(pad_snapshot\\)")
        message(FATAL_ERROR "Could not switch PADRead to lock-protected state snapshots.")
    endif()
    if(_mp7_pad_text MATCHES "const PadState& s = g_pad\\[port\\]")
        message(FATAL_ERROR "PADRead still contains an unsynchronized direct g_pad read.")
    endif()
    if(_mp7_pad_text MATCHES "g_pad\\[chan\\]\\.rumble")
        message(FATAL_ERROR "PADControlMotor still contains an unsynchronized rumble write.")
    endif()
    file(WRITE "\${_mp7_pad_source}" "\${_mp7_pad_text}")
endif()

set(_mp7_gp_input_source "\${gcrecomp_SOURCE_DIR}/src/gp/input.cpp")
file(READ "\${_mp7_gp_input_source}" _mp7_gp_input_text)
if(NOT _mp7_gp_input_text MATCHES "MP7_PAD_STATE_SYNC_HOST")
    set(_mp7_input_old [=[
        PadState& out = g_pad[p];
        const bool rumble = out.rumble;
        out = next[p];
        out.rumble = rumble;
        out.connected = p == 0 || owned;
        if (!out.connected) out.rumble = false;
]=])
    set(_mp7_input_new [=[
        PadState out = next[p];
        out.connected = p == 0 || owned;
        // MP7_PAD_STATE_SYNC_HOST: publish input atomically and preserve guest rumble state.
        set_pad_input_state(static_cast<uint32_t>(p), out);
        const PadState applied = get_pad_state(static_cast<uint32_t>(p));
]=])
    string(REPLACE "\${_mp7_input_old}" "\${_mp7_input_new}"
        _mp7_gp_input_text "\${_mp7_gp_input_text}")
    string(REPLACE "        if (out.rumble) {" "        if (applied.rumble) {"
        _mp7_gp_input_text "\${_mp7_gp_input_text}")
    if(NOT _mp7_gp_input_text MATCHES "MP7_PAD_STATE_SYNC_HOST")
        message(FATAL_ERROR "Could not replace unsynchronized host-side PAD writes.")
    endif()
    if(_mp7_gp_input_text MATCHES "PadState& out = g_pad\\[p\\]")
        message(FATAL_ERROR "An unsynchronized direct g_pad write remains in gcrecomp GP input.")
    endif()
    file(WRITE "\${_mp7_gp_input_source}" "\${_mp7_gp_input_text}")
endif()

message(STATUS "MP7 GameCube controller state now uses a synchronized host/guest bridge")
