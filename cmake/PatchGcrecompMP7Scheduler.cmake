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
    Op op(ctx, mem);
#ifdef MP7_ENABLE_VERBOSE_DIAGNOSTICS
    static std::atomic<unsigned> audit_count{0};
    State& s = S();
    if (audit_count.fetch_add(1, std::memory_order_relaxed) < 64) {
        std::fprintf(stderr,
                     "[MP7 scheduler HLE] __OSReschedule current=0x%08X "
                     "threads=%zu r1=0x%08X r13=0x%08X lr=0x%08X\n",
                     s.cur ? s.cur->addr : 0, s.threads.size(),
                     ctx->r[1], ctx->r[13], ctx->lr);
        std::fflush(stderr);
    }
#endif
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
    // MP7_HLE_SELECT_THREAD_IMPL: mirror the SDK's thread state into the host scheduler.
#ifdef MP7_ENABLE_VERBOSE_DIAGNOSTICS
    static std::atomic<unsigned> audit_count{0};
#endif
    Op op(ctx, mem);
    State& s = S();

    const uint32_t current = s.cur ? s.cur->addr : 0;
    uint16_t guest_state = 0;
    uint32_t guest_queue = 0;
    if (current) {
        guest_state = mem->read16(current + os::thread_off::STATE);
        guest_queue = mem->read32(current + os::thread_off::QUEUE);
    }

    // The SDK's SelectThread clears __OSRescheduleEnable at r13-0x6E94 when
    // the scheduler is enabled. If we leave it set, every later __OSReschedule
    // repeats this same selection indefinitely.
    uint32_t guest_scheduler_disable = 0;
    uint32_t guest_reschedule_pending = 0;
    if (ctx->r[13] >= 0x80000000u && ctx->r[13] < 0x81800000u) {
        const uint32_t disable_addr = ctx->r[13] - 28352u;
        const uint32_t pending_addr = ctx->r[13] - 28356u;
        if (mem->translate(disable_addr) && mem->translate(pending_addr)) {
            guest_scheduler_disable = mem->read32(disable_addr);
            guest_reschedule_pending = mem->read32(pending_addr);
            if (guest_scheduler_disable == 0) {
                mem->write32(pending_addr, 0);
            }
        }
    }

    // Internal SDK wait-queue helpers (for example the routine at 0x800A5C10)
    // update the OSThread TCB directly before calling SelectThread. Public HLE
    // sleep/wakeup APIs update GThread themselves; this bridge covers the SDK
    // paths that bypass those APIs.
    const bool guest_waiting =
        guest_state == os::OSThread::STATE_WAITING && guest_queue != 0;
    if (s.cur && guest_scheduler_disable == 0 && s.scheduler_disabled == 0) {
        if (guest_waiting) {
            s.cur->waiting = true;
        } else if (guest_state == os::OSThread::STATE_READY ||
                   guest_state == os::OSThread::STATE_RUNNING) {
            s.cur->waiting = false;
        }
    }

    const bool yield = ctx->r[3] != 0;
    if (yield && s.cur && !s.cur->waiting) s.cur->seq = s.next_seq++;

#ifdef MP7_ENABLE_VERBOSE_DIAGNOSTICS
    // Capture the caller's saved LR at the three observed SDK SelectThread sites.
    // These offsets match the respective PPC stack frames (5A78 uses 40 bytes;
    // 5CDC/5DE0 use 24 bytes). This identifies the guest caller after the
    // scheduler helper returns without instrumenting every generated function.
    uint32_t caller_lr_offset = 0;
    if (ctx->lr == 0x800A5A78u) caller_lr_offset = 44;
    else if (ctx->lr == 0x800A5CDCu || ctx->lr == 0x800A5DE0u) caller_lr_offset = 28;
    uint32_t caller_lr = 0;
    uint32_t caller_sp = 0;
    if (caller_lr_offset && mem->translate(ctx->r[1] + caller_lr_offset)) {
        caller_lr = mem->read32(ctx->r[1] + caller_lr_offset);
        if (mem->translate(ctx->r[1])) caller_sp = mem->read32(ctx->r[1]);
    }

#endif

