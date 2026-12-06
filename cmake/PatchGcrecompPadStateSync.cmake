# Protect the shared GameCube PAD state used by the host SDL3 input thread and guest PADRead thread.
# The original upstream code writes g_pad from gp::input::update() while PADRead reads it concurrently.
set(_mp7_pad_header "${gcrecomp_SOURCE_DIR}/include/gcrecomp/runtime.h")
file(READ "${_mp7_pad_header}" _mp7_pad_header_text)
if(NOT _mp7_pad_header_text MATCHES "MP7_PAD_STATE_SYNC_API")
    string(REPLACE
        "extern PadState g_pad[4];"
        "extern PadState g_pad[4];\\n// MP7_PAD_STATE_SYNC_API: lock-protected bridge between host input and guest PADRead.\\nPadState get_pad_state(uint32_t port);\\nvoid get_pad_states(PadState out[4]);\\nvoid set_pad_input_state(uint32_t port, const PadState& state);\\nvoid set_pad_rumble(uint32_t port, bool rumble);"
        _mp7_pad_header_text "${_mp7_pad_header_text}")
    if(NOT _mp7_pad_header_text MATCHES "MP7_PAD_STATE_SYNC_API")
        message(FATAL_ERROR "Could not expose the thread-safe GameCube pad-state API.")
    endif()
    file(WRITE "${_mp7_pad_header}" "${_mp7_pad_header_text}")
endif()

set(_mp7_pad_source "${gcrecomp_SOURCE_DIR}/src/os/pad_funcs.cpp")
file(READ "${_mp7_pad_source}" _mp7_pad_text)
if(NOT _mp7_pad_text MATCHES "MP7_PAD_STATE_SYNC_IMPL")
    string(REPLACE
        "#include <cstring>"
        "#include <cstring>\\n#include <mutex> // MP7_PAD_STATE_SYNC_IMPL"
        _mp7_pad_text "${_mp7_pad_text}")
    string(REPLACE
        "PadState g_pad[4] = {connected_pad(), {}, {}, {}};"
        "PadState g_pad[4] = {connected_pad(), {}, {}, {}};\\n\\nnamespace {\\nstd::mutex g_pad_state_mutex;\\n}\\n\\nPadState get_pad_state(uint32_t port) {\\n    if (port >= 4) return {};\\n    std::lock_guard<std::mutex> lock(g_pad_state_mutex);\\n    return g_pad[port];\\n}\\n\\nvoid get_pad_states(PadState out[4]) {\\n    if (!out) return;\\n    std::lock_guard<std::mutex> lock(g_pad_state_mutex);\\n    for (uint32_t port = 0; port < 4; ++port) out[port] = g_pad[port];\\n}\\n\\nvoid set_pad_input_state(uint32_t port, const PadState& state) {\\n    if (port >= 4) return;\\n    std::lock_guard<std::mutex> lock(g_pad_state_mutex);\\n    const bool rumble = state.connected && g_pad[port].rumble;\\n    g_pad[port] = state;\\n    g_pad[port].rumble = rumble;\\n}\\n\\nvoid set_pad_rumble(uint32_t port, bool rumble) {\\n    if (port >= 4) return;\\n    std::lock_guard<std::mutex> lock(g_pad_state_mutex);\\n    g_pad[port].rumble = rumble && g_pad[port].connected;\\n} // MP7_PAD_STATE_SYNC_IMPL"
        _mp7_pad_text "${_mp7_pad_text}")
    string(REPLACE
        "    const uint32_t status = ctx->r[3];\\n    for (uint32_t port = 0; port < 4; ++port) {"
        "    const uint32_t status = ctx->r[3];\\n    PadState pad_snapshot[4]{};\\n    get_pad_states(pad_snapshot);\\n    for (uint32_t port = 0; port < 4; ++port) {"
        _mp7_pad_text "${_mp7_pad_text}")
    string(REPLACE "        const PadState& s = g_pad[port];" "        const PadState& s = pad_snapshot[port];" _mp7_pad_text "${_mp7_pad_text}")
    string(REPLACE "    if (chan < 4) g_pad[chan].rumble = command == 1;" "    if (chan < 4) set_pad_rumble(chan, command == 1);" _mp7_pad_text "${_mp7_pad_text}")
    if(NOT _mp7_pad_text MATCHES "get_pad_states\\(PadState out")
        message(FATAL_ERROR "Could not install thread-safe accessors for gcrecomp PAD state.")
    endif()
    if(NOT _mp7_pad_text MATCHES "get_pad_states\\(pad_snapshot\\)")
        message(FATAL_ERROR "Could not switch PADRead to lock-protected state snapshots.")
    endif()
    if(NOT _mp7_pad_text MATCHES "set_pad_rumble")
        message(FATAL_ERROR "Could not synchronize PAD rumble writes.")
    endif()
    file(WRITE "${_mp7_pad_source}" "${_mp7_pad_text}")
endif()

set(_mp7_gp_input_source "${gcrecomp_SOURCE_DIR}/src/gp/input.cpp")
file(READ "${_mp7_gp_input_source}" _mp7_gp_input_text)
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
    string(REPLACE "${_mp7_input_old}" "${_mp7_input_new}" _mp7_gp_input_text "${_mp7_gp_input_text}")
    string(REPLACE "        if (out.rumble) {" "        if (applied.rumble) {" _mp7_gp_input_text "${_mp7_gp_input_text}")
    if(NOT _mp7_gp_input_text MATCHES "MP7_PAD_STATE_SYNC_HOST")
        message(FATAL_ERROR "Could not replace unsynchronized host-side PAD writes.")
    endif()
    if(_mp7_gp_input_text MATCHES "out = next\\[p\\]")
        message(FATAL_ERROR "An unsynchronized direct g_pad write remains in gcrecomp GP input.")
    endif()
    file(WRITE "${_mp7_gp_input_source}" "${_mp7_gp_input_text}")
endif()

message(STATUS "MP7 GameCube controller state now uses a synchronized host/guest bridge")
