# Add targeted, thread-local diagnostics for the first out-of-range guest-memory accesses.
# This is intentionally instrumentation only: it does not change guest memory or execution.
set(_mp7_gcrecomp_header "\${gcrecomp_SOURCE_DIR}/include/gcrecomp/runtime.h")
set(_mp7_gcrecomp_func_table "\${gcrecomp_SOURCE_DIR}/src/runtime/func_table.cpp")
set(_mp7_gcrecomp_memory "\${gcrecomp_SOURCE_DIR}/src/runtime/memory.cpp")

foreach(_path IN ITEMS "\${_mp7_gcrecomp_header}" "\${_mp7_gcrecomp_func_table}" "\${_mp7_gcrecomp_memory}")
    if(NOT EXISTS "\${_path}")
        message(FATAL_ERROR "Cannot install MP7 guest-memory diagnostics: missing \${_path}")
    endif()
endforeach()

file(READ "\${_mp7_gcrecomp_header}" _mp7_header_source)
if(NOT _mp7_header_source MATCHES "MP7_LAST_GUEST_FUNCTION_DIAG")
    set(_mp7_header_needle "void trace_enter(uint32_t addr);")
    string(FIND "\${_mp7_header_source}" "\${_mp7_header_needle}" _mp7_header_pos)
    if(_mp7_header_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 diagnostics: trace_enter declaration not found.")
    endif()
    set(_mp7_header_replacement [=[
void trace_enter(uint32_t addr);
// MP7_LAST_GUEST_FUNCTION_DIAG: function currently executing on this guest host thread.
uint32_t last_guest_function();]=])
    string(REPLACE "\${_mp7_header_needle}" "\${_mp7_header_replacement}"
        _mp7_header_source "\${_mp7_header_source}")
    file(WRITE "\${_mp7_gcrecomp_header}" "\${_mp7_header_source}")
endif()

file(READ "\${_mp7_gcrecomp_func_table}" _mp7_func_source)
if(NOT _mp7_func_source MATCHES "MP7_LAST_GUEST_FUNCTION_DIAG")
    set(_mp7_func_needle "void trace_enter(uint32_t addr) {")
    string(FIND "\${_mp7_func_source}" "\${_mp7_func_needle}" _mp7_func_pos)
    if(_mp7_func_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 diagnostics: trace_enter implementation not found.")
    endif()
    set(_mp7_func_replacement [=[
static thread_local uint32_t g_mp7_last_guest_function = 0;

// MP7_LAST_GUEST_FUNCTION_DIAG: keep this per guest host thread so memory faults
// identify the recompiled function that actually performed the access.
uint32_t last_guest_function() {
    return g_mp7_last_guest_function;
}

void trace_enter(uint32_t addr) {
    g_mp7_last_guest_function = addr;]=])
    string(REPLACE "\${_mp7_func_needle}" "\${_mp7_func_replacement}"
        _mp7_func_source "\${_mp7_func_source}")
    file(WRITE "\${_mp7_gcrecomp_func_table}" "\${_mp7_func_source}")
endif()

file(READ "\${_mp7_gcrecomp_memory}" _mp7_memory_source)
if(NOT _mp7_memory_source MATCHES "MP7_BAD_ADDRESS_GUEST_CONTEXT")
    set(_mp7_memory_needle [=[
        fprintf(stderr, "[Memory] Bad address: 0x%08X (occurrence #%u)\n", addr, bad_count);]=])
    string(FIND "\${_mp7_memory_source}" "\${_mp7_memory_needle}" _mp7_memory_pos)
    if(_mp7_memory_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 diagnostics: bad-address log statement not found.")
    endif()
    set(_mp7_memory_replacement [=[
        // MP7_BAD_ADDRESS_GUEST_CONTEXT: capture the function and PPC state on the
        // same guest host thread at the point of the invalid access.
        fprintf(stderr,
                "[Memory] Bad address: 0x%08X (occurrence #%u) guest_fn=0x%08X "
                "LR=0x%08X r1=0x%08X r2=0x%08X r3=0x%08X r4=0x%08X r5=0x%08X r6=0x%08X\n",
                addr, bad_count, last_guest_function(), g_ctx.lr,
                g_ctx.r[1], g_ctx.r[2], g_ctx.r[3], g_ctx.r[4], g_ctx.r[5], g_ctx.r[6]);]=])
    string(REPLACE "\${_mp7_memory_needle}" "\${_mp7_memory_replacement}"
        _mp7_memory_source "\${_mp7_memory_source}")
    file(WRITE "\${_mp7_gcrecomp_memory}" "\${_mp7_memory_source}")
endif()
