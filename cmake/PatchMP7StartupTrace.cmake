# Build one regenerated DOL translation unit with checkpoints in the main boot path.
# The original 517-object set remains untouched; only recomp_0000.cpp is replaced
# in this diagnostic executable.
option(MP7_STARTUP_TRACE "Recompile recomp_0000.cpp with main-startup checkpoints" OFF)

if(MP7_STARTUP_TRACE)
    if(NOT MP7_EXTERNAL_GAME_OBJECTS_DIR)
        message(FATAL_ERROR "MP7_STARTUP_TRACE requires MP7_EXTERNAL_GAME_OBJECTS_DIR.")
    endif()

    set(_mp7_startup_trace_file "${MP7_RECOMP_DIR}/recomp_0000.cpp")
    if(NOT EXISTS "${_mp7_startup_trace_file}")
        message(FATAL_ERROR "MP7 startup trace source is missing: ${_mp7_startup_trace_file}")
    endif()

    file(READ "${_mp7_startup_trace_file}" _mp7_startup_trace_source)

    if(NOT _mp7_startup_trace_source MATCHES "MP7_STARTUP_TRACE_INCLUDE")
        set(_mp7_include_needle [=[#include "recomp_common.h"]=])
        string(FIND "${_mp7_startup_trace_source}" "${_mp7_include_needle}" _mp7_include_pos)
        if(_mp7_include_pos EQUAL -1)
            message(FATAL_ERROR "MP7 startup trace could not find recomp_common.h include.")
        endif()
        set(_mp7_include_replacement [=[#include <cstdio>
 // MP7_STARTUP_TRACE_INCLUDE
#include "recomp_common.h"]=])
        string(REPLACE "${_mp7_include_needle}" "${_mp7_include_replacement}"
            _mp7_startup_trace_source "${_mp7_startup_trace_source}")
    endif()

    if(NOT _mp7_startup_trace_source MATCHES "MP7_STARTUP_TRACE_ENTRY")
        set(_mp7_entry_needle [=[void fn_8000ad94(PPCContext* ctx, Memory* mem) {]=])
        string(FIND "${_mp7_startup_trace_source}" "${_mp7_entry_needle}" _mp7_entry_pos)
        if(_mp7_entry_pos EQUAL -1)
            message(FATAL_ERROR "MP7 startup trace could not find fn_8000ad94.")
        endif()
        set(_mp7_entry_replacement [=[void fn_8000ad94(PPCContext* ctx, Memory* mem) {
    // MP7_STARTUP_TRACE_ENTRY
    std::fprintf(stderr, "[MP7 startup trace] entered fn_8000AD94 r1=0x%08X r3=0x%08X\n",
                 ctx->r[1], ctx->r[3]);
    std::fflush(stderr);]=])
        string(REPLACE "${_mp7_entry_needle}" "${_mp7_entry_replacement}"
            _mp7_startup_trace_source "${_mp7_startup_trace_source}")
    endif()

    if(NOT _mp7_startup_trace_source MATCHES "MP7_STARTUP_TRACE_CALLS")
    macro(mp7_startup_trace_after _needle _checkpoint)
        string(FIND "${_mp7_startup_trace_source}" "${_needle}" _mp7_call_pos)
        if(_mp7_call_pos EQUAL -1)
            message(FATAL_ERROR "MP7 startup trace could not find checkpoint: ${_checkpoint}")
        endif()
        string(REPLACE "${_needle}" "${_checkpoint}"
            _mp7_startup_trace_source "${_mp7_startup_trace_source}")
    endmacro()

    mp7_startup_trace_after(
        [=[    ctx->lr = 0x8000AE70u; fn_80072374(ctx, mem); // bl]=]
        [=[    std::fprintf(stderr, "[MP7 startup trace] before fn_80072374\n");
    std::fflush(stderr);
    ctx->lr = 0x8000AE70u; fn_80072374(ctx, mem); // bl
    std::fprintf(stderr, "[MP7 startup trace] returned from fn_80072374 r3=0x%08X\n", ctx->r[3]);
    std::fflush(stderr);]=])

    mp7_startup_trace_after(
        [=[    ctx->lr = 0x8000AE74u; fn_80041c68(ctx, mem); // bl]=]
        [=[    ctx->lr = 0x8000AE74u; fn_80041c68(ctx, mem); // bl
    std::fprintf(stderr, "[MP7 startup trace] returned from fn_80041C68 r3=0x%08X\n", ctx->r[3]);
    std::fflush(stderr);]=])

    mp7_startup_trace_after(
        [=[    ctx->lr = 0x8000AE7Cu; fn_8000b820(ctx, mem); // bl]=]
        [=[    ctx->lr = 0x8000AE7Cu; fn_8000b820(ctx, mem); // bl
    std::fprintf(stderr, "[MP7 startup trace] returned from fn_8000B820 r3=0x%08X\n", ctx->r[3]);
    std::fflush(stderr);]=])

    mp7_startup_trace_after(
        [=[    ctx->lr = 0x8000AE80u; fn_80041e80(ctx, mem); // bl]=]
        [=[    std::fprintf(stderr, "[MP7 startup trace] before fn_80041E80\n");
    std::fflush(stderr);
    ctx->lr = 0x8000AE80u; fn_80041e80(ctx, mem); // bl
    std::fprintf(stderr, "[MP7 startup trace] returned from fn_80041E80 r3=0x%08X\n", ctx->r[3]);
    std::fflush(stderr);]=])

    mp7_startup_trace_after(
        [=[    ctx->lr = 0x8000AE84u; fn_800593b0(ctx, mem); // bl]=]
        [=[    ctx->lr = 0x8000AE84u; fn_800593b0(ctx, mem); // bl
    std::fprintf(stderr, "[MP7 startup trace] returned from fn_800593B0 r3=0x%08X\n", ctx->r[3]);
    std::fflush(stderr);]=])

    mp7_startup_trace_after(
        [=[    ctx->lr = 0x8000AED0u; fn_80058bc4(ctx, mem); // bl]=]
        [=[    ctx->lr = 0x8000AED0u; fn_80058bc4(ctx, mem); // bl
    std::fprintf(stderr, "[MP7 startup trace] fn_8000AD94 reached return path\n");
    std::fflush(stderr);
    // MP7_STARTUP_TRACE_CALLS]=])
    endif()

    set(_mp7_resource_trace_file "${MP7_RECOMP_DIR}/recomp_0036.cpp")
    if(NOT EXISTS "${_mp7_resource_trace_file}")
        message(FATAL_ERROR "MP7 resource trace source is missing: ${_mp7_resource_trace_file}")
    endif()
    find_package(Python3 REQUIRED COMPONENTS Interpreter)
    execute_process(
        COMMAND "${Python3_EXECUTABLE}"
            "${CMAKE_CURRENT_SOURCE_DIR}/tools/instrument_generated_function.py"
            --source "${_mp7_resource_trace_file}"
            --function fn_80147084
        RESULT_VARIABLE _mp7_resource_trace_result
        OUTPUT_VARIABLE _mp7_resource_trace_output
        ERROR_VARIABLE _mp7_resource_trace_error
    )
    if(NOT _mp7_resource_trace_result EQUAL 0)
        message(FATAL_ERROR
            "Could not instrument MP7 resource initializer: ${_mp7_resource_trace_output}${_mp7_resource_trace_error}")
    endif()
    message(STATUS "${_mp7_resource_trace_output}")
    set(MP7_RESOURCE_TRACE_SOURCE "${_mp7_resource_trace_file}")

    set(_mp7_parent_trace_file "${MP7_RECOMP_DIR}/recomp_0005.cpp")
    if(NOT EXISTS "${_mp7_parent_trace_file}")
        message(FATAL_ERROR "MP7 initializer parent trace source is missing: ${_mp7_parent_trace_file}")
    endif()
    execute_process(
        COMMAND "${Python3_EXECUTABLE}"
            "${CMAKE_CURRENT_SOURCE_DIR}/tools/instrument_generated_function.py"
            --source "${_mp7_parent_trace_file}"
            --function fn_80041e80
        RESULT_VARIABLE _mp7_parent_trace_result
        OUTPUT_VARIABLE _mp7_parent_trace_output
        ERROR_VARIABLE _mp7_parent_trace_error
    )
    if(NOT _mp7_parent_trace_result EQUAL 0)
        message(FATAL_ERROR
            "Could not instrument MP7 initializer parent: ${_mp7_parent_trace_output}${_mp7_parent_trace_error}")
    endif()
    message(STATUS "${_mp7_parent_trace_output}")
    set(MP7_PARENT_TRACE_SOURCE "${_mp7_parent_trace_file}")

    file(WRITE "${_mp7_startup_trace_file}" "${_mp7_startup_trace_source}")
    set(MP7_STARTUP_TRACE_SOURCE "${_mp7_startup_trace_file}")
    message(STATUS "MP7 startup trace enabled: replacing recomp_0000.cpp with checkpoint-instrumented source.")
endif()
