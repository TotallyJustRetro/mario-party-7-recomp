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


# Track the live PPCContext through FuncTable dispatch. The previous diagnostic
# added TLS storage but did not actually assign it in FuncTable::call, which is
# why guest_fn stayed zero and the logger fell back to g_ctx.
file(READ "${_mp7_gcrecomp_func_table}" _mp7_func_source)
if(NOT _mp7_func_source MATCHES "MP7_ACTIVE_FUNC_TABLE_CONTEXT")
    set(_mp7_call_needle [=[
void FuncTable::call(uint32_t gc_addr, PPCContext* ctx, Memory* mem) const {
    if (gc_addr == 0) return; // Null function pointer — skip silently
]=])
    string(FIND "${_mp7_func_source}" "${_mp7_call_needle}" _mp7_call_pos)
    if(_mp7_call_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 diagnostics: FuncTable::call entry not found.")
    endif()
    set(_mp7_call_replacement [=[
void FuncTable::call(uint32_t gc_addr, PPCContext* ctx, Memory* mem) const {
    if (gc_addr == 0) return; // Null function pointer — skip silently

    // MP7_ACTIVE_FUNC_TABLE_CONTEXT: keep the real guest context active during
    // this dispatch, including nested scheduler interrupt/callback dispatches.
    const uint32_t mp7_previous_function = g_mp7_last_guest_function;
    const PPCContext* mp7_previous_context = g_mp7_guest_context;
    g_mp7_last_guest_function = gc_addr;
    g_mp7_guest_context = ctx;
    struct MP7RestoreFuncTableContext {
        uint32_t function;
        const PPCContext* context;
        ~MP7RestoreFuncTableContext() {
            g_mp7_last_guest_function = function;
            g_mp7_guest_context = context;
        }
    } mp7_restore_func_table_context{mp7_previous_function, mp7_previous_context};
]=])
    string(REPLACE "${_mp7_call_needle}" "${_mp7_call_replacement}"
        _mp7_func_source "${_mp7_func_source}")
    file(WRITE "${_mp7_gcrecomp_func_table}" "${_mp7_func_source}")
endif()

file(READ "${_mp7_gcrecomp_memory}" _mp7_memory_source)
if(NOT _mp7_memory_source MATCHES "MP7_BAD_ADDRESS_GUEST_CONTEXT")
    message(FATAL_ERROR "MP7 memory diagnostic block was unexpectedly absent.")
endif()
set(_mp7_memory_old [=[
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
set(_mp7_memory_new [=[
        // MP7_BAD_ADDRESS_GUEST_CONTEXT: report the full active PPC context.
        const PPCContext* guest = last_guest_context();
        if (!guest) guest = &g_ctx;
        std::fprintf(stderr,
                     "[Memory] Bad address: 0x%08X occurrence=%u guest_fn=0x%08X "
                     "PC=0x%08X LR=0x%08X CTR=0x%08X CR=0x%08X XER=0x%08X FPSCR=0x%08X",
                     addr, bad_count, last_guest_function(), guest->pc, guest->lr,
                     guest->ctr, guest->cr, guest->xer, guest->fpscr);
        for (unsigned reg = 0; reg < 32; ++reg) {
            std::fprintf(stderr, " r%u=0x%08X", reg, guest->r[reg]);
        }
        std::fputc('\n', stderr);]=])
string(FIND "${_mp7_memory_source}" "${_mp7_memory_old}" _mp7_memory_old_pos)
if(_mp7_memory_old_pos EQUAL -1)
    message(FATAL_ERROR "Cannot update MP7 diagnostics: existing bad-address context block not found.")
endif()
string(REPLACE "${_mp7_memory_old}" "${_mp7_memory_new}"
    _mp7_memory_source "${_mp7_memory_source}")
file(WRITE "${_mp7_gcrecomp_memory}" "${_mp7_memory_source}")


# Audit the two registered VI callback targets. Capture their r30 before/after
# and the callback stack slot used by _savegpr_25/_restgpr_25, without changing
# guest state or memory.
file(READ "\${_mp7_gcrecomp_func_table}" _mp7_func_source)
if(NOT _mp7_func_source MATCHES "MP7_VI_CALLBACK_R30_AUDIT")
    set(_mp7_audit_needle [=[
void FuncTable::call(uint32_t gc_addr, PPCContext* ctx, Memory* mem) const {
    if (gc_addr == 0) return; // Null function pointer — skip silently
]=])
    string(FIND "\${_mp7_func_source}" "\${_mp7_audit_needle}" _mp7_audit_pos)
    if(_mp7_audit_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 callback audit: FuncTable::call entry was not found.")
    endif()
    set(_mp7_audit_replacement [=[
void FuncTable::call(uint32_t gc_addr, PPCContext* ctx, Memory* mem) const {
    if (gc_addr == 0) return; // Null function pointer — skip silently

    // MP7_VI_CALLBACK_R30_AUDIT: observe the callback's nonvolatile r30 and
    // the save slot written by _savegpr_25 (entry SP - 8).
    const bool mp7_watch_vi_callback = (gc_addr == 0x8007234Cu || gc_addr == 0x80005F18u);
    struct MP7ViCallbackAudit {
        bool watch;
        uint32_t target;
        uint32_t entry_r30;
        uint32_t entry_sp;
        Memory* memory;
        ~MP7ViCallbackAudit() {
            if (!watch) return;
            const uint32_t save_slot_addr = entry_sp - 8u;
            const uint32_t save_slot_value = memory ? memory->read32(save_slot_addr) : 0;
            std::fprintf(stderr,
                         "[MP7 callback audit] target=0x%08X entry_r30=0x%08X exit_r30=0x%08X "
                         "entry_sp=0x%08X exit_sp=0x%08X save_slot[entry_sp-8]=0x%08X\\n",
                         target, entry_r30, ctx_r30_placeholder, entry_sp,
                         ctx_sp_placeholder, save_slot_value);
            std::fflush(stderr);
        }
    };
]=])
    # Replace placeholders with a scoped local holding the context pointer.
    string(REPLACE "        Memory* memory;\\n" "        Memory* memory;\\n        PPCContext* context;\\n" _mp7_audit_replacement "\${_mp7_audit_replacement}")
    string(REPLACE "ctx_r30_placeholder" "context->r[30]" _mp7_audit_replacement "\${_mp7_audit_replacement}")
    string(REPLACE "ctx_sp_placeholder" "context->r[1]" _mp7_audit_replacement "\${_mp7_audit_replacement}")
    string(APPEND _mp7_audit_replacement [=[
    MP7ViCallbackAudit mp7_vi_callback_audit{
        mp7_watch_vi_callback, gc_addr, ctx->r[30], ctx->r[1], mem, ctx
    };
]=])
    string(REPLACE "\${_mp7_audit_needle}" "\${_mp7_audit_replacement}"
        _mp7_func_source "\${_mp7_func_source}")
    file(WRITE "\${_mp7_gcrecomp_func_table}" "\${_mp7_func_source}")
endif()
