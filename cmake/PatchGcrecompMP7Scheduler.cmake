# Route the SDK's internal __OSReschedule entry point to gcrecomp's native
# per-host-thread scheduler. The SDK SelectThread/OSLoadContext path assumes
# saved guest OSContext records are live; gcrecomp instead keeps each running
# thread's PPCContext on its host thread (see src/os/threads.cpp).
set(_mp7_sched_header "${gcrecomp_SOURCE_DIR}/include/gcrecomp/threads.h")
set(_mp7_sched_impl "${gcrecomp_SOURCE_DIR}/src/os/threads.cpp")
set(_mp7_sched_registry "${gcrecomp_SOURCE_DIR}/src/os/thread_funcs.cpp")

foreach(_path IN ITEMS "${_mp7_sched_header}" "${_mp7_sched_impl}" "${_mp7_sched_registry}")
    if(NOT EXISTS "${_path}")
        message(FATAL_ERROR "Cannot install MP7 scheduler HLE: missing ${_path}")
    endif()
endforeach()

# Declare the replacement in the public scheduler HLE interface.
file(READ "${_mp7_sched_header}" _mp7_sched_header_source)
if(NOT _mp7_sched_header_source MATCHES "MP7_HLE_OS_RESCHEDULE_DECL")
    set(_mp7_decl_needle "void os_yield_thread(PPCContext*, Memory*);")
    string(FIND "${_mp7_sched_header_source}" "${_mp7_decl_needle}" _mp7_decl_pos)
    if(_mp7_decl_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 scheduler HLE: os_yield_thread declaration not found.")
    endif()
    set(_mp7_decl_replacement [=[
void os_yield_thread(PPCContext*, Memory*);
// MP7_HLE_OS_RESCHEDULE_DECL: replace the SDK's guest SelectThread path.
void os_reschedule(PPCContext*, Memory*);]=])
    string(REPLACE "${_mp7_decl_needle}" "${_mp7_decl_replacement}"
        _mp7_sched_header_source "${_mp7_sched_header_source}")
    file(WRITE "${_mp7_sched_header}" "${_mp7_sched_header_source}")
endif()

# Keep the operation beside the public thread scheduler replacements, where
# Op and reschedule() are available and the current thread's PPCContext is saved.
file(READ "${_mp7_sched_impl}" _mp7_sched_impl_source)
if(NOT _mp7_sched_impl_source MATCHES "MP7_HLE_OS_RESCHEDULE_IMPL")
    set(_mp7_impl_needle "void os_yield_thread(PPCContext* ctx, Memory* mem) {")
    string(FIND "${_mp7_sched_impl_source}" "${_mp7_impl_needle}" _mp7_impl_pos)
    if(_mp7_impl_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 scheduler HLE: os_yield_thread implementation not found.")
    endif()
    set(_mp7_impl_replacement [=[
void os_reschedule(PPCContext* ctx, Memory* mem) {
    // MP7_HLE_OS_RESCHEDULE_IMPL: use the same host scheduler as OSResumeThread,
    // OSSleepThread, OSYieldThread, and the other public thread HLEs.
    static std::atomic<unsigned> audit_count{0};
    Op op(ctx, mem);
    State& s = S();
    if (audit_count.fetch_add(1, std::memory_order_relaxed) < 64) {
        std::fprintf(stderr,
                     "[MP7 scheduler HLE] __OSReschedule current=0x%08X "
                     "threads=%zu r1=0x%08X r13=0x%08X lr=0x%08X\n",
                     s.cur ? s.cur->addr : 0, s.threads.size(),
                     ctx->r[1], ctx->r[13], ctx->lr);
        std::fflush(stderr);
    }
    reschedule(op.lk);
}

void os_yield_thread(PPCContext* ctx, Memory* mem) {]=])
    string(REPLACE "${_mp7_impl_needle}" "${_mp7_impl_replacement}"
        _mp7_sched_impl_source "${_mp7_sched_impl_source}")
    file(WRITE "${_mp7_sched_impl}" "${_mp7_sched_impl_source}")
endif()

# __OSReschedule is emitted by the generated DOL as a named HLE hook. Routing
# it here prevents the guest SDK's SelectThread/OSLoadContext code from trying
# to restore PPC registers that the runtime owns in host-side thread contexts.
file(READ "${_mp7_sched_registry}" _mp7_sched_registry_source)
if(NOT _mp7_sched_registry_source MATCHES "MP7_HLE_OS_RESCHEDULE_REGISTRY")
    set(_mp7_registry_needle "    {\"OSYieldThread\", sched::os_yield_thread},")
    string(FIND "${_mp7_sched_registry_source}" "${_mp7_registry_needle}" _mp7_registry_pos)
    if(_mp7_registry_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 scheduler HLE: OSYieldThread registry entry not found.")
    endif()
    set(_mp7_registry_replacement [=[
    {"OSYieldThread", sched::os_yield_thread},
    // MP7_HLE_OS_RESCHEDULE_REGISTRY: substitute the native host-thread scheduler.
    {"__OSReschedule", sched::os_reschedule},]=])
    string(REPLACE "${_mp7_registry_needle}" "${_mp7_registry_replacement}"
        _mp7_sched_registry_source "${_mp7_sched_registry_source}")
    file(WRITE "${_mp7_sched_registry}" "${_mp7_sched_registry_source}")
endif()


# The generated SelectThread function has its own lookup_os_func("SelectThread")
# trampoline. Registering this symbol is the effective interception point:
# direct generated calls still enter the trampoline, which dispatches here
# before executing the SDK's guest OSContext save/restore code.
file(READ "${_mp7_sched_header}" _mp7_select_header_source)
if(NOT _mp7_select_header_source MATCHES "MP7_HLE_SELECT_THREAD_DECL")
    set(_mp7_select_decl_needle "void os_reschedule(PPCContext*, Memory*);")
    string(FIND "${_mp7_select_header_source}" "${_mp7_select_decl_needle}" _mp7_select_decl_pos)
    if(_mp7_select_decl_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 SelectThread HLE: os_reschedule declaration not found.")
    endif()
    set(_mp7_select_decl_replacement [=[
void os_reschedule(PPCContext*, Memory*);
// MP7_HLE_SELECT_THREAD_DECL: replace the SDK SelectThread context-switch routine.
void os_select_thread(PPCContext*, Memory*);]=])
    string(REPLACE "${_mp7_select_decl_needle}" "${_mp7_select_decl_replacement}"
        _mp7_select_header_source "${_mp7_select_header_source}")
    file(WRITE "${_mp7_sched_header}" "${_mp7_select_header_source}")
endif()

file(READ "${_mp7_sched_impl}" _mp7_select_impl_source)
if(NOT _mp7_select_impl_source MATCHES "MP7_HLE_SELECT_THREAD_IMPL")
    set(_mp7_select_impl_needle "void os_reschedule(PPCContext* ctx, Memory* mem) {")
    string(FIND "${_mp7_select_impl_source}" "${_mp7_select_impl_needle}" _mp7_select_impl_pos)
    if(_mp7_select_impl_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 SelectThread HLE: os_reschedule implementation not found.")
    endif()
    set(_mp7_select_impl_replacement [=[
void os_select_thread(PPCContext* ctx, Memory* mem) {
    // MP7_HLE_SELECT_THREAD_IMPL: route SDK selection through the host scheduler.
    static std::atomic<unsigned> audit_count{0};
    Op op(ctx, mem);
    State& s = S();
    const bool yield = ctx->r[3] != 0;
    if (yield && s.cur) s.cur->seq = s.next_seq++;
    if (audit_count.fetch_add(1, std::memory_order_relaxed) < 64) {
        std::fprintf(stderr,
                     "[MP7 scheduler HLE] SelectThread yield=%u current=0x%08X "
                     "threads=%zu r1=0x%08X r13=0x%08X lr=0x%08X\n",
                     yield ? 1u : 0u, s.cur ? s.cur->addr : 0, s.threads.size(),
                     ctx->r[1], ctx->r[13], ctx->lr);
        std::fflush(stderr);
    }
    reschedule(op.lk);
}

void os_reschedule(PPCContext* ctx, Memory* mem) {]=])
    string(REPLACE "${_mp7_select_impl_needle}" "${_mp7_select_impl_replacement}"
        _mp7_select_impl_source "${_mp7_select_impl_source}")
    file(WRITE "${_mp7_sched_impl}" "${_mp7_select_impl_source}")
endif()

file(READ "${_mp7_sched_registry}" _mp7_select_registry_source)
if(NOT _mp7_select_registry_source MATCHES "MP7_HLE_SELECT_THREAD_REGISTRY")
    set(_mp7_select_registry_needle "    {\\\"__OSReschedule\\\", sched::os_reschedule},")
    string(FIND "${_mp7_select_registry_source}" "${_mp7_select_registry_needle}" _mp7_select_registry_pos)
    if(_mp7_select_registry_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 SelectThread HLE: __OSReschedule registry entry not found.")
    endif()
    set(_mp7_select_registry_replacement [=[
    {"__OSReschedule", sched::os_reschedule},
    // MP7_HLE_SELECT_THREAD_REGISTRY: the generated SelectThread trampoline looks up this name.
    {"SelectThread", sched::os_select_thread},]=])
    string(REPLACE "${_mp7_select_registry_needle}" "${_mp7_select_registry_replacement}"
        _mp7_select_registry_source "${_mp7_select_registry_source}")
    file(WRITE "${_mp7_sched_registry}" "${_mp7_select_registry_source}")
endif()
