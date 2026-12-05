# Add targeted, thread-local diagnostics for the first out-of-range guest-memory accesses.
# This is intentionally instrumentation only: it does not change guest memory or execution.
set(_mp7_gcrecomp_header "${gcrecomp_SOURCE_DIR}/include/gcrecomp/runtime.h")
set(_mp7_gcrecomp_func_table "${gcrecomp_SOURCE_DIR}/src/runtime/func_table.cpp")
set(_mp7_gcrecomp_memory "${gcrecomp_SOURCE_DIR}/src/runtime/memory.cpp")

foreach(_path IN ITEMS "${_mp7_gcrecomp_header}" "${_mp7_gcrecomp_func_table}" "${_mp7_gcrecomp_memory}")
    if(NOT EXISTS "${_path}")
        message(FATAL_ERROR "Cannot install MP7 guest-memory diagnostics: missing ${_path}")
    endif()
endforeach()

file(READ "${_mp7_gcrecomp_header}" _mp7_header_source)
if(NOT _mp7_header_source MATCHES "MP7_LAST_GUEST_FUNCTION_DIAG")
    set(_mp7_header_needle "void trace_enter(uint32_t addr);")
    string(FIND "${_mp7_header_source}" "${_mp7_header_needle}" _mp7_header_pos)
    if(_mp7_header_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 diagnostics: trace_enter declaration not found.")
    endif()
    set(_mp7_header_replacement [=[
void trace_enter(uint32_t addr);
// MP7_LAST_GUEST_FUNCTION_DIAG: active recompiled dispatch and actual guest CPU context.
uint32_t last_guest_function();
const PPCContext* last_guest_context();]=])
    string(REPLACE "${_mp7_header_needle}" "${_mp7_header_replacement}"
        _mp7_header_source "${_mp7_header_source}")
    file(WRITE "${_mp7_gcrecomp_header}" "${_mp7_header_source}")
endif()

file(READ "${_mp7_gcrecomp_func_table}" _mp7_func_source)
if(NOT _mp7_func_source MATCHES "MP7_LAST_GUEST_FUNCTION_DIAG")
    set(_mp7_func_needle "void trace_enter(uint32_t addr) {")
    string(FIND "${_mp7_func_source}" "${_mp7_func_needle}" _mp7_func_pos)
    if(_mp7_func_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 diagnostics: trace_enter implementation not found.")
    endif()
    set(_mp7_func_replacement [=[
static thread_local uint32_t g_mp7_last_guest_function = 0;
static thread_local const PPCContext* g_mp7_guest_context = nullptr;

// MP7_LAST_GUEST_FUNCTION_DIAG: track the active dispatch and, critically,
// the temporary PPCContext used by the scheduler's VI/alarm interrupt entry.
uint32_t last_guest_function() {
    return g_mp7_last_guest_function;
}

const PPCContext* last_guest_context() {
    return g_mp7_guest_context;
}

void trace_enter(uint32_t addr) {
    g_mp7_last_guest_function = addr;]=])
    string(REPLACE "${_mp7_func_needle}" "${_mp7_func_replacement}"
        _mp7_func_source "${_mp7_func_source}")
    file(WRITE "${_mp7_gcrecomp_func_table}" "${_mp7_func_source}")
endif()

file(READ "${_mp7_gcrecomp_memory}" _mp7_memory_source)
if(NOT _mp7_memory_source MATCHES "MP7_BAD_ADDRESS_GUEST_CONTEXT")
    set(_mp7_memory_needle [=[
        fprintf(stderr, "[Memory] Bad address: 0x%08X (occurrence #%u)\n", addr, bad_count);]=])
    string(FIND "${_mp7_memory_source}" "${_mp7_memory_needle}" _mp7_memory_pos)
    if(_mp7_memory_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 diagnostics: bad-address log statement not found.")
    endif()
    set(_mp7_memory_replacement [=[
        // MP7_BAD_ADDRESS_GUEST_CONTEXT: use the PPCContext actually passed to
        // the current FuncTable dispatch, not the global main-thread g_ctx.
        const PPCContext* guest = last_guest_context();
        if (!guest) guest = &g_ctx;
        fprintf(stderr,
                "[Memory] Bad address: 0x%08X (occurrence #%u) guest_fn=0x%08X "
                "LR=0x%08X r0=0x%08X r1=0x%08X r2=0x%08X r3=0x%08X r4=0x%08X "
                "r5=0x%08X r6=0x%08X r7=0x%08X r8=0x%08X r9=0x%08X r10=0x%08X "
                "r11=0x%08X r12=0x%08X r13=0x%08X r27=0x%08X r28=0x%08X "
                "r29=0x%08X r30=0x%08X r31=0x%08X\n",
                addr, bad_count, last_guest_function(), guest->lr,
                guest->r[0], guest->r[1], guest->r[2], guest->r[3], guest->r[4],
                guest->r[5], guest->r[6], guest->r[7], guest->r[8], guest->r[9],
                guest->r[10], guest->r[11], guest->r[12], guest->r[13],
                guest->r[27], guest->r[28], guest->r[29], guest->r[30], guest->r[31]);]=])
    string(REPLACE "${_mp7_memory_needle}" "${_mp7_memory_replacement}"
        _mp7_memory_source "${_mp7_memory_source}")
    file(WRITE "${_mp7_gcrecomp_memory}" "${_mp7_memory_source}")
endif()
