# Wire the GameCube Pixel Engine's Token and Finish interrupts into
# gcrecomp. The GP parser raises device status when it consumes the matching
# BP command; this module delivers the guest's registered handler on a safe
# guest-thread scheduler point.

set(_mp7_pe_source "${CMAKE_CURRENT_SOURCE_DIR}/src/mp7_pe.cpp")
set(_mp7_pe_header "${CMAKE_CURRENT_SOURCE_DIR}/src/mp7_pe.h")
if(NOT EXISTS "${_mp7_pe_source}" OR NOT EXISTS "${_mp7_pe_header}")
    message(FATAL_ERROR "MP7 PE runtime source/header is missing.")
endif()

target_sources(gcrecomp_runtime PRIVATE "${_mp7_pe_source}")
target_include_directories(gcrecomp_runtime PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src")

# The GP parser belongs to gcrecomp_gp, which is present in the final SDL3
# link build. It consumes the PE event hooks added below.
if(TARGET gcrecomp_gp)
    target_include_directories(gcrecomp_gp PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src")
endif()

set(_mp7_memory_source "${gcrecomp_SOURCE_DIR}/src/runtime/memory.cpp")
file(READ "${_mp7_memory_source}" _mp7_memory)
if(NOT _mp7_memory MATCHES "MP7_PE_RUNTIME_PATCH")
    string(REPLACE
        "#include \"mp7_ai.h\" // MP7_AI_RUNTIME_PATCH"
        "#include \"mp7_ai.h\" // MP7_AI_RUNTIME_PATCH\n#include \"mp7_pe.h\" // MP7_PE_RUNTIME_PATCH"
        _mp7_memory "${_mp7_memory}")

    string(REPLACE
        "        mp7_ai_poll(self);"
        "        mp7_ai_poll(self);\n        mp7_pe_poll(nullptr, self);"
        _mp7_memory "${_mp7_memory}")

    string(REPLACE
        "    if (addr >= HW_REG_BASE && addr < HW_REG_BASE + HW_REG_SIZE) {\n        hw_write16_hle(this, addr, val);"
        "    if (mp7_pe_is_control_register(addr)) { mp7_pe_write16(this, addr, val); return; }\n    if (addr >= HW_REG_BASE && addr < HW_REG_BASE + HW_REG_SIZE) {\n        hw_write16_hle(this, addr, val);"
        _mp7_memory "${_mp7_memory}")

    if(NOT _mp7_memory MATCHES "mp7_pe_poll")
        message(FATAL_ERROR "Could not attach MP7 PE polling to gcrecomp memory runtime.")
    endif()
    if(NOT _mp7_memory MATCHES "mp7_pe_write16")
        message(FATAL_ERROR "Could not intercept MP7 PE control-register acknowledgements.")
    endif()
    file(WRITE "${_mp7_memory_source}" "${_mp7_memory}")
endif()

set(_mp7_os_funcs_source "${gcrecomp_SOURCE_DIR}/src/os/os_funcs.cpp")
file(READ "${_mp7_os_funcs_source}" _mp7_os_funcs)
if(NOT _mp7_os_funcs MATCHES "MP7_PE_INTERRUPT_PATCH")
    string(REPLACE
        "#include \"mp7_ai.h\" // MP7_AI_INTERRUPT_PATCH"
        "#include \"mp7_ai.h\" // MP7_AI_INTERRUPT_PATCH\n#include \"mp7_pe.h\" // MP7_PE_INTERRUPT_PATCH"
        _mp7_os_funcs "${_mp7_os_funcs}")
    string(REPLACE
        "    mp7_ai_poll(mem);"
        "    mp7_ai_poll(mem);\n    mp7_pe_poll(nullptr, mem);"
        _mp7_os_funcs "${_mp7_os_funcs}")

    if(NOT _mp7_os_funcs MATCHES "mp7_pe_poll\\(nullptr, mem\\)")
        message(FATAL_ERROR "Could not attach MP7 PE delivery to OS interrupt safe points.")
    endif()
    file(WRITE "${_mp7_os_funcs_source}" "${_mp7_os_funcs}")
endif()

set(_mp7_gp_parser_source "${gcrecomp_SOURCE_DIR}/src/gp/gp_parser.cpp")
file(READ "${_mp7_gp_parser_source}" _mp7_gp_parser)
if(NOT _mp7_gp_parser MATCHES "MP7_PE_GP_PARSER_PATCH")
    string(REPLACE
        "#include \"lighting.h\""
        "#include \"lighting.h\"\n#include \"mp7_pe.h\" // MP7_PE_GP_PARSER_PATCH"
        _mp7_gp_parser "${_mp7_gp_parser}")

    set(_mp7_bp_old [=[
            if (g_graphics) renderer::flush_copies();
        } else if (reg == 0x45) {
            if (g_graphics) renderer::flush_copies();  // GXSetDrawDone
]=])
    set(_mp7_bp_new [=[
            if (g_graphics) renderer::flush_copies();
            mp7_pe_raise(&g_mem, 0x12); // PE Token
        } else if (reg == 0x45) {
            if (g_graphics) renderer::flush_copies();  // GXSetDrawDone
            if (value & 0x2) mp7_pe_raise(&g_mem, 0x13); // PE Finish / Draw Done
]=])
    string(REPLACE "${_mp7_bp_old}" "${_mp7_bp_new}" _mp7_gp_parser "${_mp7_gp_parser}")

    if(NOT _mp7_gp_parser MATCHES "MP7_PE_GP_PARSER_PATCH")
        message(FATAL_ERROR "Could not attach MP7 PE Token/Finish events to the GP parser.")
    endif()
    file(WRITE "${_mp7_gp_parser_source}" "${_mp7_gp_parser}")
endif()

message(STATUS "MP7 Pixel Engine Token/Finish interrupts attached to gcrecomp runtime")
