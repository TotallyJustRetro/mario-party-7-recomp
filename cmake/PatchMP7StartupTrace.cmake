# Instrument the three guest functions that lead from the main startup
# caller into MP7's resource initialization. Only these generated translation
# units are rebuilt; all other generated object files remain precompiled.
option(MP7_STARTUP_TRACE "Recompile selected MP7 startup functions with call checkpoints" OFF)

if(MP7_STARTUP_TRACE)
    find_package(Python3 REQUIRED COMPONENTS Interpreter)
    set(_mp7_instrumenter "${CMAKE_CURRENT_SOURCE_DIR}/tools/instrument_generated_function.py")


    function(mp7_instrument_discovered _function_name _output_variable)
        set(_mp7_discovered_instrument_args
            --source-dir "${MP7_RECOMP_DIR}"
            --function "${_function_name}")
        if("${_function_name}" STREQUAL "func_8000B7A0")
            # The game helper restores a saved PPCContext and branches through its LR.
            list(APPEND _mp7_discovered_instrument_args --log-context-restore)
        endif()
        if("${_function_name}" STREQUAL "fn_80147774" OR
           "${_function_name}" STREQUAL "fn_800aadd4" OR
           "${_function_name}" STREQUAL "__DVDInterruptHandler")
            # These functions dispatch guest callbacks through function pointers.
            # Logging the resolved targets tells us which DVD stage actually runs.
            list(APPEND _mp7_discovered_instrument_args --log-indirect)
        endif()
        execute_process(
            COMMAND "${Python3_EXECUTABLE}" "${_mp7_instrumenter}"
                ${_mp7_discovered_instrument_args}
            RESULT_VARIABLE _discovered_result
            OUTPUT_VARIABLE _discovered_output
            ERROR_VARIABLE _discovered_error
        )
        if(NOT _discovered_result EQUAL 0)
            message(FATAL_ERROR
                "Could not instrument ${_function_name}: ${_discovered_output}${_discovered_error}")
        endif()
        string(FIND "${_discovered_output}" "SOURCE_PATH=" _discovered_path_start)
        if(_discovered_path_start LESS 0)
            message(FATAL_ERROR "Instrumenter did not report the source path for ${_function_name}: ${_discovered_output}")
        endif()
        math(EXPR _discovered_path_start "${_discovered_path_start} + 12")
        string(SUBSTRING "${_discovered_output}" ${_discovered_path_start} -1 _discovered_source)
        string(STRIP "${_discovered_source}" _discovered_source)
        message(STATUS "${_discovered_output}")
        set(${_output_variable} "${_discovered_source}" PARENT_SCOPE)
    endfunction()

    function(mp7_instrument_generated _source_name _function_name _output_variable)
        set(_source_path "${MP7_RECOMP_DIR}/${_source_name}")
        if(NOT EXISTS "${_source_path}")
            message(FATAL_ERROR "MP7 trace source is missing: ${_source_path}")
        endif()

        execute_process(
            COMMAND "${Python3_EXECUTABLE}" "${_mp7_instrumenter}"
                --source "${_source_path}"
                --function "${_function_name}"
            RESULT_VARIABLE _instrument_result
            OUTPUT_VARIABLE _instrument_output
            ERROR_VARIABLE _instrument_error
        )
        if(NOT _instrument_result EQUAL 0)
            message(FATAL_ERROR
                "Could not instrument ${_function_name}: ${_instrument_output}${_instrument_error}")
        endif()

        string(STRIP "${_instrument_output}" _instrument_output)
        message(STATUS "${_instrument_output}")
        set(${_output_variable} "${_source_path}" PARENT_SCOPE)
    endfunction()

    mp7_instrument_generated("recomp_0000.cpp" "fn_8000ad94" MP7_STARTUP_TRACE_SOURCE)
    mp7_instrument_generated("recomp_0005.cpp" "fn_80041e80" MP7_PARENT_TRACE_SOURCE)
    mp7_instrument_generated("recomp_0036.cpp" "fn_80147084" MP7_RESOURCE_TRACE_SOURCE)

    execute_process(
        COMMAND "${Python3_EXECUTABLE}" "${_mp7_instrumenter}"
            --source-dir "${MP7_RECOMP_DIR}"
            --function fn_800a94cc
            --log-cstr-reg 3
        RESULT_VARIABLE _mp7_parser_trace_result
        OUTPUT_VARIABLE _mp7_parser_trace_output
        ERROR_VARIABLE _mp7_parser_trace_error
    )
    if(NOT _mp7_parser_trace_result EQUAL 0)
        message(FATAL_ERROR
            "Could not instrument fn_800a94cc: ${_mp7_parser_trace_output}${_mp7_parser_trace_error}")
    endif()
    string(FIND "${_mp7_parser_trace_output}" "SOURCE_PATH=" _mp7_parser_path_start)
    if(_mp7_parser_path_start LESS 0)
        message(FATAL_ERROR "Parser instrumenter did not report its source path: ${_mp7_parser_trace_output}")
    endif()
    math(EXPR _mp7_parser_path_start "${_mp7_parser_path_start} + 12")
    string(SUBSTRING "${_mp7_parser_trace_output}" ${_mp7_parser_path_start} -1 MP7_PARSER_TRACE_SOURCE)
    string(STRIP "${MP7_PARSER_TRACE_SOURCE}" MP7_PARSER_TRACE_SOURCE)
    message(STATUS "${_mp7_parser_trace_output}")

    # Trace the real path-walking routine behind the tiny 0x800A94CC entry stub.
    execute_process(
        COMMAND "${Python3_EXECUTABLE}" "${_mp7_instrumenter}"
            --source-dir "${MP7_RECOMP_DIR}"
            --function fn_800a94d4
            --log-cstr-reg 3
        RESULT_VARIABLE _mp7_fst_lookup_trace_result
        OUTPUT_VARIABLE _mp7_fst_lookup_trace_output
        ERROR_VARIABLE _mp7_fst_lookup_trace_error
    )
    if(NOT _mp7_fst_lookup_trace_result EQUAL 0)
        message(FATAL_ERROR
            "Could not instrument fn_800a94d4: ${_mp7_fst_lookup_trace_output}${_mp7_fst_lookup_trace_error}")
    endif()
    string(FIND "${_mp7_fst_lookup_trace_output}" "SOURCE_PATH=" _mp7_fst_lookup_path_start)
    if(_mp7_fst_lookup_path_start LESS 0)
        message(FATAL_ERROR "FST lookup instrumenter did not report its source path: ${_mp7_fst_lookup_trace_output}")
    endif()
    math(EXPR _mp7_fst_lookup_path_start "${_mp7_fst_lookup_path_start} + 12")
    string(SUBSTRING "${_mp7_fst_lookup_trace_output}" ${_mp7_fst_lookup_path_start} -1 MP7_PATH_LOOKUP_TRACE_SOURCE)
    string(STRIP "${MP7_PATH_LOOKUP_TRACE_SOURCE}" MP7_PATH_LOOKUP_TRACE_SOURCE)
    message(STATUS "${_mp7_fst_lookup_trace_output}")

    # DVDInit is the routine that calls __DVDFSInit and populates the globals
    # consumed by the native FST path walker. Trace both levels so the next
    # runtime log proves whether the real guest initialization now runs.
    foreach(_mp7_dvd_init_function IN ITEMS "func_800A9D70" "__DVDFSInit")
        execute_process(
            COMMAND "${Python3_EXECUTABLE}" "${_mp7_instrumenter}"
                --source-dir "${MP7_RECOMP_DIR}"
                --function "${_mp7_dvd_init_function}"
            RESULT_VARIABLE _mp7_dvd_init_trace_result
            OUTPUT_VARIABLE _mp7_dvd_init_trace_output
            ERROR_VARIABLE _mp7_dvd_init_trace_error
        )
        if(NOT _mp7_dvd_init_trace_result EQUAL 0)
            message(FATAL_ERROR
                "Could not instrument ${_mp7_dvd_init_function}: ${_mp7_dvd_init_trace_output}${_mp7_dvd_init_trace_error}")
        endif()
        string(FIND "${_mp7_dvd_init_trace_output}" "SOURCE_PATH=" _mp7_dvd_init_path_start)
        if(_mp7_dvd_init_path_start LESS 0)
            message(FATAL_ERROR
                "DVD init instrumenter did not report its source path: ${_mp7_dvd_init_trace_output}")
        endif()
        math(EXPR _mp7_dvd_init_path_start "${_mp7_dvd_init_path_start} + 12")
        string(SUBSTRING "${_mp7_dvd_init_trace_output}" ${_mp7_dvd_init_path_start} -1 _mp7_dvd_init_source)
        string(STRIP "${_mp7_dvd_init_source}" _mp7_dvd_init_source)
        if(NOT _mp7_dvd_init_source STREQUAL MP7_PARSER_TRACE_SOURCE)
            message(FATAL_ERROR
                "${_mp7_dvd_init_function} is in a separate generated file; add its source to the diagnostic object set.")
        endif()
        message(STATUS "${_mp7_dvd_init_trace_output}")
    endforeach()
    # Trace the next resource-loader functions after the FST lookup succeeds.
    # These live in the same generated translation unit as fn_80147084.
    # Collect every generated translation unit touched by the follow-up probes.
    # Some related functions are split across source files, so do not assume
    # they share recomp_0036.cpp with fn_80147084.
    set(MP7_EXTRA_TRACE_SOURCES)
    foreach(_mp7_followup_function IN ITEMS
        "fn_80147774" "fn_80147784" "fn_801477b4" "fn_800a9c34" "fn_800a9c3c"
        # The latest runtime now passes DVD inquiry and sector reads. Trace the
        # next device/audio initialization path where the guest stops.
        "fn_800b2140" "fn_8009e3a0" "fn_800b2004" "fn_800b1f10"
        "fn_800ac190" "fn_800ac22c" "fn_800abf04"
        # Trace the custom PPC context restore used by MP7's startup task loop.
        "func_8000B7A0")
        mp7_instrument_discovered("${_mp7_followup_function}" _mp7_followup_source)
        list(APPEND MP7_EXTRA_TRACE_SOURCES "${_mp7_followup_source}")
    endforeach()

    # Inspect the native DVD command lifecycle. The queue starter dispatches
    # callbacks indirectly; the DI setup routine writes the low-level hardware
    # registers; the registered interrupt handler completes the command.
    foreach(_mp7_dvd_function IN ITEMS
        "__DVDInterruptHandler"
        "fn_800ab968"
        "fn_800aadd4"
        "fn_800aade0"
        "fn_800a8a38"
        "fn_800a8bc8"
        "fn_800ab334")
        mp7_instrument_discovered("${_mp7_dvd_function}" _mp7_dvd_source)
        list(APPEND MP7_EXTRA_TRACE_SOURCES "${_mp7_dvd_source}")
    endforeach()

    # Preserve the scheduler callback traces from the previous investigation.
    mp7_instrument_discovered("fn_8007234c" MP7_CALLBACK_TRACE_SOURCE)
    mp7_instrument_discovered("fn_800acbb0" MP7_DVD_IRQ_TRACE_SOURCE)
    list(APPEND MP7_EXTRA_TRACE_SOURCES
        "${MP7_CALLBACK_TRACE_SOURCE}"
        "${MP7_DVD_IRQ_TRACE_SOURCE}")
    list(REMOVE_DUPLICATES MP7_EXTRA_TRACE_SOURCES)

endif()
