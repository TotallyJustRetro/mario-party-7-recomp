# Add the game-specific GameCube DVD Interface device to the pinned gcrecomp
# runtime. This intentionally lives in Cruise Navigator rather than modifying
# the upstream dependency checkout or relying on forced guest-queue wakeups.

set(_mp7_di_source "${CMAKE_CURRENT_SOURCE_DIR}/src/mp7_di.cpp")
set(_mp7_di_header "${CMAKE_CURRENT_SOURCE_DIR}/src/mp7_di.h")
if(NOT EXISTS "${_mp7_di_source}" OR NOT EXISTS "${_mp7_di_header}")
    message(FATAL_ERROR "MP7 DI runtime source/header is missing.")
endif()

target_sources(gcrecomp_runtime PRIVATE "${_mp7_di_source}")
target_include_directories(gcrecomp_runtime PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/src")

set(_mp7_memory_source "${gcrecomp_SOURCE_DIR}/src/runtime/memory.cpp")
file(READ "${_mp7_memory_source}" _mp7_memory)
if(NOT _mp7_memory MATCHES "MP7_DI_RUNTIME_PATCH")
    string(REPLACE
        "#include \"gcrecomp/vi.h\""
        "#include \"gcrecomp/vi.h\"\n#include \"mp7_di.h\" // MP7_DI_RUNTIME_PATCH"
        _mp7_memory "${_mp7_memory}")

    string(REPLACE
        "        dsp_poll(&g_ctx, self);"
        "        dsp_poll(&g_ctx, self);\n        mp7_di_poll(nullptr, self);"
        _mp7_memory "${_mp7_memory}")

    string(REPLACE
        "uint8_t Memory::read8_slow(uint32_t addr) const {\n    return *translate(addr);\n}"
        "uint8_t Memory::read8_slow(uint32_t addr) const {\n    if (mp7_di_is_register(addr)) return static_cast<uint8_t>(mp7_di_read(const_cast<Memory*>(this), addr, 1));\n    return *translate(addr);\n}"
        _mp7_memory "${_mp7_memory}")

    string(REPLACE
        "    if (is_dsp_reg(addr)) return (uint16_t)g_dsp.read(addr - DspInterface::kBase, 2);"
        "    if (is_dsp_reg(addr)) return (uint16_t)g_dsp.read(addr - DspInterface::kBase, 2);\n    if (mp7_di_is_register(addr)) return static_cast<uint16_t>(mp7_di_read(const_cast<Memory*>(this), addr, 2));"
        _mp7_memory "${_mp7_memory}")

    string(REPLACE
        "    if (is_dsp_reg(addr)) return g_dsp.read(addr - DspInterface::kBase, 4);"
        "    if (is_dsp_reg(addr)) return g_dsp.read(addr - DspInterface::kBase, 4);\n    if (mp7_di_is_register(addr)) return mp7_di_read(const_cast<Memory*>(this), addr, 4);"
        _mp7_memory "${_mp7_memory}")

    string(REPLACE
        "    *translate(addr) = val;\n}"
        "    if (mp7_di_is_register(addr)) { mp7_di_write(this, addr, val, 1); mp7_di_poll(&g_ctx, this); return; }\n    *translate(addr) = val;\n}"
        _mp7_memory "${_mp7_memory}")

    string(REPLACE
        "    if (is_dsp_reg(addr)) {\n        g_dsp.write(addr - DspInterface::kBase, val, 2, ram, ram_size);"
        "    if (is_dsp_reg(addr)) {\n        g_dsp.write(addr - DspInterface::kBase, val, 2, ram, ram_size);"
        _mp7_memory "${_mp7_memory}")
    string(REPLACE
        "    if (addr >= HW_REG_BASE && addr < HW_REG_BASE + HW_REG_SIZE) {\n        hw_write16_hle(this, addr, val);"
        "    if (mp7_di_is_register(addr)) { mp7_di_write(this, addr, val, 2); mp7_di_poll(&g_ctx, this); return; }\n    if (addr >= HW_REG_BASE && addr < HW_REG_BASE + HW_REG_SIZE) {\n        hw_write16_hle(this, addr, val);"
        _mp7_memory "${_mp7_memory}")

    string(REPLACE
        "    // Intercept HW register writes for HLE\n    if (addr >= HW_REG_BASE && addr < HW_REG_BASE + HW_REG_SIZE) {"
        "    if (mp7_di_is_register(addr)) { mp7_di_write(this, addr, val, 4); mp7_di_poll(&g_ctx, this); return; }\n    // Intercept HW register writes for HLE\n    if (addr >= HW_REG_BASE && addr < HW_REG_BASE + HW_REG_SIZE) {"
        _mp7_memory "${_mp7_memory}")

    # Remove the placeholder PI-DI pulse. The new device asserts PI_CAUSE_DI
    # only while a masked DI status flag is actually pending.
    set(_mp7_fake_pi [=[
        // PI Interrupt Cause @ 0xCC003000: the VI bit is the real one (see threads.cpp); the DI bit stands in for
        // the DVD interface, which has no device: emit a pending pulse once every N reads.
        if (addr == 0xCC003000) {
            uint8_t* p = const_cast<uint8_t*>(hw_regs + (addr - HW_REG_BASE));
            static uint32_t pi_pulse_tick = 0;
            if (++pi_pulse_tick % 64 == 1) p[3] |= 0x04;
            else p[3] &= ~0x04;
        }

]=])
    string(REPLACE "${_mp7_fake_pi}" "" _mp7_memory "${_mp7_memory}")

    if(NOT _mp7_memory MATCHES "mp7_di_poll")
        message(FATAL_ERROR "Could not attach MP7 DI polling to gcrecomp memory runtime.")
    endif()
    if(NOT _mp7_memory MATCHES "mp7_di_write\\(this, addr, val, 4\\)")
        message(FATAL_ERROR "Could not intercept MP7 DI 32-bit register writes.")
    endif()
    file(WRITE "${_mp7_memory_source}" "${_mp7_memory}")
endif()

set(_mp7_os_funcs_source "${gcrecomp_SOURCE_DIR}/src/os/os_funcs.cpp")
file(READ "${_mp7_os_funcs_source}" _mp7_os_funcs)
if(NOT _mp7_os_funcs MATCHES "MP7_DI_INTERRUPT_PATCH")
    string(REPLACE
        "#include \"gcrecomp/threads.h\""
        "#include \"gcrecomp/threads.h\"\n#include \"mp7_di.h\" // MP7_DI_INTERRUPT_PATCH"
        _mp7_os_funcs "${_mp7_os_funcs}")
    string(REPLACE
        "    dsp_poll(ctx, mem);"
        "    dsp_poll(ctx, mem);\n    mp7_di_poll(nullptr, mem);"
        _mp7_os_funcs "${_mp7_os_funcs}")
    file(WRITE "${_mp7_os_funcs_source}" "${_mp7_os_funcs}")
endif()


# DI interrupts must enter through the guest scheduler. Its interrupt path
# supplies the interrupted thread's real context/stack and prevents thread
# switches while the handler is executing.
set(_mp7_threads_header_source "${gcrecomp_SOURCE_DIR}/include/gcrecomp/threads.h")
file(READ "${_mp7_threads_header_source}" _mp7_threads_header)
if(NOT _mp7_threads_header MATCHES "MP7_DI_SCHEDULER_INTERRUPT_API")
    string(REPLACE
        "bool interrupts_enabled();"
        "bool interrupts_enabled();\\n// MP7_DI_SCHEDULER_INTERRUPT_API\\nbool dispatch_interrupt(uint32_t interrupt_id, uint32_t handler, Memory* mem);"
        _mp7_threads_header "${_mp7_threads_header}")
    if(NOT _mp7_threads_header MATCHES "MP7_DI_SCHEDULER_INTERRUPT_API")
        message(FATAL_ERROR "Could not expose the gcrecomp scheduler interrupt entry for MP7 DI.")
    endif()
    file(WRITE "${_mp7_threads_header_source}" "${_mp7_threads_header}")
endif()

set(_mp7_threads_source "${gcrecomp_SOURCE_DIR}/src/os/threads.cpp")
file(READ "${_mp7_threads_source}" _mp7_threads)
if(NOT _mp7_threads MATCHES "MP7_DI_SCHEDULER_INTERRUPT_IMPL")
    string(REPLACE
        "bool interrupts_enabled() { return t_int_enabled; }"
        "bool interrupts_enabled() { return t_int_enabled; }\\n\\nbool dispatch_interrupt(uint32_t interrupt_id, uint32_t handler, Memory* mem) {\\n    if (!mem || !handler || !t_int_enabled || !t_guest || !t_guest->ctx) return false;\\n    PPCContext* interrupted_ctx = t_guest->ctx;\\n    Op op(interrupted_ctx, mem);\\n    State& s = S();\\n    if (s.irq_depth || !t_int_enabled || !s.cur || s.cur != t_guest) return false;\\n    run_interrupt(op.lk, handler, interrupt_id, s.cur->addr, [] {}, [](PPCContext*) {});\\n    return true;\\n} // MP7_DI_SCHEDULER_INTERRUPT_IMPL"
        _mp7_threads "${_mp7_threads}")
    if(NOT _mp7_threads MATCHES "MP7_DI_SCHEDULER_INTERRUPT_IMPL")
        message(FATAL_ERROR "Could not patch the gcrecomp scheduler interrupt entry for MP7 DI.")
    endif()
    file(WRITE "${_mp7_threads_source}" "${_mp7_threads}")
endif()

message(STATUS "MP7 GameCube DI device attached to gcrecomp runtime")
