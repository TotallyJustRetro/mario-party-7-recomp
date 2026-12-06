# Crash5 follow-up: lookup is extended to the latest REL continuation addresses in the linker workflow.
# MP7 uses OSLoadContext-style operations that restore a saved guest LR and
# branch to it. A normal generated C++ return cannot represent that non-local
# PowerPC control transfer, so unwind to a guest-dispatch boundary and resume
# at the saved guest address there.
set(_mp7_context_header "${gcrecomp_SOURCE_DIR}/include/gcrecomp/runtime.h")
set(_mp7_context_dispatch "${gcrecomp_SOURCE_DIR}/src/runtime/func_table.cpp")
set(_mp7_context_threads "${gcrecomp_SOURCE_DIR}/src/os/threads.cpp")
set(_mp7_context_ai "${gcrecomp_SOURCE_DIR}/src/os/ai_funcs.cpp")
set(_mp7_context_dvd "${gcrecomp_SOURCE_DIR}/src/os/dvd_funcs.cpp")
set(_mp7_context_dsp "${gcrecomp_SOURCE_DIR}/src/os/dsp_interface.cpp")
set(_mp7_context_guest_source "${MP7_RECOMP_DIR}/recomp_0000.cpp")

foreach(_path IN ITEMS
    "${_mp7_context_header}"
    "${_mp7_context_dispatch}"
    "${_mp7_context_threads}"
    "${_mp7_context_ai}"
    "${_mp7_context_dvd}"
    "${_mp7_context_dsp}"
    "${_mp7_context_guest_source}")
    if(NOT EXISTS "${_path}")
        message(FATAL_ERROR "Cannot install MP7 context-transfer support: missing ${_path}")
    endif()
endforeach()

