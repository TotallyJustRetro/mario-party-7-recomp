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



# Audit both registered VI callbacks without changing guest registers or memory.
# This is appended after the active PPCContext scope has been installed in FuncTable::call.
file(READ "${_mp7_gcrecomp_func_table}" _mp7_func_source)
if(NOT _mp7_func_source MATCHES "MP7_VI_CALLBACK_R30_AUDIT")
    set(_mp7_audit_needle [=[
    } mp7_restore_func_table_context{mp7_previous_function, mp7_previous_context};
]=])
    string(FIND "${_mp7_func_source}" "${_mp7_audit_needle}" _mp7_audit_pos)
    if(_mp7_audit_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 callback audit: active FuncTable context scope not found.")
    endif()
    set(_mp7_audit_replacement [=[
    } mp7_restore_func_table_context{mp7_previous_function, mp7_previous_context};

    // MP7_VI_CALLBACK_R30_AUDIT: inspect nonvolatile r30 and the callback's
    // saved GPR slot after it returns.
    const uint32_t mp7_call_site_lr = ctx->lr;
    const bool mp7_watch_vi_callback =
        (gc_addr == 0x8007234Cu || gc_addr == 0x80005F18u ||
         gc_addr == 0x800B13CCu || gc_addr == 0x800B1540u || gc_addr == 0x800B16B4u ||
         mp7_call_site_lr == 0x800ACC7Cu || mp7_call_site_lr == 0x800ACCC4u ||
         mp7_call_site_lr == 0x800ACDE4u || mp7_call_site_lr == 0x800B1220u);
    struct MP7ViCallbackAudit {
        bool watch;
        uint32_t target;
        uint32_t caller_lr;
        uint32_t entry_r30;
        uint32_t entry_sp;
        Memory* memory;
        PPCContext* context;
        ~MP7ViCallbackAudit() {
            if (!watch) return;
            const bool has_r30_stack_save = (target == 0x80005F18u);
            const uint32_t save_slot_addr = entry_sp - 8u;
            const uint32_t save_slot_value = (has_r30_stack_save && memory) ? memory->read32(save_slot_addr) : 0;
            std::fprintf(stderr,
                         "[MP7 callback audit] target=0x%08X caller_lr=0x%08X entry_r30=0x%08X exit_r30=0x%08X "
                         "entry_sp=0x%08X exit_sp=0x%08X saved_r30=0x%08X\n",
                         target, caller_lr, entry_r30, context->r[30], entry_sp,
                         context->r[1], save_slot_value);
            std::fflush(stderr);
        }
    } mp7_vi_callback_audit{
        mp7_watch_vi_callback, gc_addr, mp7_call_site_lr, ctx->r[30], ctx->r[1], mem, ctx
    };
]=])
    string(REPLACE "${_mp7_audit_needle}" "${_mp7_audit_replacement}"
        _mp7_func_source "${_mp7_func_source}")
    file(WRITE "${_mp7_gcrecomp_func_table}" "${_mp7_func_source}")
endif()

# Trace the guest main-thread pointer and every scheduler-selected thread. This
# diagnoses invalid context pointers passed into the VI interrupt handler.
set(_mp7_gcrecomp_threads "${gcrecomp_SOURCE_DIR}/src/os/threads.cpp")
if(NOT EXISTS "${_mp7_gcrecomp_threads}")
    message(FATAL_ERROR "Cannot install MP7 scheduler diagnostics: ${_mp7_gcrecomp_threads} is missing.")
