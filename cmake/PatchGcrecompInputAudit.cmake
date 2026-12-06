# Cruise Navigator input path audit for the pinned gcrecomp revision.
# These messages are state-change-only; they do not add per-frame logging.
set(_mp7_gp_input_source "${gcrecomp_SOURCE_DIR}/src/gp/input.cpp")
file(READ "${_mp7_gp_input_source}" _mp7_gp_input_text)
if(NOT _mp7_gp_input_text MATCHES "MP7_INPUT_AUDIT")
    set(_mp7_gp_input_needle [=[
        out.connected = p == 0 || owned;
]=])
    set(_mp7_gp_input_replacement [=[
        out.connected = p == 0 || owned;

#ifdef MP7_ENABLE_INPUT_DIAGNOSTICS
        // MP7_INPUT_AUDIT: record only meaningful pad-state transitions.
        static PadState mp7_last_input_state[4]{};
        const PadState& mp7_previous = mp7_last_input_state[p];
        if (out.buttons != mp7_previous.buttons ||
            out.stick_x != mp7_previous.stick_x || out.stick_y != mp7_previous.stick_y ||
            out.substick_x != mp7_previous.substick_x || out.substick_y != mp7_previous.substick_y ||
            out.trigger_l != mp7_previous.trigger_l || out.trigger_r != mp7_previous.trigger_r ||
            out.connected != mp7_previous.connected) {
            std::fprintf(stderr, "[input audit] port=%d connected=%d buttons=0x%04X stick=(%d,%d) cstick=(%d,%d) triggers=(%u,%u)\n",
                         p, out.connected ? 1 : 0, out.buttons, out.stick_x, out.stick_y,
                         out.substick_x, out.substick_y, unsigned(out.trigger_l), unsigned(out.trigger_r));
            mp7_last_input_state[p] = out;
        }
#endif
]=])
    string(REPLACE "${_mp7_gp_input_needle}" "${_mp7_gp_input_replacement}" _mp7_gp_input_text "${_mp7_gp_input_text}")
    if(NOT _mp7_gp_input_text MATCHES "MP7_INPUT_AUDIT")
        message(FATAL_ERROR "Could not instrument the gcrecomp GP input state path.")
    endif()
    file(WRITE "${_mp7_gp_input_source}" "${_mp7_gp_input_text}")
endif()

set(_mp7_pad_source "${gcrecomp_SOURCE_DIR}/src/os/pad_funcs.cpp")
file(READ "${_mp7_pad_source}" _mp7_pad_text)
if(NOT _mp7_pad_text MATCHES "MP7_PAD_READ_AUDIT")
    string(REPLACE
        "#include <cstring>"
        "#include <cstring>\n#include <cstdio> // MP7_PAD_READ_AUDIT"
        _mp7_pad_text "${_mp7_pad_text}")
    set(_mp7_pad_needle [=[
    ctx->r[3] = 0;  // no channel reports an error
]=])
    set(_mp7_pad_replacement [=[
#ifdef MP7_ENABLE_INPUT_DIAGNOSTICS
    // MP7_PAD_READ_AUDIT: prove whether guest PADRead reaches the HLE bridge.
    static uint64_t mp7_pad_read_calls = 0;
    static PadState mp7_last_pad_read{};
    const PadState mp7_pad0 = get_pad_state(0);
    if (mp7_pad_read_calls == 0 ||
        mp7_pad0.buttons != mp7_last_pad_read.buttons ||
        mp7_pad0.stick_x != mp7_last_pad_read.stick_x || mp7_pad0.stick_y != mp7_last_pad_read.stick_y ||
        mp7_pad0.substick_x != mp7_last_pad_read.substick_x || mp7_pad0.substick_y != mp7_last_pad_read.substick_y ||
        mp7_pad0.trigger_l != mp7_last_pad_read.trigger_l || mp7_pad0.trigger_r != mp7_last_pad_read.trigger_r ||
        mp7_pad0.connected != mp7_last_pad_read.connected) {
        std::fprintf(stderr, "[PAD audit] calls=%llu port0 connected=%d buttons=0x%04X stick=(%d,%d) cstick=(%d,%d) triggers=(%u,%u)\n",
                     static_cast<unsigned long long>(mp7_pad_read_calls), mp7_pad0.connected ? 1 : 0,
                     mp7_pad0.buttons, mp7_pad0.stick_x, mp7_pad0.stick_y,
                     mp7_pad0.substick_x, mp7_pad0.substick_y,
                     unsigned(mp7_pad0.trigger_l), unsigned(mp7_pad0.trigger_r));
        mp7_last_pad_read = mp7_pad0;
    }
    ++mp7_pad_read_calls;
#endif
    ctx->r[3] = 0;  // no channel reports an error
]=])
    string(REPLACE "${_mp7_pad_needle}" "${_mp7_pad_replacement}" _mp7_pad_text "${_mp7_pad_text}")
    if(NOT _mp7_pad_text MATCHES "MP7_PAD_READ_AUDIT")
        message(FATAL_ERROR "Could not instrument the gcrecomp PADRead HLE path.")
    endif()
    file(WRITE "${_mp7_pad_source}" "${_mp7_pad_text}")
endif()

message(STATUS "MP7 host-input and PADRead state audits attached to gcrecomp")
