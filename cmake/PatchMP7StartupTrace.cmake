# Instrument the three guest functions that lead from the main startup
# caller into MP7's resource initialization. Only these generated translation
# units are rebuilt; all other generated object files remain precompiled.
option(MP7_STARTUP_TRACE "Recompile selected MP7 startup functions with call checkpoints" OFF)

if(MP7_STARTUP_TRACE)
    find_package(Python3 REQUIRED COMPONENTS Interpreter)
    set(_mp7_instrumenter "${CMAKE_CURRENT_SOURCE_DIR}/tools/instrument_generated_function.py")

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
endif()