# Give the restored guest PC a dedicated exception type. It is deliberately
# not derived from std::exception: ordinary error handlers must not mistake
# a guest context switch for a runtime failure.
file(READ "${_mp7_context_header}" _mp7_context_header_source)
if(NOT _mp7_context_header_source MATCHES "MP7_CONTEXT_TRANSFER_TYPE")
    set(_mp7_context_type_needle "using RecompiledFunc = void(*)(PPCContext* ctx, Memory* mem);")
    string(FIND "${_mp7_context_header_source}" "${_mp7_context_type_needle}" _mp7_context_type_pos)
    if(_mp7_context_type_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 context-transfer type: RecompiledFunc declaration not found.")
    endif()
    set(_mp7_context_type_replacement [=[
/* MP7_CONTEXT_TRANSFER_TYPE: a saved guest LR is a non-local PPC continuation. */
struct GuestContextTransfer final {
    uint32_t target;
};

using RecompiledFunc = void(*)(PPCContext* ctx, Memory* mem);]=])
    string(REPLACE "${_mp7_context_type_needle}" "${_mp7_context_type_replacement}"
        _mp7_context_header_source "${_mp7_context_header_source}")
    file(WRITE "${_mp7_context_header}" "${_mp7_context_header_source}")
endif()

# Public dispatcher declaration. All root guest execution paths use this
# wrapper so a GuestContextTransfer can only unwind to a known boundary.
file(READ "${_mp7_context_header}" _mp7_context_header_source)
if(NOT _mp7_context_header_source MATCHES "MP7_RUN_GUEST_CONTEXT_DECL")
    set(_mp7_context_decl_needle "extern FuncTable  g_func_table;")
    string(FIND "${_mp7_context_header_source}" "${_mp7_context_decl_needle}" _mp7_context_decl_pos)
    if(_mp7_context_decl_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 context-transfer declaration: global FuncTable declaration not found.")
    endif()
    set(_mp7_context_decl_replacement [=[
extern FuncTable  g_func_table;
// MP7_RUN_GUEST_CONTEXT_DECL: dispatches non-local guest context restores.
void run_guest_context(uint32_t guest_address, PPCContext* ctx, Memory* mem);]=])
    string(REPLACE "${_mp7_context_decl_needle}" "${_mp7_context_decl_replacement}"
        _mp7_context_header_source "${_mp7_context_header_source}")
    file(WRITE "${_mp7_context_header}" "${_mp7_context_header_source}")
endif()

# Catch only the explicit guest context-transfer signal, then resume the
# restored LR with the already-restored PPCContext. The limit applies only to
# diagnostic output; guest execution is not capped.
file(READ "${_mp7_context_dispatch}" _mp7_context_dispatch_source)
if(NOT _mp7_context_dispatch_source MATCHES "MP7_RUN_GUEST_CONTEXT_IMPL")
    set(_mp7_context_impl_needle "bool runtime_init() {")
    string(FIND "${_mp7_context_dispatch_source}" "${_mp7_context_impl_needle}" _mp7_context_impl_pos)
    if(_mp7_context_impl_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 context-transfer dispatcher: runtime_init definition not found.")
    endif()
    set(_mp7_context_impl_replacement [=[
/* MP7_RUN_GUEST_CONTEXT_IMPL: resume non-local PPC context transfers safely. */
void run_guest_context(uint32_t guest_address, PPCContext* ctx, Memory* mem) {
    while (guest_address != 0) {
        try {
            g_func_table.call(guest_address, ctx, mem);
            return;
        } catch (const GuestContextTransfer& transfer) {
            guest_address = transfer.target;
#ifdef MP7_ENABLE_VERBOSE_DIAGNOSTICS
            static std::atomic<unsigned> transfer_log_count{0};
            const unsigned log_index =
                transfer_log_count.fetch_add(1, std::memory_order_relaxed);
            if (log_index < 64) {
                std::fprintf(stderr,
                             "[gcrecomp context] resumed target=0x%08X "
                             "r1=0x%08X lr=0x%08X\n",
                             guest_address, ctx->r[1], ctx->lr);
                std::fflush(stderr);
            }
#endif
        }
    }
}

bool runtime_init() {]=])
    string(REPLACE "${_mp7_context_impl_needle}" "${_mp7_context_impl_replacement}"
        _mp7_context_dispatch_source "${_mp7_context_dispatch_source}")
    file(WRITE "${_mp7_context_dispatch}" "${_mp7_context_dispatch_source}")
endif()

# The scheduler's interrupt handler runs on a copy of the interrupted PPCContext.
# Let a non-local restore unwind to the owning guest thread, but first commit
# the restored registers to that thread and restore the host scheduler's lock
# and interrupt bookkeeping. The handler itself is not a root dispatcher.
file(READ "${_mp7_context_threads}" _mp7_context_threads_source)
if(NOT _mp7_context_threads_source MATCHES "MP7_CONTEXT_TRANSFER_ROOTS")
    set(_mp7_context_irq_needle [=[
    before();
    if (handler) g_func_table.call(handler, &c, mem);
    after(&c);
    lk.lock();]=])
    string(FIND "${_mp7_context_threads_source}" "${_mp7_context_irq_needle}" _mp7_context_irq_pos)
    set(_mp7_context_thread_needle "g_func_table.call(t->func, &c, mem);")
    string(FIND "${_mp7_context_threads_source}" "${_mp7_context_thread_needle}" _mp7_context_thread_pos)
    if(_mp7_context_irq_pos EQUAL -1 OR _mp7_context_thread_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 context-transfer roots: scheduler dispatch call sites not found.")
    endif()
    set(_mp7_context_irq_replacement [=[
    try {
        before();
        if (handler) g_func_table.call(handler, &c, mem);
        after(&c);
    } catch (const GuestContextTransfer&) {
        // The interrupt used a private PPCContext copy. Commit the restored
        // registers to the interrupted guest thread before unwinding outward.
        if (self->ctx) *self->ctx = c;
        lk.lock();
        t_int_enabled = saved;
        --s.irq_depth;
        throw;
    }
    lk.lock(); // MP7_CONTEXT_TRANSFER_ROOTS]=])
    string(REPLACE "${_mp7_context_irq_needle}" "${_mp7_context_irq_replacement}"
        _mp7_context_threads_source "${_mp7_context_threads_source}")
    string(REPLACE "${_mp7_context_thread_needle}"
        "run_guest_context(t->func, &c, mem);"
        _mp7_context_threads_source "${_mp7_context_threads_source}")
    file(WRITE "${_mp7_context_threads}" "${_mp7_context_threads_source}")
endif()

# AI callbacks temporarily mask guest interrupts. On a context transfer,
# restore that host-side state but leave the PPCContext registers untouched so
# the owning guest-thread dispatcher can resume the saved continuation.
file(READ "${_mp7_context_ai}" _mp7_context_ai_source)
if(NOT _mp7_context_ai_source MATCHES "MP7_CONTEXT_TRANSFER_AI_CALLBACK")
    set(_mp7_context_ai_call_needle "    g_func_table.call(g_ai.callback, g_ai.ctx, g_ai.mem);")
    string(FIND "${_mp7_context_ai_source}" "${_mp7_context_ai_call_needle}" _mp7_context_ai_call_pos)
    set(_mp7_context_ai_poll_needle "    g_ai.ai->poll();")
    string(FIND "${_mp7_context_ai_source}" "${_mp7_context_ai_poll_needle}" _mp7_context_ai_poll_pos)
    if(_mp7_context_ai_call_pos EQUAL -1 OR _mp7_context_ai_poll_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 context-transfer cleanup in AI callbacks.")
    endif()
    set(_mp7_context_ai_call_replacement [=[
    try {
        g_func_table.call(g_ai.callback, g_ai.ctx, g_ai.mem);
    } catch (const GuestContextTransfer&) {
        sched::interrupts_exchange(was_enabled);
        throw;
    } // MP7_CONTEXT_TRANSFER_AI_CALLBACK]=])
    string(REPLACE "${_mp7_context_ai_call_needle}" "${_mp7_context_ai_call_replacement}"
        _mp7_context_ai_source "${_mp7_context_ai_source}")
    set(_mp7_context_ai_poll_replacement [=[
    try {
        g_ai.ai->poll();
    } catch (const GuestContextTransfer&) {
        g_ai.in_poll = false;
        g_ai.ctx = nullptr;
        throw;
    }
    g_ai.in_poll = false; // MP7_CONTEXT_TRANSFER_AI_POLL]=])
    string(REPLACE "${_mp7_context_ai_poll_needle}" "${_mp7_context_ai_poll_replacement}"
        _mp7_context_ai_source "${_mp7_context_ai_source}")
    file(WRITE "${_mp7_context_ai}" "${_mp7_context_ai_source}")
endif()

# The DVD callback queue is a re-entry guard. Clear it before propagating a
# non-local restore to the owning guest thread; do not restore the stale
# pre-callback register snapshot on that path.
file(READ "${_mp7_context_dvd}" _mp7_context_dvd_source)
if(NOT _mp7_context_dvd_source MATCHES "MP7_CONTEXT_TRANSFER_DVD_CALLBACK")
    set(_mp7_context_dvd_needle [=[
        g_func_table.call(p.callback, ctx, mem);
        *ctx = saved;]=])
    string(FIND "${_mp7_context_dvd_source}" "${_mp7_context_dvd_needle}" _mp7_context_dvd_pos)
    if(_mp7_context_dvd_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 context-transfer cleanup in DVD callbacks.")
    endif()
    set(_mp7_context_dvd_replacement [=[
        try {
            g_func_table.call(p.callback, ctx, mem);
        } catch (const GuestContextTransfer&) {
            running = false;
            throw;
        } // MP7_CONTEXT_TRANSFER_DVD_CALLBACK
        *ctx = saved;]=])
    string(REPLACE "${_mp7_context_dvd_needle}" "${_mp7_context_dvd_replacement}"
        _mp7_context_dvd_source "${_mp7_context_dvd_source}")
    file(WRITE "${_mp7_context_dvd}" "${_mp7_context_dvd_source}")
endif()

# DSP callbacks run with interrupts masked and a re-entry guard. Restore those
# host-side controls before allowing the transfer to reach the guest root.
file(READ "${_mp7_context_dsp}" _mp7_context_dsp_source)
if(NOT _mp7_context_dsp_source MATCHES "MP7_CONTEXT_TRANSFER_DSP_CALLBACK")
    set(_mp7_context_dsp_call_needle "    g_func_table.call(handler, ctx, mem);")
    set(_mp7_context_dsp_poll_needle [=[
    g_in_dsp_handler = true;
    if (g_dsp.aram_interrupt_pending()) deliver(kOsIntrDspAram, ctx, mem);
    if (g_dsp.dsp_interrupt_pending()) deliver(kOsIntrDspDsp, ctx, mem);
    g_in_dsp_handler = false;]=])
    string(FIND "${_mp7_context_dsp_source}" "${_mp7_context_dsp_call_needle}" _mp7_context_dsp_call_pos)
    string(FIND "${_mp7_context_dsp_source}" "${_mp7_context_dsp_poll_needle}" _mp7_context_dsp_poll_pos)
    if(_mp7_context_dsp_call_pos EQUAL -1 OR _mp7_context_dsp_poll_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 context-transfer cleanup in DSP callbacks.")
    endif()
    set(_mp7_context_dsp_call_replacement [=[
    try {
        g_func_table.call(handler, ctx, mem);
    } catch (const GuestContextTransfer&) {
        sched::interrupts_exchange(was_enabled);
        throw;
    } // MP7_CONTEXT_TRANSFER_DSP_CALLBACK]=])
    string(REPLACE "${_mp7_context_dsp_call_needle}" "${_mp7_context_dsp_call_replacement}"
        _mp7_context_dsp_source "${_mp7_context_dsp_source}")
    set(_mp7_context_dsp_poll_replacement [=[
    g_in_dsp_handler = true;
    try {
        if (g_dsp.aram_interrupt_pending()) deliver(kOsIntrDspAram, ctx, mem);
        if (g_dsp.dsp_interrupt_pending()) deliver(kOsIntrDspDsp, ctx, mem);
    } catch (const GuestContextTransfer&) {
        g_in_dsp_handler = false;
        throw;
    }
    g_in_dsp_handler = false; // MP7_CONTEXT_TRANSFER_DSP_CALLBACK]=])
    string(REPLACE "${_mp7_context_dsp_poll_needle}" "${_mp7_context_dsp_poll_replacement}"
        _mp7_context_dsp_source "${_mp7_context_dsp_source}")
    file(WRITE "${_mp7_context_dsp}" "${_mp7_context_dsp_source}")
endif()

# The generated helper's bclr is specifically a saved-context restore. Replace
# only that branch inside func_8000B7A0; other conditional returns retain their
# normal function-return semantics.
if(NOT EXISTS "${_mp7_context_guest_source}")
    message(FATAL_ERROR "MP7 context-transfer guest source not found: ${_mp7_context_guest_source}")
endif()
file(READ "${_mp7_context_guest_source}" _mp7_context_guest_text)
if(NOT _mp7_context_guest_text MATCHES "MP7_CONTEXT_TRANSFER_TO_GUEST")
    set(_mp7_context_guest_signature "void func_8000B7A0(PPCContext* ctx, Memory* mem) {")
    string(FIND "${_mp7_context_guest_text}" "${_mp7_context_guest_signature}" _mp7_context_guest_start)
    if(_mp7_context_guest_start EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 context-transfer branch: func_8000B7A0 definition not found.")
    endif()

    string(SUBSTRING "${_mp7_context_guest_text}" ${_mp7_context_guest_start} -1 _mp7_context_guest_tail)
    string(REGEX MATCH "\r?\n}([ \t\r\n]*)\r?\n[ \t]*// ---- (fn|func)_[A-Za-z0-9_]+" _mp7_context_guest_end_match
        "${_mp7_context_guest_tail}")
    if(NOT _mp7_context_guest_end_match)
        message(FATAL_ERROR "Cannot install MP7 context-transfer branch: could not bound func_8000B7A0.")
    endif()
    string(FIND "${_mp7_context_guest_tail}" "${_mp7_context_guest_end_match}" _mp7_context_guest_end)
    string(REGEX MATCH "^\r?\n}" _mp7_context_guest_close "${_mp7_context_guest_end_match}")
    string(LENGTH "${_mp7_context_guest_close}" _mp7_context_guest_close_len)
    math(EXPR _mp7_context_guest_block_len "${_mp7_context_guest_end} + ${_mp7_context_guest_close_len}")
    string(SUBSTRING "${_mp7_context_guest_text}" 0 ${_mp7_context_guest_start} _mp7_context_guest_prefix)
    string(SUBSTRING "${_mp7_context_guest_text}" ${_mp7_context_guest_start} ${_mp7_context_guest_block_len} _mp7_context_guest_block)
    math(EXPR _mp7_context_guest_suffix_start "${_mp7_context_guest_start} + ${_mp7_context_guest_block_len}")
    string(SUBSTRING "${_mp7_context_guest_text}" ${_mp7_context_guest_suffix_start} -1 _mp7_context_guest_suffix)

    set(_mp7_context_branch_needle "if (!ctx->get_cr_bit(2)) return; // bclr bf cr2")
    string(FIND "${_mp7_context_guest_block}" "${_mp7_context_branch_needle}" _mp7_context_branch_pos)
    if(_mp7_context_branch_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 context-transfer branch: expected bclr bf cr2 not found in func_8000B7A0.")
    endif()
    set(_mp7_context_branch_replacement
        "if (!ctx->get_cr_bit(2)) throw gcrecomp::GuestContextTransfer{ctx->lr}; // bclr bf cr2; MP7_CONTEXT_TRANSFER_TO_GUEST")
    string(REPLACE "${_mp7_context_branch_needle}" "${_mp7_context_branch_replacement}"
        _mp7_context_guest_block "${_mp7_context_guest_block}")
    set(_mp7_context_guest_text
        "${_mp7_context_guest_prefix}${_mp7_context_guest_block}${_mp7_context_guest_suffix}")
    file(WRITE "${_mp7_context_guest_source}" "${_mp7_context_guest_text}")
endif()


# The save-context continuation 0x8000E920 belongs to fn_8000e8f4 itself.
# OSLoadContext later runs from the same generated function at 0x8000EA58.
# Catch that restore locally so its C++ caller frame survives; resume at the
# exact instruction label rather than unwinding to the guest root.
file(GLOB _mp7_local_context_candidates "${MP7_RECOMP_DIR}/recomp_*.cpp")
set(_mp7_local_context_source "")
set(_mp7_local_context_text "")
foreach(_candidate IN LISTS _mp7_local_context_candidates)
    file(READ "${_candidate}" _candidate_text)
    string(FIND "${_candidate_text}" "void fn_8000e8f4(PPCContext* ctx, Memory* mem) {" _candidate_fn_pos)
    if(NOT _candidate_fn_pos EQUAL -1)
        if(_mp7_local_context_source)
            message(FATAL_ERROR "Multiple generated sources define fn_8000e8f4; local context resume is ambiguous.")
        endif()
        set(_mp7_local_context_source "${_candidate}")
        set(_mp7_local_context_text "${_candidate_text}")
    endif()
endforeach()
if(NOT _mp7_local_context_source)
    message(FATAL_ERROR "Cannot install local context resume: fn_8000e8f4 was not found.")
endif()

if(NOT _mp7_local_context_text MATCHES "MP7_LOCAL_CONTEXT_RESUME_8000E920")
    set(_mp7_local_context_signature "void fn_8000e8f4(PPCContext* ctx, Memory* mem) {")
    string(FIND "${_mp7_local_context_text}" "${_mp7_local_context_signature}" _mp7_local_fn_start)
    string(SUBSTRING "${_mp7_local_context_text}" ${_mp7_local_fn_start} -1 _mp7_local_fn_tail)
    string(REGEX MATCH "\r?\n}([ \t\r\n]*)\r?\n[ \t]*// ---- (fn|func)_[A-Za-z0-9_]+" _mp7_local_fn_end_match
        "${_mp7_local_fn_tail}")
    if(NOT _mp7_local_fn_end_match)
        message(FATAL_ERROR "Cannot bound fn_8000e8f4 while installing local context resume.")
    endif()
    string(FIND "${_mp7_local_fn_tail}" "${_mp7_local_fn_end_match}" _mp7_local_fn_end)
    string(REGEX MATCH "^\r?\n}" _mp7_local_fn_close "${_mp7_local_fn_end_match}")
    string(LENGTH "${_mp7_local_fn_close}" _mp7_local_fn_close_len)
    math(EXPR _mp7_local_fn_block_len "${_mp7_local_fn_end} + ${_mp7_local_fn_close_len}")
    string(SUBSTRING "${_mp7_local_context_text}" 0 ${_mp7_local_fn_start} _mp7_local_prefix)
    string(SUBSTRING "${_mp7_local_context_text}" ${_mp7_local_fn_start} ${_mp7_local_fn_block_len} _mp7_local_fn_block)
    math(EXPR _mp7_local_fn_suffix_start "${_mp7_local_fn_start} + ${_mp7_local_fn_block_len}")
    string(SUBSTRING "${_mp7_local_context_text}" ${_mp7_local_fn_suffix_start} -1 _mp7_local_suffix)

    set(_mp7_local_resume_needle [=[
    // 0x8000E920: mr
    ctx->r[30] = ctx->r[3] | ctx->r[3];]=])
    string(FIND "${_mp7_local_fn_block}" "${_mp7_local_resume_needle}" _mp7_local_resume_pos)
    if(_mp7_local_resume_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install local context resume: instruction 0x8000E920 was not found in fn_8000e8f4.")
    endif()
    set(_mp7_local_resume_replacement [=[
label_8000E920: // MP7_LOCAL_CONTEXT_RESUME_8000E920
    // 0x8000E920: mr
    ctx->r[30] = ctx->r[3] | ctx->r[3];]=])
    string(REPLACE "${_mp7_local_resume_needle}" "${_mp7_local_resume_replacement}"
        _mp7_local_fn_block "${_mp7_local_fn_block}")

    set(_mp7_local_load_needle [=[
    // 0x8000EA58: bl
    ctx->lr = 0x8000EA5Cu; func_8000B7A0(ctx, mem); // bl]=])
    string(FIND "${_mp7_local_fn_block}" "${_mp7_local_load_needle}" _mp7_local_load_pos)
    if(_mp7_local_load_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install local context resume: OSLoadContext call at 0x8000EA58 was not found in fn_8000e8f4.")
    endif()
    set(_mp7_local_load_replacement [=[
    // 0x8000EA58: bl
    try {
        ctx->lr = 0x8000EA5Cu; func_8000B7A0(ctx, mem); // bl
    } catch (const gcrecomp::GuestContextTransfer& transfer) {
        if (transfer.target == 0x8000E920u) {
            goto label_8000E920;
        }
        throw;
    } // MP7_LOCAL_CONTEXT_RESUME_8000E920]=])
    string(REPLACE "${_mp7_local_load_needle}" "${_mp7_local_load_replacement}"
        _mp7_local_fn_block "${_mp7_local_fn_block}")

    set(_mp7_local_context_text "${_mp7_local_prefix}${_mp7_local_fn_block}${_mp7_local_suffix}")
    file(WRITE "${_mp7_local_context_source}" "${_mp7_local_context_text}")
endif()

set(MP7_CONTEXT_LOCAL_RESUME_SOURCE "${_mp7_local_context_source}")
message(STATUS "MP7 local context continuation support installed in ${_mp7_local_context_source}.")

# The worker-thread context helper fn_8000e7e4 also restores a saved PPC
# continuation after calling fn_8000b72c. In this observed GP7E01 path that
# continuation is 0x8000E830, inside the same generated C++ function. Catch it
# locally so run_guest_context() does not mistake the mid-function address for
# a top-level function entry and return from the guest root.
set(_mp7_worker_context_source "${MP7_RECOMP_DIR}/recomp_0000.cpp")
if(NOT EXISTS "${_mp7_worker_context_source}")
    message(FATAL_ERROR "Cannot install MP7 worker continuation: recomp_0000.cpp was not found.")
endif()
file(READ "${_mp7_worker_context_source}" _mp7_worker_context_text)
if(NOT _mp7_worker_context_text MATCHES "MP7_LOCAL_CONTEXT_RESUME_8000E830")
    set(_mp7_worker_context_signature "void fn_8000e7e4(PPCContext* ctx, Memory* mem) {")
    string(FIND "${_mp7_worker_context_text}" "${_mp7_worker_context_signature}" _mp7_worker_fn_start)
    if(_mp7_worker_fn_start EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 worker continuation: fn_8000e7e4 was not found.")
    endif()
    # This helper is the final guest function in recomp_0000.cpp in the
    # current generated split, so there is no following // ---- function
    # banner to use as an end marker. Search only the suffix beginning at the
    # exact function signature, then replace the uniquely-addressed call site.
    string(SUBSTRING "${_mp7_worker_context_text}" ${_mp7_worker_fn_start} -1 _mp7_worker_fn_tail)

    set(_mp7_worker_resume_needle [=[
    // 0x8000E82C: bl
    ctx->lr = 0x8000E830u; fn_8000b72c(ctx, mem); // bl]=])
    string(FIND "${_mp7_worker_fn_tail}" "${_mp7_worker_resume_needle}" _mp7_worker_resume_pos)
    if(_mp7_worker_resume_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 worker continuation: call at 0x8000E82C was not found after fn_8000e7e4.")
    endif()
    set(_mp7_worker_resume_replacement [=[
    // 0x8000E82C: bl
    try {
        ctx->lr = 0x8000E830u; fn_8000b72c(ctx, mem); // bl
    } catch (const gcrecomp::GuestContextTransfer& transfer) {
        if (transfer.target == 0x8000E830u) {
            goto label_8000E830;
        }
        throw;
    }
label_8000E830: // MP7_LOCAL_CONTEXT_RESUME_8000E830
    // 0x8000E830: cmpwi]=])
    string(REPLACE "${_mp7_worker_resume_needle}" "${_mp7_worker_resume_replacement}"
        _mp7_worker_fn_tail "${_mp7_worker_fn_tail}")
    string(SUBSTRING "${_mp7_worker_context_text}" 0 ${_mp7_worker_fn_start} _mp7_worker_prefix)
    set(_mp7_worker_context_text "${_mp7_worker_prefix}${_mp7_worker_fn_tail}")
    file(WRITE "${_mp7_worker_context_source}" "${_mp7_worker_context_text}")
endif()

# An OSLoadContext inside fn_8000b72c can unwind past the active host C++
# frames, so the local catch above is not sufficient for the resumed worker.
# Give the restored guest LR an explicit entry that skips the helper prologue
# and continues at the instruction immediately after the guest call.
if(NOT _mp7_worker_context_text MATCHES "MP7_CONTEXT_RESUME_E830_ENTRY")
    set(_mp7_worker_entry_needle [=[
void fn_8000e7e4(PPCContext* ctx, Memory* mem) {
]=])
    set(_mp7_worker_entry_replacement [=[
void fn_8000e7e4(PPCContext* ctx, Memory* mem) {
    if (ctx->pc == 0x8000E830u) {
        ctx->pc = 0;
        goto label_8000E830;
    } // MP7_CONTEXT_RESUME_E830_ENTRY
]=])
    string(FIND "${_mp7_worker_context_text}" "${_mp7_worker_entry_needle}" _mp7_worker_entry_pos)
    if(_mp7_worker_entry_pos EQUAL -1)
        message(FATAL_ERROR "Cannot add MP7 worker resume entry at 0x8000E830.")
    endif()
    string(REPLACE "${_mp7_worker_entry_needle}" "${_mp7_worker_entry_replacement}"
        _mp7_worker_context_text "${_mp7_worker_context_text}")
    file(WRITE "${_mp7_worker_context_source}" "${_mp7_worker_context_text}")
endif()
if(NOT _mp7_worker_context_text MATCHES "MP7_LOCAL_CONTEXT_RESUME_8000E830")
    message(FATAL_ERROR "The MP7 worker resume label at 0x8000E830 is missing.")
endif()
set(MP7_CONTEXT_WORKER_RESUME_SOURCE "${_mp7_worker_context_source}")

# The saved worker stack shows fn_8000e7e4 returning to 0x8003C3E8 inside
# fn_8003c3a4. That caller continuation also needs a synthetic dispatcher
# entry; otherwise the worker helper can resume but its caller cannot.
file(GLOB _mp7_worker_caller_candidates "${MP7_RECOMP_DIR}/recomp_*.cpp")
set(_mp7_worker_caller_source "")
set(_mp7_worker_caller_text "")
foreach(_candidate IN LISTS _mp7_worker_caller_candidates)
    file(READ "${_candidate}" _candidate_text)
    string(FIND "${_candidate_text}" "void fn_8003c3a4(PPCContext* ctx, Memory* mem) {" _candidate_fn_pos)
    if(NOT _candidate_fn_pos EQUAL -1)
        if(_mp7_worker_caller_source)
            message(FATAL_ERROR "Multiple generated sources define fn_8003c3a4; worker continuation is ambiguous.")
        endif()
        set(_mp7_worker_caller_source "${_candidate}")
        set(_mp7_worker_caller_text "${_candidate_text}")
    endif()
endforeach()
if(NOT _mp7_worker_caller_source)
    message(FATAL_ERROR "Cannot install MP7 worker caller continuation: fn_8003c3a4 was not found.")
endif()

if(NOT _mp7_worker_caller_text MATCHES "MP7_CONTEXT_RESUME_C3E8_ENTRY")
    set(_mp7_worker_caller_entry_needle [=[
void fn_8003c3a4(PPCContext* ctx, Memory* mem) {
]=])
    set(_mp7_worker_caller_entry_replacement [=[
void fn_8003c3a4(PPCContext* ctx, Memory* mem) {
    if (ctx->pc == 0x8003C3E8u) {
        ctx->pc = 0;
        goto label_8003C3E8;
    } // MP7_CONTEXT_RESUME_C3E8_ENTRY
]=])
    string(FIND "${_mp7_worker_caller_text}" "${_mp7_worker_caller_entry_needle}" _mp7_worker_caller_entry_pos)
    if(_mp7_worker_caller_entry_pos EQUAL -1)
        message(FATAL_ERROR "Cannot add MP7 caller resume entry at 0x8003C3E8.")
    endif()
    string(REPLACE "${_mp7_worker_caller_entry_needle}" "${_mp7_worker_caller_entry_replacement}"
        _mp7_worker_caller_text "${_mp7_worker_caller_text}")
endif()

if(NOT _mp7_worker_caller_text MATCHES "MP7_CONTEXT_RESUME_C3E8_LABEL")
    set(_mp7_worker_caller_return_needle "    // 0x8003C3E8: addi")
    string(FIND "${_mp7_worker_caller_text}" "${_mp7_worker_caller_return_needle}" _mp7_worker_caller_return_pos)
    if(_mp7_worker_caller_return_pos EQUAL -1)
        message(FATAL_ERROR "Cannot locate caller continuation instruction 0x8003C3E8.")
    endif()
    set(_mp7_worker_caller_return_replacement "label_8003C3E8: // MP7_CONTEXT_RESUME_C3E8_LABEL\n    // 0x8003C3E8: addi")
    string(REPLACE "${_mp7_worker_caller_return_needle}" "${_mp7_worker_caller_return_replacement}"
        _mp7_worker_caller_text "${_mp7_worker_caller_text}")
endif()
file(WRITE "${_mp7_worker_caller_source}" "${_mp7_worker_caller_text}")
set(MP7_CONTEXT_WORKER_CALLER_RESUME_SOURCE "${_mp7_worker_caller_source}")

# A second worker-side context helper at 0x8000E864 restores its caller at
# 0x8000E888. The crash3 RAM dump reached that continuation after the earlier
# E830/C3E8 resumes, so give this helper the same local-resume treatment.
file(GLOB _mp7_worker_wait_candidates "${MP7_RECOMP_DIR}/recomp_*.cpp")
set(_mp7_worker_wait_resume_source "")
set(_mp7_worker_wait_resume_text "")
foreach(_candidate IN LISTS _mp7_worker_wait_candidates)
    file(READ "${_candidate}" _candidate_text)
    string(FIND "${_candidate_text}" "void fn_8000e864(PPCContext* ctx, Memory* mem) {" _candidate_fn_pos)
    if(NOT _candidate_fn_pos EQUAL -1)
        if(_mp7_worker_wait_resume_source)
            message(FATAL_ERROR "Multiple generated sources define fn_8000e864; E888 continuation is ambiguous.")
        endif()
        set(_mp7_worker_wait_resume_source "${_candidate}")
        set(_mp7_worker_wait_resume_text "${_candidate_text}")
    endif()
endforeach()
if(NOT _mp7_worker_wait_resume_source)
    message(FATAL_ERROR "Cannot install MP7 E888 worker continuation: fn_8000e864 was not found.")
endif()

if(NOT _mp7_worker_wait_resume_text MATCHES "MP7_LOCAL_CONTEXT_RESUME_8000E888")
    set(_mp7_worker_wait_signature "void fn_8000e864(PPCContext* ctx, Memory* mem) {")
    string(FIND "${_mp7_worker_wait_resume_text}" "${_mp7_worker_wait_signature}" _mp7_worker_wait_fn_start)
    string(SUBSTRING "${_mp7_worker_wait_resume_text}" ${_mp7_worker_wait_fn_start} -1 _mp7_worker_wait_fn_tail)

    set(_mp7_worker_wait_needle [=[
    // 0x8000E884: bl
    ctx->lr = 0x8000E888u; fn_8000b72c(ctx, mem); // bl]=])
    string(FIND "${_mp7_worker_wait_fn_tail}" "${_mp7_worker_wait_needle}" _mp7_worker_wait_pos)
    if(_mp7_worker_wait_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 E888 worker continuation: call at 0x8000E884 was not found.")
    endif()
    set(_mp7_worker_wait_replacement [=[
    // 0x8000E884: bl
    try {
        ctx->lr = 0x8000E888u; fn_8000b72c(ctx, mem); // bl
    } catch (const gcrecomp::GuestContextTransfer& transfer) {
        if (transfer.target == 0x8000E888u) {
            goto label_8000E888;
        }
        throw;
    }
label_8000E888: // MP7_LOCAL_CONTEXT_RESUME_8000E888
    // 0x8000E888: cmpwi]=])
    string(REPLACE "${_mp7_worker_wait_needle}" "${_mp7_worker_wait_replacement}"
        _mp7_worker_wait_fn_tail "${_mp7_worker_wait_fn_tail}")
    string(SUBSTRING "${_mp7_worker_wait_resume_text}" 0 ${_mp7_worker_wait_fn_start} _mp7_worker_wait_prefix)
    set(_mp7_worker_wait_resume_text "${_mp7_worker_wait_prefix}${_mp7_worker_wait_fn_tail}")
    file(WRITE "${_mp7_worker_wait_resume_source}" "${_mp7_worker_wait_resume_text}")
endif()

if(NOT _mp7_worker_wait_resume_text MATCHES "MP7_CONTEXT_RESUME_E888_ENTRY")
    set(_mp7_worker_wait_entry_needle [=[
void fn_8000e864(PPCContext* ctx, Memory* mem) {
]=])
    set(_mp7_worker_wait_entry_replacement [=[
void fn_8000e864(PPCContext* ctx, Memory* mem) {
    if (ctx->pc == 0x8000E888u) {
        ctx->pc = 0;
        goto label_8000E888;
    } // MP7_CONTEXT_RESUME_E888_ENTRY
]=])
    string(FIND "${_mp7_worker_wait_resume_text}" "${_mp7_worker_wait_entry_needle}" _mp7_worker_wait_entry_pos)
    if(_mp7_worker_wait_entry_pos EQUAL -1)
        message(FATAL_ERROR "Cannot add MP7 E888 resume entry to fn_8000e864.")
    endif()
    string(REPLACE "${_mp7_worker_wait_entry_needle}" "${_mp7_worker_wait_entry_replacement}"
        _mp7_worker_wait_resume_text "${_mp7_worker_wait_resume_text}")
    file(WRITE "${_mp7_worker_wait_resume_source}" "${_mp7_worker_wait_resume_text}")
endif()
if(NOT _mp7_worker_wait_resume_text MATCHES "MP7_LOCAL_CONTEXT_RESUME_8000E888")
    message(FATAL_ERROR "The MP7 E888 worker resume label is missing from fn_8000e864.")
endif()
set(MP7_CONTEXT_WORKER_WAIT_RESUME_SOURCE "${_mp7_worker_wait_resume_source}")

# fn_8000e864 returns from the saved worker context to 0x8003D5A0, which is
# an in-function branch inside fn_8003d244 (the branch loops to 0x8003D27C).
# Resume the owning generated function at that exact instruction.
file(GLOB _mp7_worker_loop_candidates "${MP7_RECOMP_DIR}/recomp_*.cpp")
set(_mp7_worker_loop_resume_source "")
set(_mp7_worker_loop_resume_text "")
foreach(_candidate IN LISTS _mp7_worker_loop_candidates)
    file(READ "${_candidate}" _candidate_text)
    string(FIND "${_candidate_text}" "void fn_8003d244(PPCContext* ctx, Memory* mem) {" _candidate_fn_pos)
    if(NOT _candidate_fn_pos EQUAL -1)
        if(_mp7_worker_loop_resume_source)
            message(FATAL_ERROR "Multiple generated sources define fn_8003d244; D5A0 continuation is ambiguous.")
        endif()
        set(_mp7_worker_loop_resume_source "${_candidate}")
        set(_mp7_worker_loop_resume_text "${_candidate_text}")
    endif()
endforeach()
if(NOT _mp7_worker_loop_resume_source)
    message(FATAL_ERROR "Cannot install MP7 D5A0 continuation: fn_8003d244 was not found.")
endif()

if(NOT _mp7_worker_loop_resume_text MATCHES "MP7_CONTEXT_RESUME_D5A0_ENTRY")
    set(_mp7_worker_loop_entry_needle [=[
void fn_8003d244(PPCContext* ctx, Memory* mem) {
]=])
    set(_mp7_worker_loop_entry_replacement [=[
void fn_8003d244(PPCContext* ctx, Memory* mem) {
    if (ctx->pc == 0x8003D5A0u) {
        ctx->pc = 0;
        goto label_8003D5A0;
    } // MP7_CONTEXT_RESUME_D5A0_ENTRY
]=])
    string(FIND "${_mp7_worker_loop_resume_text}" "${_mp7_worker_loop_entry_needle}" _mp7_worker_loop_entry_pos)
    if(_mp7_worker_loop_entry_pos EQUAL -1)
        message(FATAL_ERROR "Cannot add MP7 D5A0 resume entry to fn_8003d244.")
    endif()
    string(REPLACE "${_mp7_worker_loop_entry_needle}" "${_mp7_worker_loop_entry_replacement}"
        _mp7_worker_loop_resume_text "${_mp7_worker_loop_resume_text}")
endif()

if(NOT _mp7_worker_loop_resume_text MATCHES "MP7_CONTEXT_RESUME_D5A0_LABEL")
    set(_mp7_worker_loop_label_needle "    // 0x8003D5A0: b")
    string(FIND "${_mp7_worker_loop_resume_text}" "${_mp7_worker_loop_label_needle}" _mp7_worker_loop_label_pos)
    if(_mp7_worker_loop_label_pos EQUAL -1)
        message(FATAL_ERROR "Cannot find instruction 0x8003D5A0 in fn_8003d244.")
    endif()
    set(_mp7_worker_loop_label_replacement "label_8003D5A0: // MP7_CONTEXT_RESUME_D5A0_LABEL\n    // 0x8003D5A0: b")
    string(REPLACE "${_mp7_worker_loop_label_needle}" "${_mp7_worker_loop_label_replacement}"
        _mp7_worker_loop_resume_text "${_mp7_worker_loop_resume_text}")
endif()
file(WRITE "${_mp7_worker_loop_resume_source}" "${_mp7_worker_loop_resume_text}")
set(MP7_CONTEXT_WORKER_LOOP_RESUME_SOURCE "${_mp7_worker_loop_resume_source}")

# The restored PC values are LR continuations inside existing functions,
# not function entries. Give those PCs explicit table entries that reconstruct
# the original guest call chain while retaining the saved PPC stack/registers.
file(GLOB _mp7_resume_sources "${MP7_RECOMP_DIR}/recomp_*.cpp")
set(_mp7_resume_main_source "")
set(_mp7_resume_wait_source "")
set(_mp7_resume_start_source "")
foreach(_source IN LISTS _mp7_resume_sources)
    file(READ "${_source}" _source_text)
    string(FIND "${_source_text}" "void main(PPCContext* ctx, Memory* mem) {" _main_pos)
    if(NOT _main_pos EQUAL -1)
        set(_mp7_resume_main_source "${_source}")
        set(_mp7_resume_main_text "${_source_text}")
    endif()
    string(FIND "${_source_text}" "void __start(PPCContext* ctx, Memory* mem) {" _start_pos)
    if(NOT _start_pos EQUAL -1)
        set(_mp7_resume_start_source "${_source}")
        set(_mp7_resume_start_text "${_source_text}")
    endif()
    string(FIND "${_source_text}" "void fn_8000e8f4(PPCContext* ctx, Memory* mem) {" _wait_pos)
    if(NOT _wait_pos EQUAL -1)
        set(_mp7_resume_wait_source "${_source}")
        set(_mp7_resume_wait_text "${_source_text}")
    endif()
endforeach()
if(NOT _mp7_resume_main_source OR NOT _mp7_resume_start_source OR NOT _mp7_resume_wait_source)
    message(FATAL_ERROR "Cannot install MP7 continuation trampolines: main, __start, or fn_8000e8f4 source was not found.")
endif()
if(NOT _mp7_resume_main_source STREQUAL _mp7_resume_start_source)
    message(FATAL_ERROR "Expected main and __start to share a generated DOL translation unit.")
endif()

# Resume fn_8000e8f4 directly at its saved return PC after the OS context
# restore. The marker is checked before the optional HLE shortcut/prologue.
if(NOT _mp7_resume_wait_text MATCHES "MP7_CONTEXT_RESUME_E920_ENTRY")
    set(_needle "void fn_8000e8f4(PPCContext* ctx, Memory* mem) {\n")
    set(_replacement [=[
void fn_8000e8f4(PPCContext* ctx, Memory* mem) {
    if (ctx->pc == 0x8000E920u) {
        ctx->pc = 0;
        goto label_8000E920;
    } // MP7_CONTEXT_RESUME_E920_ENTRY
]=])
    string(FIND "${_mp7_resume_wait_text}" "${_needle}" _pos)
    if(_pos EQUAL -1)
        message(FATAL_ERROR "Cannot add E920 resume entry to fn_8000e8f4.")
    endif()
    string(REPLACE "${_needle}" "${_replacement}" _mp7_resume_wait_text "${_mp7_resume_wait_text}")
endif()
if(NOT _mp7_resume_wait_text MATCHES "MP7_LOCAL_CONTEXT_RESUME_8000E920")
    message(FATAL_ERROR "The E920 resume label is missing from fn_8000e8f4.")
endif()
file(WRITE "${_mp7_resume_wait_source}" "${_mp7_resume_wait_text}")

# Resume main at the caller LR saved by fn_8000e8f4 (0x80005AB4). This skips
# main's prologue because the original guest stack frame is already restored.
if(NOT _mp7_resume_main_text MATCHES "MP7_CONTEXT_RESUME_05AB4_ENTRY")
    set(_needle "void main(PPCContext* ctx, Memory* mem) {\n")
    set(_replacement [=[
void main(PPCContext* ctx, Memory* mem) {
    if (ctx->pc == 0x80005AB4u) {
        ctx->pc = 0;
        goto label_80005AB4;
    } // MP7_CONTEXT_RESUME_05AB4_ENTRY
]=])
    string(FIND "${_mp7_resume_main_text}" "${_needle}" _pos)
    if(_pos EQUAL -1)
        message(FATAL_ERROR "Cannot add 05AB4 resume entry to main.")
    endif()
    string(REPLACE "${_needle}" "${_replacement}" _mp7_resume_main_text "${_mp7_resume_main_text}")
endif()
set(_main_return_needle "    // 0x80005AB4: bl")
string(FIND "${_mp7_resume_main_text}" "${_main_return_needle}" _main_return_pos)
if(_main_return_pos EQUAL -1)
    message(FATAL_ERROR "Cannot locate main continuation instruction 0x80005AB4.")
endif()
if(NOT _mp7_resume_main_text MATCHES "label_80005AB4: // MP7_CONTEXT_RESUME_05AB4_LABEL")
    set(_main_return_replacement "label_80005AB4: // MP7_CONTEXT_RESUME_05AB4_LABEL\n    // 0x80005AB4: bl")
    string(REPLACE "${_main_return_needle}" "${_main_return_replacement}"
        _mp7_resume_main_text "${_mp7_resume_main_text}")
endif()

# If main ever returns, its saved caller PC is 0x800032AC inside __start.
if(NOT _mp7_resume_main_text MATCHES "MP7_CONTEXT_RESUME_032AC_ENTRY")
    set(_needle "void __start(PPCContext* ctx, Memory* mem) {\n")
    set(_replacement [=[
void __start(PPCContext* ctx, Memory* mem) {
    if (ctx->pc == 0x800032ACu) {
        ctx->pc = 0;
        goto label_800032AC;
    } // MP7_CONTEXT_RESUME_032AC_ENTRY
]=])
    string(FIND "${_mp7_resume_main_text}" "${_needle}" _pos)
    if(_pos EQUAL -1)
        message(FATAL_ERROR "Cannot add 032AC resume entry to __start.")
    endif()
    string(REPLACE "${_needle}" "${_replacement}" _mp7_resume_main_text "${_mp7_resume_main_text}")
endif()
set(_start_return_needle "    // 0x800032AC: b")
string(FIND "${_mp7_resume_main_text}" "${_start_return_needle}" _start_return_pos)
if(_start_return_pos EQUAL -1)
    message(FATAL_ERROR "Cannot locate __start continuation instruction 0x800032AC.")
endif()
if(NOT _mp7_resume_main_text MATCHES "label_800032AC: // MP7_CONTEXT_RESUME_032AC_LABEL")
    set(_start_return_replacement "label_800032AC: // MP7_CONTEXT_RESUME_032AC_LABEL\n    // 0x800032AC: b")
    string(REPLACE "${_start_return_needle}" "${_start_return_replacement}"
        _mp7_resume_main_text "${_mp7_resume_main_text}")
endif()
file(WRITE "${_mp7_resume_main_source}" "${_mp7_resume_main_text}")

# Register the three continuation thunks. Each thunk runs the owning generated
# function with its saved PC marker. The first two propagate that function's
# restored caller LR to the next thunk; the final __start continuation returns
# normally, allowing the guest root to finish.
set(_mp7_resume_registry "${MP7_RECOMP_DIR}/recomp_register.cpp")
if(NOT EXISTS "${_mp7_resume_registry}")
    message(FATAL_ERROR "Cannot install MP7 continuation trampolines: recomp_register.cpp is missing.")
endif()
file(READ "${_mp7_resume_registry}" _mp7_resume_registry_text)
if(NOT _mp7_resume_registry_text MATCHES "MP7_CONTEXT_RESUME_TRAMPOLINES")
    set(_registry_needle "    table.register_func(0x8000E8F4, mp7::fn_8000e8f4);")
    set(_registry_replacement [=[
    table.register_func(0x8000E8F4, mp7::fn_8000e8f4);
    // MP7_CONTEXT_RESUME_TRAMPOLINES
    table.register_func(0x8000E830, +[](gcrecomp::PPCContext* ctx, gcrecomp::Memory* mem) {
        ctx->pc = 0x8000E830u;
        mp7::fn_8000e7e4(ctx, mem);
        throw gcrecomp::GuestContextTransfer{ctx->lr};
    });
    // MP7_CONTEXT_RESUME_E888_TRAMPOLINE
    table.register_func(0x8000E888, +[](gcrecomp::PPCContext* ctx, gcrecomp::Memory* mem) {
        ctx->pc = 0x8000E888u;
        mp7::fn_8000e864(ctx, mem);
        throw gcrecomp::GuestContextTransfer{ctx->lr};
    });
    // MP7_CONTEXT_RESUME_D5A0_TRAMPOLINE
    table.register_func(0x8003D5A0, +[](gcrecomp::PPCContext* ctx, gcrecomp::Memory* mem) {
        ctx->pc = 0x8003D5A0u;
        mp7::fn_8003d244(ctx, mem);
        throw gcrecomp::GuestContextTransfer{ctx->lr};
    });
    table.register_func(0x8000E920, +[](gcrecomp::PPCContext* ctx, gcrecomp::Memory* mem) {
        ctx->pc = 0x8000E920u;
        mp7::fn_8000e8f4(ctx, mem);
        throw gcrecomp::GuestContextTransfer{ctx->lr};
    });
    table.register_func(0x8003C3E8, +[](gcrecomp::PPCContext* ctx, gcrecomp::Memory* mem) {
        ctx->pc = 0x8003C3E8u;
        mp7::fn_8003c3a4(ctx, mem);
        throw gcrecomp::GuestContextTransfer{ctx->lr};
    });
    table.register_func(0x80005AB4, +[](gcrecomp::PPCContext* ctx, gcrecomp::Memory* mem) {
        ctx->pc = 0x80005AB4u;
        mp7::main(ctx, mem);
        throw gcrecomp::GuestContextTransfer{ctx->lr};
    });
    table.register_func(0x800032AC, +[](gcrecomp::PPCContext* ctx, gcrecomp::Memory* mem) {
        ctx->pc = 0x800032ACu;
        mp7::__start(ctx, mem);
    });]=])
    string(FIND "${_mp7_resume_registry_text}" "${_registry_needle}" _registry_pos)
    if(_registry_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install continuation trampoline registrations after fn_8000e8f4.")
    endif()
    string(REPLACE "${_registry_needle}" "${_registry_replacement}"
        _mp7_resume_registry_text "${_mp7_resume_registry_text}")
    file(WRITE "${_mp7_resume_registry}" "${_mp7_resume_registry_text}")
endif()

# Existing generated registry files already contain MP7_CONTEXT_RESUME_TRAMPOLINES,
# so the original one-time insertion block above will be skipped. Add the E888
# thunk independently and idempotently for those generated sources.
if(NOT _mp7_resume_registry_text MATCHES "MP7_CONTEXT_RESUME_E888_TRAMPOLINE")
    set(_mp7_e888_registry_needle [=[
    table.register_func(0x8000E830, +[](gcrecomp::PPCContext* ctx, gcrecomp::Memory* mem) {
        ctx->pc = 0x8000E830u;
        mp7::fn_8000e7e4(ctx, mem);
        throw gcrecomp::GuestContextTransfer{ctx->lr};
    });]=])
    set(_mp7_e888_registry_replacement [=[
    table.register_func(0x8000E830, +[](gcrecomp::PPCContext* ctx, gcrecomp::Memory* mem) {
        ctx->pc = 0x8000E830u;
        mp7::fn_8000e7e4(ctx, mem);
        throw gcrecomp::GuestContextTransfer{ctx->lr};
    });
    // MP7_CONTEXT_RESUME_E888_TRAMPOLINE
    table.register_func(0x8000E888, +[](gcrecomp::PPCContext* ctx, gcrecomp::Memory* mem) {
        ctx->pc = 0x8000E888u;
        mp7::fn_8000e864(ctx, mem);
        throw gcrecomp::GuestContextTransfer{ctx->lr};
    });]=])
    string(FIND "${_mp7_resume_registry_text}" "${_mp7_e888_registry_needle}" _mp7_e888_registry_pos)
    if(_mp7_e888_registry_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install E888 continuation thunk after the E830 registration.")
    endif()
    string(REPLACE "${_mp7_e888_registry_needle}" "${_mp7_e888_registry_replacement}"
        _mp7_resume_registry_text "${_mp7_resume_registry_text}")
    file(WRITE "${_mp7_resume_registry}" "${_mp7_resume_registry_text}")
endif()

# Existing registration tables may already have been initialized before this
# patch. Install the newly observed D5A0 thunk independently of the one-time
# legacy trampoline insertion block.
if(NOT _mp7_resume_registry_text MATCHES "MP7_CONTEXT_RESUME_D5A0_TRAMPOLINE")
    set(_mp7_d5a0_registry_needle [=[
    table.register_func(0x8000E888, +[](gcrecomp::PPCContext* ctx, gcrecomp::Memory* mem) {
        ctx->pc = 0x8000E888u;
        mp7::fn_8000e864(ctx, mem);
        throw gcrecomp::GuestContextTransfer{ctx->lr};
    });]=])
    set(_mp7_d5a0_registry_replacement [=[
    table.register_func(0x8000E888, +[](gcrecomp::PPCContext* ctx, gcrecomp::Memory* mem) {
        ctx->pc = 0x8000E888u;
        mp7::fn_8000e864(ctx, mem);
        throw gcrecomp::GuestContextTransfer{ctx->lr};
    });
    // MP7_CONTEXT_RESUME_D5A0_TRAMPOLINE
    table.register_func(0x8003D5A0, +[](gcrecomp::PPCContext* ctx, gcrecomp::Memory* mem) {
        ctx->pc = 0x8003D5A0u;
        mp7::fn_8003d244(ctx, mem);
        throw gcrecomp::GuestContextTransfer{ctx->lr};
    });]=])
    string(FIND "${_mp7_resume_registry_text}" "${_mp7_d5a0_registry_needle}" _mp7_d5a0_registry_pos)
    if(_mp7_d5a0_registry_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install D5A0 continuation thunk after the E888 registration.")
    endif()
    string(REPLACE "${_mp7_d5a0_registry_needle}" "${_mp7_d5a0_registry_replacement}"
        _mp7_resume_registry_text "${_mp7_resume_registry_text}")
    file(WRITE "${_mp7_resume_registry}" "${_mp7_resume_registry_text}")
endif()


# Crash8: bootmp7Dll::func_900000A0 calls the DOL context helper at section
# offset 0xC8 and resumes at 0xCC. The scheduler can unwind past the caller's
# host frame, so expose that interior guest PC as a synthetic REL dispatch
# entry. The wrapper sets a PC marker, resumes the owning function at 0xCC,
# then transfers to the LR restored by that function's epilogue.
set(_mp7_bootmp7_rel_resume_source "${MP7_RECOMP_DIR}/rel_bootmp7Dll_0000.cpp")
set(_mp7_bootmp7_rel_resume_registry "${MP7_RECOMP_DIR}/rel_bootmp7Dll_register.cpp")
foreach(_path IN ITEMS "${_mp7_bootmp7_rel_resume_source}" "${_mp7_bootmp7_rel_resume_registry}")
    if(NOT EXISTS "${_path}")
        message(FATAL_ERROR "Cannot install Crash8 REL continuation dispatch: missing ${_path}")
    endif()
endforeach()

file(READ "${_mp7_bootmp7_rel_resume_source}" _mp7_bootmp7_rel_resume_text)
if(NOT _mp7_bootmp7_rel_resume_text MATCHES "MP7_BOOTMP7_RESUME_ENTRY_900000CC")
    set(_mp7_bootmp7_rel_entry_needle "void func_900000A0(PPCContext* ctx, Memory* mem) {\n")
    set(_mp7_bootmp7_rel_entry_replacement [=[
void func_900000A0(PPCContext* ctx, Memory* mem) {
    if (ctx->pc == base[1] + 0xCCu) {
        ctx->pc = 0;
        goto label_900000CC;
    } // MP7_BOOTMP7_RESUME_ENTRY_900000CC
]=])
    string(FIND "${_mp7_bootmp7_rel_resume_text}" "${_mp7_bootmp7_rel_entry_needle}" _mp7_bootmp7_rel_entry_pos)
    if(_mp7_bootmp7_rel_entry_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install Crash8 REL continuation entry in func_900000A0.")
    endif()
    string(REPLACE "${_mp7_bootmp7_rel_entry_needle}" "${_mp7_bootmp7_rel_entry_replacement}"
        _mp7_bootmp7_rel_resume_text "${_mp7_bootmp7_rel_resume_text}")
endif()

if(NOT _mp7_bootmp7_rel_resume_text MATCHES "MP7_BOOTMP7_RESUME_LABEL_900000CC")
    set(_mp7_bootmp7_rel_label_needle "    // 0x900000CC: lwz\n")
    set(_mp7_bootmp7_rel_label_replacement "label_900000CC: // MP7_BOOTMP7_RESUME_LABEL_900000CC\n    // 0x900000CC: lwz\n")
    string(FIND "${_mp7_bootmp7_rel_resume_text}" "${_mp7_bootmp7_rel_label_needle}" _mp7_bootmp7_rel_label_pos)
    if(_mp7_bootmp7_rel_label_pos EQUAL -1)
        message(FATAL_ERROR "Cannot find the 0x900000CC continuation instruction in bootmp7Dll.")
    endif()
    string(REPLACE "${_mp7_bootmp7_rel_label_needle}" "${_mp7_bootmp7_rel_label_replacement}"
        _mp7_bootmp7_rel_resume_text "${_mp7_bootmp7_rel_resume_text}")
endif()
if(NOT _mp7_bootmp7_rel_resume_text MATCHES "MP7_BOOTMP7_RESUME_LABEL_900027E4")
    set(_mp7_bootmp7_rel_label_27e4_needle "    // 0x900027E4: addi\n")
    set(_mp7_bootmp7_rel_label_27e4_replacement "mp7_resume_label_900027E4: // MP7_BOOTMP7_RESUME_LABEL_900027E4\n    // 0x900027E4: addi\n")
    string(FIND "${_mp7_bootmp7_rel_resume_text}" "${_mp7_bootmp7_rel_label_27e4_needle}" _mp7_bootmp7_rel_label_27e4_pos)
    if(_mp7_bootmp7_rel_label_27e4_pos EQUAL -1)
        message(FATAL_ERROR "Cannot find the 0x900027E4 continuation instruction in bootmp7Dll.")
    endif()
    string(REPLACE "${_mp7_bootmp7_rel_label_27e4_needle}" "${_mp7_bootmp7_rel_label_27e4_replacement}"
        _mp7_bootmp7_rel_resume_text "${_mp7_bootmp7_rel_resume_text}")
endif()

if(NOT _mp7_bootmp7_rel_resume_text MATCHES "MP7_BOOTMP7_RESUME_LABEL_90002860")
    set(_mp7_bootmp7_rel_label_2860_needle "    // 0x90002860: bl\n")
    set(_mp7_bootmp7_rel_label_2860_replacement "mp7_resume_label_90002860: // MP7_BOOTMP7_RESUME_LABEL_90002860\n    // 0x90002860: bl\n")
    string(FIND "${_mp7_bootmp7_rel_resume_text}" "${_mp7_bootmp7_rel_label_2860_needle}" _mp7_bootmp7_rel_label_2860_pos)
    if(_mp7_bootmp7_rel_label_2860_pos EQUAL -1)
        message(FATAL_ERROR "Cannot find the 0x90002860 continuation instruction in bootmp7Dll.")
    endif()
    string(REPLACE "${_mp7_bootmp7_rel_label_2860_needle}" "${_mp7_bootmp7_rel_label_2860_replacement}"
        _mp7_bootmp7_rel_resume_text "${_mp7_bootmp7_rel_resume_text}")
endif()
file(WRITE "${_mp7_bootmp7_rel_resume_source}" "${_mp7_bootmp7_rel_resume_text}")

file(READ "${_mp7_bootmp7_rel_resume_registry}" _mp7_bootmp7_rel_registry_text)
if(NOT _mp7_bootmp7_rel_registry_text MATCHES "MP7_BOOTMP7_REL_DISPATCH_ENTRY_900000CC")
    set(_mp7_bootmp7_rel_registry_needle "    {1u, 0xA0u, func_900000A0},")
    set(_mp7_bootmp7_rel_registry_replacement [=[
    {1u, 0xA0u, func_900000A0},
    // MP7_BOOTMP7_REL_DISPATCH_ENTRY_900000CC
    {1u, 0xCCu, +[](gcrecomp::PPCContext* ctx, gcrecomp::Memory* mem) {
        ctx->pc = rel_bootmp7Dll::base[1] + 0xCCu;
        rel_bootmp7Dll::func_900000A0(ctx, mem);
        throw gcrecomp::GuestContextTransfer{ctx->lr};
    }},
]=])
    string(FIND "${_mp7_bootmp7_rel_registry_text}" "${_mp7_bootmp7_rel_registry_needle}" _mp7_bootmp7_rel_registry_pos)
    if(_mp7_bootmp7_rel_registry_pos EQUAL -1)
        message(FATAL_ERROR "Cannot register Crash8 REL continuation after func_900000A0.")
    endif()
    string(REPLACE "${_mp7_bootmp7_rel_registry_needle}" "${_mp7_bootmp7_rel_registry_replacement}"
        _mp7_bootmp7_rel_registry_text "${_mp7_bootmp7_rel_registry_text}")
endif()
file(WRITE "${_mp7_bootmp7_rel_resume_registry}" "${_mp7_bootmp7_rel_registry_text}")

# Crash10: the resumed REL context at runtime PC 0x805D77B4 is the
# continuation after the context-save call at section offset 0x26CC.
# That PC belongs to func_900024E4 (entry offset 0x24E4), not a registered
# function boundary. Route it through the owning function just like 0xCC.
if(NOT _mp7_bootmp7_rel_resume_text MATCHES "MP7_BOOTMP7_RESUME_ENTRY_900026D0")
    set(_mp7_bootmp7_rel_entry_26d0_needle "void func_900024E4(PPCContext* ctx, Memory* mem) {\n")
    set(_mp7_bootmp7_rel_entry_26d0_replacement [=[
void func_900024E4(PPCContext* ctx, Memory* mem) {
    if (ctx->pc == base[1] + 0x26D0u) {
        ctx->pc = 0;
        goto mp7_resume_label_900026D0;
    }
    if (ctx->pc == base[1] + 0x27E4u) {
        ctx->pc = 0;
        goto mp7_resume_label_900027E4;
    }
    if (ctx->pc == base[1] + 0x2860u) {
        ctx->pc = 0;
        goto mp7_resume_label_90002860;
    } // MP7_BOOTMP7_RESUME_ENTRY_900026D0
]=])
    string(FIND "${_mp7_bootmp7_rel_resume_text}" "${_mp7_bootmp7_rel_entry_26d0_needle}" _mp7_bootmp7_rel_entry_26d0_pos)
    if(_mp7_bootmp7_rel_entry_26d0_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install Crash10 REL continuation entry in func_900024E4.")
    endif()
    string(REPLACE "${_mp7_bootmp7_rel_entry_26d0_needle}" "${_mp7_bootmp7_rel_entry_26d0_replacement}"
        _mp7_bootmp7_rel_resume_text "${_mp7_bootmp7_rel_resume_text}")
endif()

# Crash11: the latest dump resumes at section offset 0x26E8, the
# instruction immediately after a context-save helper call at 0x26E4.
# Route this interior PC through func_900024E4 so its restored LR is
# propagated by the same synthetic dispatch mechanism as the earlier sites.
if(NOT _mp7_bootmp7_rel_resume_text MATCHES "MP7_BOOTMP7_RESUME_ENTRY_900026E8")
    set(_mp7_bootmp7_rel_entry_26e8_needle "void func_900024E4(PPCContext* ctx, Memory* mem) {\n")
    set(_mp7_bootmp7_rel_entry_26e8_replacement [=[
void func_900024E4(PPCContext* ctx, Memory* mem) {
    if (ctx->pc == base[1] + 0x26E8u) {
        ctx->pc = 0;
        goto mp7_resume_label_900026E8;
    } // MP7_BOOTMP7_RESUME_ENTRY_900026E8
]=])
    string(FIND "${_mp7_bootmp7_rel_resume_text}" "${_mp7_bootmp7_rel_entry_26e8_needle}" _mp7_bootmp7_rel_entry_26e8_pos)
    if(_mp7_bootmp7_rel_entry_26e8_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install Crash11 REL continuation entry in func_900024E4.")
    endif()
    string(REPLACE "${_mp7_bootmp7_rel_entry_26e8_needle}" "${_mp7_bootmp7_rel_entry_26e8_replacement}"
        _mp7_bootmp7_rel_resume_text "${_mp7_bootmp7_rel_resume_text}")
endif()

if(NOT _mp7_bootmp7_rel_resume_text MATCHES "MP7_BOOTMP7_RESUME_LABEL_900026E8")
    set(_mp7_bootmp7_rel_label_26e8_needle "    // 0x900026E8:")
    set(_mp7_bootmp7_rel_label_26e8_replacement "    mp7_resume_label_900026E8: // MP7_BOOTMP7_RESUME_LABEL_900026E8\n    // 0x900026E8:")
    string(FIND "${_mp7_bootmp7_rel_resume_text}" "${_mp7_bootmp7_rel_label_26e8_needle}" _mp7_bootmp7_rel_label_26e8_pos)
    if(_mp7_bootmp7_rel_label_26e8_pos EQUAL -1)
        message(FATAL_ERROR "Cannot find the 0x900026E8 continuation instruction in bootmp7Dll.")
    endif()
    string(REPLACE "${_mp7_bootmp7_rel_label_26e8_needle}" "${_mp7_bootmp7_rel_label_26e8_replacement}"
        _mp7_bootmp7_rel_resume_text "${_mp7_bootmp7_rel_resume_text}")
endif()

if(NOT _mp7_bootmp7_rel_resume_text MATCHES "MP7_BOOTMP7_RESUME_LABEL_900026D0")
    set(_mp7_bootmp7_rel_label_26d0_needle "    // 0x900026D0: bl\n")
    set(_mp7_bootmp7_rel_label_26d0_replacement "mp7_resume_label_900026D0: // MP7_BOOTMP7_RESUME_LABEL_900026D0\n    // 0x900026D0: bl\n")
    string(FIND "${_mp7_bootmp7_rel_resume_text}" "${_mp7_bootmp7_rel_label_26d0_needle}" _mp7_bootmp7_rel_label_26d0_pos)
    if(_mp7_bootmp7_rel_label_26d0_pos EQUAL -1)
        message(FATAL_ERROR "Cannot find the 0x900026D0 continuation instruction in bootmp7Dll.")
    endif()
    string(REPLACE "${_mp7_bootmp7_rel_label_26d0_needle}" "${_mp7_bootmp7_rel_label_26d0_replacement}"
        _mp7_bootmp7_rel_resume_text "${_mp7_bootmp7_rel_resume_text}")
endif()
file(WRITE "${_mp7_bootmp7_rel_resume_source}" "${_mp7_bootmp7_rel_resume_text}")

if(NOT _mp7_bootmp7_rel_registry_text MATCHES "MP7_BOOTMP7_REL_DISPATCH_ENTRY_900026D0")
    set(_mp7_bootmp7_rel_registry_26d0_needle "    {1u, 0x24E4u, func_900024E4},")
    set(_mp7_bootmp7_rel_registry_26d0_replacement [=[
    {1u, 0x24E4u, func_900024E4},
    // MP7_BOOTMP7_REL_DISPATCH_ENTRY_900026D0
    {1u, 0x26D0u, +[](gcrecomp::PPCContext* ctx, gcrecomp::Memory* mem) {
        ctx->pc = rel_bootmp7Dll::base[1] + 0x26D0u;
        rel_bootmp7Dll::func_900024E4(ctx, mem);
        throw gcrecomp::GuestContextTransfer{ctx->lr};
    }},
    // MP7_BOOTMP7_REL_DISPATCH_ENTRY_900027E4
    {1u, 0x27E4u, +[](gcrecomp::PPCContext* ctx, gcrecomp::Memory* mem) {
        ctx->pc = rel_bootmp7Dll::base[1] + 0x27E4u;
        rel_bootmp7Dll::func_900024E4(ctx, mem);
        throw gcrecomp::GuestContextTransfer{ctx->lr};
    }},
    // MP7_BOOTMP7_REL_DISPATCH_ENTRY_90002860
    {1u, 0x2860u, +[](gcrecomp::PPCContext* ctx, gcrecomp::Memory* mem) {
        ctx->pc = rel_bootmp7Dll::base[1] + 0x2860u;
        rel_bootmp7Dll::func_900024E4(ctx, mem);
        throw gcrecomp::GuestContextTransfer{ctx->lr};
    }},
]=])
    string(FIND "${_mp7_bootmp7_rel_registry_text}" "${_mp7_bootmp7_rel_registry_26d0_needle}" _mp7_bootmp7_rel_registry_26d0_pos)
    if(_mp7_bootmp7_rel_registry_26d0_pos EQUAL -1)
        message(FATAL_ERROR "Cannot register Crash10 REL continuation after func_900024E4.")
    endif()
    string(REPLACE "${_mp7_bootmp7_rel_registry_26d0_needle}" "${_mp7_bootmp7_rel_registry_26d0_replacement}"
        _mp7_bootmp7_rel_registry_text "${_mp7_bootmp7_rel_registry_text}")
endif()
if(NOT _mp7_bootmp7_rel_registry_text MATCHES "MP7_BOOTMP7_REL_DISPATCH_ENTRY_900026E8")
    set(_mp7_bootmp7_rel_registry_26e8_needle "    // MP7_BOOTMP7_REL_DISPATCH_ENTRY_900026D0")
    set(_mp7_bootmp7_rel_registry_26e8_replacement [=[
    // MP7_BOOTMP7_REL_DISPATCH_ENTRY_900026E8
    {1u, 0x26E8u, +[](gcrecomp::PPCContext* ctx, gcrecomp::Memory* mem) {
        ctx->pc = rel_bootmp7Dll::base[1] + 0x26E8u;
        rel_bootmp7Dll::func_900024E4(ctx, mem);
        throw gcrecomp::GuestContextTransfer{ctx->lr};
    }},
    // MP7_BOOTMP7_REL_DISPATCH_ENTRY_900026D0]=])
    string(FIND "${_mp7_bootmp7_rel_registry_text}" "${_mp7_bootmp7_rel_registry_26e8_needle}" _mp7_bootmp7_rel_registry_26e8_pos)
    if(_mp7_bootmp7_rel_registry_26e8_pos EQUAL -1)
        message(FATAL_ERROR "Cannot register Crash11 REL continuation before the 0x26D0 entry.")
    endif()
    string(REPLACE "${_mp7_bootmp7_rel_registry_26e8_needle}" "${_mp7_bootmp7_rel_registry_26e8_replacement}"
        _mp7_bootmp7_rel_registry_text "${_mp7_bootmp7_rel_registry_text}")

endif()

file(WRITE "${_mp7_bootmp7_rel_resume_registry}" "${_mp7_bootmp7_rel_registry_text}")
set(MP7_CONTEXT_BOOTMP7_REL_RESUME_SOURCE "${_mp7_bootmp7_rel_resume_source}")
set(MP7_CONTEXT_BOOTMP7_REL_REGISTRY_SOURCE "${_mp7_bootmp7_rel_resume_registry}")

message(STATUS "MP7 continuation trampolines installed for 0x8000E830, 0x8000E888, 0x8000E920, 0x8003C3E8, 0x8003D5A0, 0x80005AB4, and 0x800032AC.")

set(MP7_CONTEXT_TRANSFER_SOURCE "${_mp7_context_guest_source}")
message(STATUS "MP7 guest context-transfer support installed.")
