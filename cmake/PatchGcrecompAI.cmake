# Add the GameCube Audio Interface streaming clock/register model.
# The guest reads AISCNT at 0xCC006C08 while initializing its audio subsystem;
# storing this register as ordinary RAM causes its sample-counter poll to spin forever.

set(_mp7_ai_source "${CMAKE_CURRENT_SOURCE_DIR}/src/mp7_ai.cpp")
set(_mp7_ai_header "${CMAKE_CURRENT_SOURCE_DIR}/src/mp7_ai.h")
if(NOT EXISTS "${_mp7_ai_source}" OR NOT EXISTS "${_mp7_ai_header}")
    message(FATAL_ERROR "MP7 AI runtime source/header is missing.")
endif()

target_sources(gcrecomp_runtime PRIVATE "${_mp7_ai_source}")
target_include_directories(gcrecomp_runtime PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src")

set(_mp7_memory_source "${gcrecomp_SOURCE_DIR}/src/runtime/memory.cpp")
file(READ "${_mp7_memory_source}" _mp7_memory)
if(NOT _mp7_memory MATCHES "MP7_AI_RUNTIME_PATCH")
    string(REPLACE
        "#include \"mp7_di.h\" // MP7_DI_RUNTIME_PATCH"
        "#include \"mp7_di.h\" // MP7_DI_RUNTIME_PATCH\n#include \"mp7_ai.h\" // MP7_AI_RUNTIME_PATCH"
        _mp7_memory "${_mp7_memory}")

    string(REPLACE
        "    if (is_dsp_reg(addr)) return g_dsp.read(addr - DspInterface::kBase, 4);"
        "    if (mp7_ai_is_register(addr)) return mp7_ai_read32(const_cast<Memory*>(this), addr);\n    if (is_dsp_reg(addr)) return g_dsp.read(addr - DspInterface::kBase, 4);"
        _mp7_memory "${_mp7_memory}")

    string(REPLACE
        "    if (mp7_di_is_register(addr)) { mp7_di_write(this, addr, val, 4); mp7_di_poll(&g_ctx, this); return; }"
        "    if (mp7_ai_is_register(addr)) { mp7_ai_write32(this, addr, val); mp7_ai_poll(this); return; }\n    if (mp7_di_is_register(addr)) { mp7_di_write(this, addr, val, 4); mp7_di_poll(&g_ctx, this); return; }"
        _mp7_memory "${_mp7_memory}")

    string(REPLACE
        "        mp7_di_poll(nullptr, self);"
        "        mp7_di_poll(nullptr, self);\n        mp7_ai_poll(self);"
        _mp7_memory "${_mp7_memory}")

    if(NOT _mp7_memory MATCHES "mp7_ai_read32")
        message(FATAL_ERROR "Could not intercept MP7 Audio Interface 32-bit reads.")
    endif()
    if(NOT _mp7_memory MATCHES "mp7_ai_write32")
        message(FATAL_ERROR "Could not intercept MP7 Audio Interface 32-bit writes.")
    endif()
    if(NOT _mp7_memory MATCHES "mp7_ai_poll")
        message(FATAL_ERROR "Could not attach MP7 Audio Interface polling to gcrecomp memory runtime.")
    endif()
    file(WRITE "${_mp7_memory_source}" "${_mp7_memory}")
endif()

set(_mp7_os_funcs_source "${gcrecomp_SOURCE_DIR}/src/os/os_funcs.cpp")
file(READ "${_mp7_os_funcs_source}" _mp7_os_funcs)
if(NOT _mp7_os_funcs MATCHES "MP7_AI_INTERRUPT_PATCH")
    string(REPLACE
        "#include \"mp7_di.h\" // MP7_DI_INTERRUPT_PATCH"
        "#include \"mp7_di.h\" // MP7_DI_INTERRUPT_PATCH\n#include \"mp7_ai.h\" // MP7_AI_INTERRUPT_PATCH"
        _mp7_os_funcs "${_mp7_os_funcs}")
    string(REPLACE
        "    mp7_di_poll(nullptr, mem);"
        "    mp7_di_poll(nullptr, mem);\n    mp7_ai_poll(mem);"
        _mp7_os_funcs "${_mp7_os_funcs}")
    if(NOT _mp7_os_funcs MATCHES "mp7_ai_poll\\(mem\\)")
        message(FATAL_ERROR "Could not attach MP7 Audio Interface interrupt polling to OS interrupt delivery.")
    endif()
    file(WRITE "${_mp7_os_funcs_source}" "${_mp7_os_funcs}")
endif()

message(STATUS "MP7 GameCube Audio Interface device attached to gcrecomp runtime")
