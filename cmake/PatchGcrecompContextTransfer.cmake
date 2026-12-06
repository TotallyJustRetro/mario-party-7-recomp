# MP7 uses OSLoadContext-style operations that restore a saved guest LR and
# branch to it. A normal generated C++ return cannot represent that non-local
# PowerPC control transfer, so unwind to a guest-dispatch boundary and resume
# at the saved guest address there.
set(_mp7_context_header "${gcrecomp_SOURCE_DIR}/include/gcrecomp/runtime.h")
set(_mp7_context_dispatch "${gcrecomp_SOURCE_DIR}/src/runtime/func_table.cpp")
set(_mp7_context_threads "${gcrecomp_SOURCE_DIR}/src/os/threads.cpp")
set(_mp7_context_guest_source "${MP7_RECOMP_DIR}/recomp_0000.cpp")

foreach(_path IN ITEMS
    "${_mp7_context_header}"
    "${_mp7_context_dispatch}"
    "${_mp7_context_threads}"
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
    static std::atomic<unsigned> transfer_log_count{0};
    while (guest_address != 0) {
        try {
            g_func_table.call(guest_address, ctx, mem);
            return;
        } catch (const GuestContextTransfer& transfer) {
            guest_address = transfer.target;
            const unsigned log_index =
                transfer_log_count.fetch_add(1, std::memory_order_relaxed);
            if (log_index < 64) {
                std::fprintf(stderr,
                             "[gcrecomp context] resumed target=0x%08X "
                             "r1=0x%08X lr=0x%08X\n",
                             guest_address, ctx->r[1], ctx->lr);
                std::fflush(stderr);
            }
        }
    }
}

bool runtime_init() {]=])
    string(REPLACE "${_mp7_context_impl_needle}" "${_mp7_context_impl_replacement}"
        _mp7_context_dispatch_source "${_mp7_context_dispatch_source}")
    file(WRITE "${_mp7_context_dispatch}" "${_mp7_context_dispatch_source}")
endif()

# Guest threads and interrupt handlers are separate native entry boundaries.
# Catching the transfer here lets them resume without unwinding into the host
# thread's scheduler bookkeeping.
file(READ "${_mp7_context_threads}" _mp7_context_threads_source)
if(NOT _mp7_context_threads_source MATCHES "MP7_CONTEXT_TRANSFER_ROOTS")
    set(_mp7_context_irq_needle "if (handler) g_func_table.call(handler, &c, mem);")
    set(_mp7_context_thread_needle "g_func_table.call(t->func, &c, mem);")
    string(FIND "${_mp7_context_threads_source}" "${_mp7_context_irq_needle}" _mp7_context_irq_pos)
    string(FIND "${_mp7_context_threads_source}" "${_mp7_context_thread_needle}" _mp7_context_thread_pos)
    if(_mp7_context_irq_pos EQUAL -1 OR _mp7_context_thread_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 context-transfer roots: scheduler dispatch call sites not found.")
    endif()
    string(REPLACE "${_mp7_context_irq_needle}"
        "if (handler) run_guest_context(handler, &c, mem); // MP7_CONTEXT_TRANSFER_ROOTS"
        _mp7_context_threads_source "${_mp7_context_threads_source}")
    string(REPLACE "${_mp7_context_thread_needle}"
        "run_guest_context(t->func, &c, mem);"
        _mp7_context_threads_source "${_mp7_context_threads_source}")
    file(WRITE "${_mp7_context_threads}" "${_mp7_context_threads_source}")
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
    string(REGEX MATCH "\\r?\\n}([ \\t\\r\\n]*)\\r?\\n[ \\t]*// ---- (fn|func)_[A-Za-z0-9_]+" _mp7_context_guest_end_match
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

set(MP7_CONTEXT_TRANSFER_SOURCE "${_mp7_context_guest_source}")
message(STATUS "MP7 guest context-transfer support installed.")