#ifdef MP7_ENABLE_VERBOSE_DIAGNOSTICS
    if (audit_count.fetch_add(1, std::memory_order_relaxed) < 64) {
        std::fprintf(stderr,
                     "[MP7 scheduler HLE] SelectThread yield=%u current=0x%08X "
                     "threads=%zu state=%u queue=0x%08X guest_disable=%u "
                     "pending_before=%u waiting=%u irq_depth=%d host_disable=%d "
                     "r1=0x%08X r13=0x%08X lr=0x%08X caller_lr=0x%08X caller_sp=0x%08X\n",
                     yield ? 1u : 0u, current, s.threads.size(),
                     guest_state, guest_queue, guest_scheduler_disable,
                     guest_reschedule_pending, s.cur && s.cur->waiting ? 1u : 0u,
                     s.irq_depth, s.scheduler_disabled, ctx->r[1], ctx->r[13], ctx->lr,
                     caller_lr, caller_sp);
        std::fflush(stderr);
    }
#endif
    reschedule(op.lk);
}

void os_reschedule(PPCContext* ctx, Memory* mem) {]=])
    string(REPLACE "${_mp7_select_impl_needle}" "${_mp7_select_impl_replacement}"
        _mp7_select_impl_source "${_mp7_select_impl_source}")
    file(WRITE "${_mp7_sched_impl}" "${_mp7_select_impl_source}")
endif()