endif()
file(READ "${_mp7_gcrecomp_threads}" _mp7_threads_source)
if(NOT _mp7_threads_source MATCHES "MP7_SCHEDULER_THREAD_AUDIT")
    set(_mp7_main_needle [=[    t->addr = mem->read32(hw::OS_CURRENT_THREAD);]=])
    string(FIND "${_mp7_threads_source}" "${_mp7_main_needle}" _mp7_main_pos)
    if(_mp7_main_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 scheduler diagnostics: init_main thread assignment not found.")
    endif()
    set(_mp7_main_replacement [=[
    // MP7_SCHEDULER_THREAD_AUDIT: capture the low-memory current-thread pointer.
    const uint32_t mp7_initial_thread_addr = mem->read32(hw::OS_CURRENT_THREAD);
    std::fprintf(stderr, "[MP7 scheduler] init_main OS_CURRENT_THREAD=0x%08X\n", mp7_initial_thread_addr);
    std::fflush(stderr);
    t->addr = mp7_initial_thread_addr;]=])
    string(REPLACE "${_mp7_main_needle}" "${_mp7_main_replacement}"
        _mp7_threads_source "${_mp7_threads_source}")

    set(_mp7_switch_needle [=[
void switch_to(GThread* next) {
    State& s = S();
    s.cur = next;]=])
    string(FIND "${_mp7_threads_source}" "${_mp7_switch_needle}" _mp7_switch_pos)
    if(_mp7_switch_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 scheduler diagnostics: switch_to entry not found.")
    endif()
    set(_mp7_switch_replacement [=[
void switch_to(GThread* next) {
    State& s = S();
    // MP7_SCHEDULER_THREAD_AUDIT: log thread identity before changing the current thread.
    static unsigned mp7_switch_audit_count = 0;
    if (mp7_switch_audit_count++ < 64) {
        std::fprintf(stderr, "[MP7 scheduler] switch old=0x%08X new=0x%08X lowmem=0x%08X\n",
                     s.cur ? s.cur->addr : 0, next ? next->addr : 0,
                     s.mem ? s.mem->read32(hw::OS_CURRENT_THREAD) : 0);
        std::fflush(stderr);
    }
    s.cur = next;]=])
    string(REPLACE "${_mp7_switch_needle}" "${_mp7_switch_replacement}"
        _mp7_threads_source "${_mp7_threads_source}")

    set(_mp7_interrupt_needle [=[
    Memory* mem = s.mem;
    ++s.irq_depth;]=])
    string(FIND "${_mp7_threads_source}" "${_mp7_interrupt_needle}" _mp7_interrupt_pos)
    if(_mp7_interrupt_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 scheduler diagnostics: run_interrupt memory setup not found.")
    endif()
    set(_mp7_interrupt_replacement [=[
    Memory* mem = s.mem;
    // MP7_SCHEDULER_THREAD_AUDIT: show the exact thread pointer passed as VI handler r4.
    static unsigned mp7_interrupt_audit_count = 0;
    if (handler && mp7_interrupt_audit_count++ < 64) {
        std::fprintf(stderr, "[MP7 scheduler] interrupt handler=0x%08X cur=0x%08X lowmem=0x%08X r3=0x%08X r4=0x%08X sp=0x%08X lr=0x%08X\n",
                     handler, self ? self->addr : 0, mem ? mem->read32(hw::OS_CURRENT_THREAD) : 0,
                     r3, r4, c.r[1], c.lr);
        std::fflush(stderr);
    }
    ++s.irq_depth;]=])
    string(REPLACE "${_mp7_interrupt_needle}" "${_mp7_interrupt_replacement}"
        _mp7_threads_source "${_mp7_threads_source}")

    set(_mp7_create_needle [=[
    uint32_t addr = ctx->r[3], stack = ctx->r[6], size = ctx->r[7];
    int32_t prio = (int32_t)ctx->r[8];]=])
    string(FIND "${_mp7_threads_source}" "${_mp7_create_needle}" _mp7_create_pos)
    if(_mp7_create_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 scheduler diagnostics: OSCreateThread arguments not found.")
    endif()
    set(_mp7_create_replacement [=[
    uint32_t addr = ctx->r[3], stack = ctx->r[6], size = ctx->r[7];
    int32_t prio = (int32_t)ctx->r[8];
    // MP7_SCHEDULER_THREAD_AUDIT: catch invalid guest thread structures at creation.
    static unsigned mp7_create_audit_count = 0;
    if (mp7_create_audit_count++ < 64) {
        std::fprintf(stderr, "[MP7 scheduler] OSCreateThread thread=0x%08X func=0x%08X stack=0x%08X size=0x%08X priority=%d\n",
                     addr, ctx->r[4], stack, size, prio);
        std::fflush(stderr);
    }]=])
    string(REPLACE "${_mp7_create_needle}" "${_mp7_create_replacement}"
        _mp7_threads_source "${_mp7_threads_source}")
    file(WRITE "${_mp7_gcrecomp_threads}" "${_mp7_threads_source}")
endif()

# Log the runtime thread scheduler's decisions separately from guest memory writes.
# This distinguishes a guest stw from switch_to() writing OS_CURRENT_THREAD on the host side.
set(_mp7_gcrecomp_threads "${gcrecomp_SOURCE_DIR}/src/os/threads.cpp")
if(NOT EXISTS "${_mp7_gcrecomp_threads}")
    message(FATAL_ERROR "Cannot install MP7 scheduler diagnostics: threads.cpp is missing.")
endif()
file(READ "${_mp7_gcrecomp_threads}" _mp7_threads_audit_source)

if(NOT _mp7_threads_audit_source MATCHES "MP7_SCHEDULER_SWITCH_AUDIT")
    set(_mp7_switch_needle [=[
void switch_to(GThread* next) {
    State& s = S();
    s.cur = next;]=])
    set(_mp7_switch_replacement [=[
void switch_to(GThread* next) {
    State& s = S();
    // MP7_SCHEDULER_SWITCH_AUDIT: host-side writer provenance for OS_CURRENT_THREAD.
    const uint32_t previous_addr = s.cur ? s.cur->addr : 0;
    std::fprintf(stderr,
                 "[MP7 scheduler audit] switch from=0x%08X to=0x%08X threads=%zu "
                 "next_main=%u next_waiting=%u next_exited=%u next_suspended=%u "
                 "next_priority=%d next_func=0x%08X next_arg=0x%08X "
                 "guest_fn=0x%08X guest_lr=0x%08X\\n",
                 previous_addr, next ? next->addr : 0, s.threads.size(),
                 next && next->is_main ? 1u : 0u,
                 next && next->waiting ? 1u : 0u,
                 next && next->exited ? 1u : 0u,
                 next ? static_cast<uint32_t>(s.mem->read32(next->addr + thread_off::SUSPEND_COUNT)) : 0u,
                 next ? static_cast<int>(s.mem->read32(next->addr + thread_off::PRIORITY)) : 0,
                 next ? next->func : 0u, next ? next->arg : 0u,
                 last_guest_function(), last_guest_context() ? last_guest_context()->lr : 0u);
    std::fflush(stderr);
    s.cur = next;]=])
    string(FIND "${_mp7_threads_audit_source}" "${_mp7_switch_needle}" _mp7_switch_pos)
    if(_mp7_switch_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 scheduler diagnostics: switch_to body not found.")
    endif()
    string(REPLACE "${_mp7_switch_needle}" "${_mp7_switch_replacement}"
        _mp7_threads_audit_source "${_mp7_threads_audit_source}")
endif()

if(NOT _mp7_threads_audit_source MATCHES "MP7_SCHEDULER_CREATE_AUDIT")
    set(_mp7_create_audit_needle [=[
    int32_t prio = (int32_t)ctx->r[8];
    if (prio < 0 || prio > 31) {]=])
    set(_mp7_create_audit_replacement [=[
    int32_t prio = (int32_t)ctx->r[8];
    // MP7_SCHEDULER_CREATE_AUDIT: preserve the guest arguments that created each host-scheduled thread.
    std::fprintf(stderr,
                 "[MP7 scheduler audit] create tcb=0x%08X entry=0x%08X arg=0x%08X "
                 "stack_top=0x%08X stack_size=0x%08X priority=%d attr=0x%08X "
                 "r2=0x%08X r13=0x%08X caller_fn=0x%08X caller_lr=0x%08X\\n",
                 addr, ctx->r[4], ctx->r[5], stack, size, prio, ctx->r[9],
                 ctx->r[2], ctx->r[13], last_guest_function(), ctx->lr);
    std::fflush(stderr);
    if (prio < 0 || prio > 31) {]=])
    string(FIND "${_mp7_threads_audit_source}" "${_mp7_create_audit_needle}" _mp7_create_audit_pos)
    if(_mp7_create_audit_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 scheduler diagnostics: OSCreateThread argument block not found.")
    endif()
    string(REPLACE "${_mp7_create_audit_needle}" "${_mp7_create_audit_replacement}"
        _mp7_threads_audit_source "${_mp7_threads_audit_source}")
endif()
file(WRITE "${_mp7_gcrecomp_threads}" "${_mp7_threads_audit_source}")

# Log writes to the current-thread pointer and the runtime main-thread TCB reservation.
file(READ "${_mp7_gcrecomp_memory}" _mp7_memory_source)
if(NOT _mp7_memory_source MATCHES "MP7_MEMORY_WRITE_AUDIT")
    set(_mp7_watch_needle "    if (!hit || !debug_armed()) return;")
    string(FIND "${_mp7_memory_source}" "${_mp7_watch_needle}" _mp7_watch_pos)
    if(_mp7_watch_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 memory audit: Memory::watch_hit guard not found.")
    endif()
    set(_mp7_watch_replacement [=[
    if (!hit || !debug_armed()) return;

    // MP7_MEMORY_WRITE_AUDIT: report only writes to watched low-memory structures.
    uint32_t old_value = 0;
    uint32_t old_off = 0;
    bool old_is_ram = false;
    if (addr >= MAIN_RAM_BASE && addr < ram_end) {
        old_off = addr - MAIN_RAM_BASE;
        old_is_ram = true;
    } else if (addr >= UNCACHED_BASE && addr - UNCACHED_BASE < ram_size) {
        old_off = addr - UNCACHED_BASE;
        old_is_ram = true;
    } else if (addr < ram_size) {
        old_off = addr;
        old_is_ram = true;
    }
    if (old_is_ram) {
        for (uint32_t i = 0; i < len && i < 4 && uint64_t(old_off) + i < ram_size; ++i) {
            old_value = (old_value << 8) | ram[old_off + i];
        }
    }
    const PPCContext* guest = last_guest_context();
    if (!guest) guest = &g_ctx;
    const char* target = (lo < 0x000000E8u && hi > 0x000000E4u)
        ? "OS_CURRENT_THREAD" : "main-thread-reservation";
    std::fprintf(stderr,
                 "[MP7 memory audit] %s write addr=0x%08X size=%u old=0x%08X new=0x%08X "
                 "guest_fn=0x%08X PC=0x%08X LR=0x%08X CTR=0x%08X CR=0x%08X "
                 "XER=0x%08X FPSCR=0x%08X",
                 target, addr, len, old_value, static_cast<uint32_t>(value),
                 last_guest_function(), guest->pc, guest->lr, guest->ctr,
                 guest->cr, guest->xer, guest->fpscr);
    for (unsigned reg = 0; reg < 32; ++reg) {
        std::fprintf(stderr, " r%u=0x%08X", reg, guest->r[reg]);
    }
    std::fputc('\n', stderr);
    std::fflush(stderr);]=])
    string(REPLACE "${_mp7_watch_needle}" "${_mp7_watch_replacement}"
        _mp7_memory_source "${_mp7_memory_source}")
    file(WRITE "${_mp7_gcrecomp_memory}" "${_mp7_memory_source}")
endif()
