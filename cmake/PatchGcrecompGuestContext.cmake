# Keep lightweight thread-local guest context available for the bounded stall snapshot.
# This patch does not print anything and has negligible cost outside FuncTable dispatch.
set(_mp7_guest_context_header "${gcrecomp_SOURCE_DIR}/include/gcrecomp/runtime.h")
set(_mp7_guest_context_table "${gcrecomp_SOURCE_DIR}/src/runtime/func_table.cpp")

foreach(_path IN ITEMS "${_mp7_guest_context_header}" "${_mp7_guest_context_table}")
    if(NOT EXISTS "${_path}")
        message(FATAL_ERROR "Cannot install MP7 guest-context tracking: missing ${_path}")
    endif()
endforeach()

file(READ "${_mp7_guest_context_header}" _mp7_guest_context_header_text)
if(NOT _mp7_guest_context_header_text MATCHES "MP7_LAST_GUEST_FUNCTION_DIAG")
    set(_mp7_guest_context_decl_needle "void trace_enter(uint32_t addr);")
    string(FIND "${_mp7_guest_context_header_text}" "${_mp7_guest_context_decl_needle}" _mp7_guest_context_decl_pos)
    if(_mp7_guest_context_decl_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 guest-context tracking: trace_enter declaration not found.")
    endif()
    set(_mp7_guest_context_decl_replacement [=[
void trace_enter(uint32_t addr);
// MP7_LAST_GUEST_FUNCTION_DIAG: active recompiled dispatch and actual guest CPU context.
uint32_t last_guest_function();
const PPCContext* last_guest_context();]=])
    string(REPLACE "${_mp7_guest_context_decl_needle}" "${_mp7_guest_context_decl_replacement}"
        _mp7_guest_context_header_text "${_mp7_guest_context_header_text}")
    file(WRITE "${_mp7_guest_context_header}" "${_mp7_guest_context_header_text}")
endif()

file(READ "${_mp7_guest_context_table}" _mp7_guest_context_table_text)
if(NOT _mp7_guest_context_table_text MATCHES "MP7_LAST_GUEST_FUNCTION_DIAG")
    set(_mp7_guest_context_trace_needle "void trace_enter(uint32_t addr) {")
    string(FIND "${_mp7_guest_context_table_text}" "${_mp7_guest_context_trace_needle}" _mp7_guest_context_trace_pos)
    if(_mp7_guest_context_trace_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 guest-context tracking: trace_enter implementation not found.")
    endif()
    set(_mp7_guest_context_trace_replacement [=[
static thread_local uint32_t g_mp7_last_guest_function = 0;
static thread_local const PPCContext* g_mp7_guest_context = nullptr;

// MP7_LAST_GUEST_FUNCTION_DIAG: lightweight guest context accessors for snapshots.
uint32_t last_guest_function() {
    return g_mp7_last_guest_function;
}

const PPCContext* last_guest_context() {
    return g_mp7_guest_context;
}

void trace_enter(uint32_t addr) {
    g_mp7_last_guest_function = addr;]=])
    string(REPLACE "${_mp7_guest_context_trace_needle}" "${_mp7_guest_context_trace_replacement}"
        _mp7_guest_context_table_text "${_mp7_guest_context_table_text}")
    file(WRITE "${_mp7_guest_context_table}" "${_mp7_guest_context_table_text}")
endif()

file(READ "${_mp7_guest_context_table}" _mp7_guest_context_table_text)
if(NOT _mp7_guest_context_table_text MATCHES "MP7_ACTIVE_FUNC_TABLE_CONTEXT")
    set(_mp7_guest_context_call_needle [=[
void FuncTable::call(uint32_t gc_addr, PPCContext* ctx, Memory* mem) const {
    if (gc_addr == 0) return; // Null function pointer — skip silently
]=])
    string(FIND "${_mp7_guest_context_table_text}" "${_mp7_guest_context_call_needle}" _mp7_guest_context_call_pos)
    if(_mp7_guest_context_call_pos EQUAL -1)
        message(FATAL_ERROR "Cannot install MP7 guest-context tracking: FuncTable::call entry not found.")
    endif()
    set(_mp7_guest_context_call_replacement [=[
void FuncTable::call(uint32_t gc_addr, PPCContext* ctx, Memory* mem) const {
    if (gc_addr == 0) return; // Null function pointer — skip silently

    // MP7_ACTIVE_FUNC_TABLE_CONTEXT: maintain the active guest dispatch for
    // the bounded stall snapshot, including nested interrupt/callback dispatches.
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
    string(REPLACE "${_mp7_guest_context_call_needle}" "${_mp7_guest_context_call_replacement}"
        _mp7_guest_context_table_text "${_mp7_guest_context_table_text}")
    file(WRITE "${_mp7_guest_context_table}" "${_mp7_guest_context_table_text}")
endif()

message(STATUS "MP7 lightweight guest-context tracking installed; verbose audits remain optional.")