file(READ "${_mp7_sched_registry}" _mp7_select_registry_source)
if(NOT _mp7_select_registry_source MATCHES "MP7_HLE_SELECT_THREAD_REGISTRY")
    set(_mp7_select_registry_needle [=[    {"__OSReschedule", sched::os_reschedule},]=])
    string(FIND "${_mp7_select_registry_source}" "${_mp7_select_registry_needle}" _mp7_select_registry_pos)
    if(_mp7_select_registry_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 SelectThread HLE: __OSReschedule registry entry not found.")
    endif()
    set(_mp7_select_registry_replacement [=[
    {"__OSReschedule", sched::os_reschedule},
    // MP7_HLE_SELECT_THREAD_REGISTRY: route SDK thread primitives through the host scheduler.
    {"SelectThread", sched::os_select_thread},
    // The DOL's SDK exports these as anonymous fn_* symbols, but their call ABI and
    // TCB/queue operations are OSCreateThread, OSResumeThread, and OSSleepThread.
    {"fn_800a5390", sched::os_create_thread},
    {"fn_800a5818", sched::os_resume_thread},
    {"fn_800a5c10", sched::os_sleep_thread},
    // MP7 uses this SDK entry stub for OSWakeupThread; route it through the
    // host scheduler so queued guest threads are made runnable as well.
    {"fn_800a5cfc", sched::os_wakeup_thread},]=])
    string(REPLACE "${_mp7_select_registry_needle}" "${_mp7_select_registry_replacement}"
        _mp7_select_registry_source "${_mp7_select_registry_source}")
    file(WRITE "${_mp7_sched_registry}" "${_mp7_select_registry_source}")
endif()


# Trace guest queue sleeps and wakeups. The startup callback can now be followed
# into the native scheduler, so record both sides of its wait queues to identify
# whether the DVD/resource worker ever signals the waiting startup thread.
file(READ "${_mp7_sched_impl}" _mp7_queue_trace_source)
if(NOT _mp7_queue_trace_source MATCHES "MP7_QUEUE_SLEEP_WAKE_TRACE")
    set(_mp7_sleep_old [=[
void sleep_on(Lock& lk, uint32_t queue) {
    State& s = S();
    s.cur->waiting = true;
    tq_enqueue(s.mem, queue, s.cur->addr);
    reschedule(lk);
}
]=])
    set(_mp7_sleep_new [=[
void sleep_on(Lock& lk, uint32_t queue) {
    State& s = S();
#ifdef MP7_ENABLE_VERBOSE_DIAGNOSTICS
    // MP7_QUEUE_SLEEP_WAKE_TRACE: verbose observation only; queue semantics remain below.
    static std::atomic<unsigned> audit_count{0};
    const unsigned audit_index = audit_count.fetch_add(1, std::memory_order_relaxed);
    const bool audit = audit_index < 128;
    const uint32_t current = s.cur ? s.cur->addr : 0;
    if (audit) {
        std::fprintf(stderr,
                     "[MP7 queue sleep] enter queue=0x%08X thread=0x%08X "
                     "head=0x%08X tail=0x%08X irq_enabled=%u irq_depth=%d "
                     "scheduler_disabled=%d\n",
                     queue, current, s.mem->read32(queue), s.mem->read32(queue + 4),
                     t_int_enabled ? 1u : 0u, s.irq_depth, s.scheduler_disabled);
        std::fflush(stderr);
    }
#endif
    s.cur->waiting = true;
    tq_enqueue(s.mem, queue, s.cur->addr);
#ifdef MP7_ENABLE_VERBOSE_DIAGNOSTICS
    if (audit) {
        std::fprintf(stderr,
                     "[MP7 queue sleep] queued queue=0x%08X thread=0x%08X "
                     "head=0x%08X tail=0x%08X\n",
                     queue, current, s.mem->read32(queue), s.mem->read32(queue + 4));
        std::fflush(stderr);
    }
#endif
    reschedule(lk);
#ifdef MP7_ENABLE_VERBOSE_DIAGNOSTICS
    if (audit) {
        std::fprintf(stderr,
                     "[MP7 queue sleep] resumed queue=0x%08X thread=0x%08X "
                     "head=0x%08X tail=0x%08X irq_enabled=%u\n",
                     queue, s.cur ? s.cur->addr : 0, s.mem->read32(queue),
                     s.mem->read32(queue + 4), t_int_enabled ? 1u : 0u);
        std::fflush(stderr);
    }
#endif
}
]=])
    string(FIND "${_mp7_queue_trace_source}" "${_mp7_sleep_old}" _mp7_sleep_pos)
    if(_mp7_sleep_pos EQUAL -1)
        message(FATAL_ERROR "Cannot add MP7 queue trace: sleep_on implementation was not found.")
    endif()
    string(REPLACE "${_mp7_sleep_old}" "${_mp7_sleep_new}"
        _mp7_queue_trace_source "${_mp7_queue_trace_source}")
endif()

if(NOT _mp7_queue_trace_source MATCHES "MP7_QUEUE_WAKE_TRACE")
    set(_mp7_wake_old [=[
void wake_all(uint32_t queue) {
    State& s = S();
    while (uint32_t a = s.mem->read32(queue)) {
        tq_remove(s.mem, queue, a);
        if (GThread* t = find(a)) make_ready(*t);
    }
}
]=])
    set(_mp7_wake_new [=[
void wake_all(uint32_t queue) {
    State& s = S();
#ifdef MP7_ENABLE_VERBOSE_DIAGNOSTICS
    // MP7_QUEUE_WAKE_TRACE: verbose observation only; queue semantics remain below.
    static std::atomic<unsigned> audit_count{0};
    const unsigned audit_index = audit_count.fetch_add(1, std::memory_order_relaxed);
    const bool audit = audit_index < 256;
    const uint32_t head_before = s.mem->read32(queue);
    const uint32_t tail_before = s.mem->read32(queue + 4);
    uint32_t woken = 0;
    if (audit) {
        std::fprintf(stderr,
                     "[MP7 queue wake] begin queue=0x%08X head=0x%08X tail=0x%08X\n",
                     queue, head_before, tail_before);
        std::fflush(stderr);
    }
#endif
    while (uint32_t a = s.mem->read32(queue)) {
#ifdef MP7_ENABLE_VERBOSE_DIAGNOSTICS
        if (audit) {
            std::fprintf(stderr,
                         "[MP7 queue wake] signal queue=0x%08X thread=0x%08X "
                         "known_thread=%u\n",
                         queue, a, find(a) ? 1u : 0u);
            std::fflush(stderr);
        }
#endif
        tq_remove(s.mem, queue, a);
        if (GThread* t = find(a)) {
            make_ready(*t);
#ifdef MP7_ENABLE_VERBOSE_DIAGNOSTICS
            ++woken;
#endif
        }
    }
#ifdef MP7_ENABLE_VERBOSE_DIAGNOSTICS
    if (audit) {
        std::fprintf(stderr,
                     "[MP7 queue wake] end queue=0x%08X woken=%u "
                     "head=0x%08X tail=0x%08X\n",
                     queue, woken, s.mem->read32(queue), s.mem->read32(queue + 4));
        std::fflush(stderr);
    }
#endif
}
]=])
    string(FIND "${_mp7_queue_trace_source}" "${_mp7_wake_old}" _mp7_wake_pos)
    if(_mp7_wake_pos EQUAL -1)
        message(FATAL_ERROR "Cannot add MP7 queue trace: wake_all implementation was not found.")
    endif()
    string(REPLACE "${_mp7_wake_old}" "${_mp7_wake_new}"
        _mp7_queue_trace_source "${_mp7_queue_trace_source}")
endif()

if(NOT _mp7_queue_trace_source MATCHES "MP7_QUEUE_WAKE_TRACE")
    message(FATAL_ERROR "MP7 queue trace markers were not installed.")
endif()
file(WRITE "${_mp7_sched_impl}" "${_mp7_queue_trace_source}")
