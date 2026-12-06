cmake_minimum_required(VERSION 3.29)
cmake_policy(SET CMP0091 NEW)
project(CruiseNavigator LANGUAGES C CXX)

if(NOT WIN32)
    message(FATAL_ERROR "Cruise Navigator currently builds its native desktop port for Windows only.")
endif()

set(CMAKE_C_STANDARD 17)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

# Static MSVC runtime: the downloadable folder should not depend on a separate
# Visual C++ redistributable installation.
if(MSVC)
    set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
endif()

# The final executable uses SDL3's GP module to consume raw GX FIFO commands.
# Compile-only matrix jobs do not need SDL3, so keep their configuration lean.
set(MP7_BUILD_GROUP "" CACHE STRING
    "Compile-only source group (dol or rel-N); empty builds the full executable")
if(MP7_BUILD_GROUP)
    set(GCRECOMP_FETCH_SDL3 OFF CACHE BOOL "" FORCE)
else()
    set(GCRECOMP_FETCH_SDL3 ON CACHE BOOL "" FORCE)
endif()

option(MP7_ENABLE_VERBOSE_DIAGNOSTICS "Enable high-volume guest, callback, and scheduler audit logging" OFF)
option(MP7_ENABLE_INPUT_DIAGNOSTICS "Log host controller state and guest PADRead state transitions" ON)

include(FetchContent)

# Fetch the runtime/toolkit used to generate this project's recompiled C++.
# Pin the revision so a future upstream API change cannot silently break MP7.
set(GCRECOMP_BUILD_TOOLS OFF CACHE BOOL "" FORCE)
set(GCRECOMP_BUILD_RUNTIME ON CACHE BOOL "" FORCE)
set(GCRECOMP_BUILD_EXAMPLE OFF CACHE BOOL "" FORCE)
set(GCRECOMP_OVERLAY OFF CACHE BOOL "" FORCE)
set(GCRECOMP_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(BUILD_TESTING OFF CACHE BOOL "" FORCE)
FetchContent_Declare(gcrecomp
    GIT_REPOSITORY https://github.com/To-Recomp/gcrecomp.git
    GIT_TAG 4da822cee8bfb590723823cba312ceb418346308)
FetchContent_MakeAvailable(gcrecomp)

# Always retain the small thread-local guest-context tracker used by the
# one-shot stall snapshot. High-volume audit output remains opt-in below.
include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/PatchGcrecompGuestContext.cmake")
include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/PatchGcrecompPadStateSync.cmake")
include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/PatchGcrecompInputAudit.cmake")
if(MP7_ENABLE_INPUT_DIAGNOSTICS)
    target_compile_definitions(gcrecomp_runtime PRIVATE MP7_ENABLE_INPUT_DIAGNOSTICS=1)
    if(TARGET gcrecomp_gp)
        target_compile_definitions(gcrecomp_gp PRIVATE MP7_ENABLE_INPUT_DIAGNOSTICS=1)
    endif()
endif()

if(MP7_ENABLE_VERBOSE_DIAGNOSTICS)
    target_compile_definitions(gcrecomp_runtime PRIVATE MP7_ENABLE_VERBOSE_DIAGNOSTICS=1)
endif()
include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/PatchGcrecompDVD.cmake")
if(MP7_ENABLE_VERBOSE_DIAGNOSTICS)
    include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/PatchGcrecompDiagnostics.cmake")
else()
    message(STATUS "MP7 verbose guest diagnostics disabled (use -DMP7_ENABLE_VERBOSE_DIAGNOSTICS=ON to enable).")
endif()
include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/PatchGcrecompMP7Scheduler.cmake")
# Register-level DI/DMA handling for MP7's native DVD driver.
# Keep the Windows link workflow validating changes to the local DI runtime source.
# DI DMA destinations use the tracked cached-memory path.
include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/PatchGcrecompDI.cmake")
# Emulate the AI streaming clock/sample counter used by MP7 startup.
include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/PatchGcrecompAI.cmake")
# Deliver GP Pixel Engine Token and Finish interrupts to the guest PE handlers.
include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/PatchGcrecompPE.cmake")
# Capture coherent guest/scheduler/device state after a watchdog stall request.
include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/PatchGcrecompStallDiagnostics.cmake")

# SDL2 remains the launcher's configuration UI dependency. The game renderer
# is gcrecomp_gp, which uses SDL3 and is enabled only for the final link build.
if(NOT MP7_BUILD_GROUP)
    if(NOT SDL2_DIR)
        message(FATAL_ERROR
            "SDL2 was not found. Download SDL2-devel-2.32.10-VC.zip, extract it, "
            "and pass -DSDL2_DIR=<SDL2-2.32.10>/cmake.")
    endif()
    # SDL2 is loaded dynamically for the launcher UI because SDL3 is linked
    # statically for the game's GP renderer. This avoids duplicate SDL_* exports.
    get_filename_component(MP7_SDL2_PACKAGE_ROOT "${SDL2_DIR}" DIRECTORY)
    set(MP7_SDL2_INCLUDE_DIR "${MP7_SDL2_PACKAGE_ROOT}/include")
    set(MP7_SDL2_RUNTIME_DLL "${MP7_SDL2_PACKAGE_ROOT}/lib/x64/SDL2.dll")
    foreach(required_sdl2_file IN ITEMS
        "${MP7_SDL2_INCLUDE_DIR}/SDL.h"
        "${MP7_SDL2_RUNTIME_DLL}")
        if(NOT EXISTS "${required_sdl2_file}")
            message(FATAL_ERROR "The SDL2 package is missing: ${required_sdl2_file}")
        endif()
    endforeach()
endif()

# The generated game source is deliberately not stored in this public repo.
# CI checks out the matching private source bundle and passes this directory in.
set(MP7_RECOMP_DIR "${CMAKE_CURRENT_SOURCE_DIR}/mp7-gcrecomp-out" CACHE PATH
    "Directory containing the privately stored MP7 gcrecomp output")

foreach(required_file IN ITEMS recomp_0000.cpp recomp_register.cpp recomp_funcs.h recomp_common.h)
    if(NOT EXISTS "${MP7_RECOMP_DIR}/${required_file}")
        message(FATAL_ERROR
            "Missing ${required_file} in MP7_RECOMP_DIR='${MP7_RECOMP_DIR}'. "
            "Extract the private mp7-gcrecomp-output.zip archive or pass -DMP7_RECOMP_DIR=<path>.")
    endif()
endforeach()

file(GLOB MP7_DOL_SOURCES CONFIGURE_DEPENDS
    "${MP7_RECOMP_DIR}/recomp_[0-9]*.cpp")
file(GLOB MP7_REL_SOURCES CONFIGURE_DEPENDS
    "${MP7_RECOMP_DIR}/rel_*.cpp")

if(NOT MP7_DOL_SOURCES)
    message(FATAL_ERROR "No recomp_####.cpp files were found in '${MP7_RECOMP_DIR}'.")
endif()
if(NOT MP7_REL_SOURCES)
    message(FATAL_ERROR "No rel_*.cpp files were found in '${MP7_RECOMP_DIR}'.")
endif()

set(MP7_BUILD_GROUP "" CACHE STRING
    "Compile-only source group (dol or rel-N); empty builds the full executable")
set(MP7_GROUP_MANIFEST "" CACHE FILEPATH
    "Absolute-path source manifest created by tools/partition_generated_sources.py")
set(MP7_EXTERNAL_GAME_OBJECTS_DIR "" CACHE PATH
    "Directory containing precompiled generated game .obj files for the final link")

include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/PatchGcrecompContextTransfer.cmake")
include("${CMAKE_CURRENT_SOURCE_DIR}/cmake/PatchMP7StartupTrace.cmake")

if(MP7_BUILD_GROUP AND MP7_EXTERNAL_GAME_OBJECTS_DIR)
    message(FATAL_ERROR "MP7_BUILD_GROUP and MP7_EXTERNAL_GAME_OBJECTS_DIR are mutually exclusive.")
endif()

if(MP7_BUILD_GROUP)
    if(NOT EXISTS "${MP7_GROUP_MANIFEST}")
        message(FATAL_ERROR
            "MP7_GROUP_MANIFEST is required for compile group '${MP7_BUILD_GROUP}'.")
    endif()
    file(STRINGS "${MP7_GROUP_MANIFEST}" MP7_SELECTED_GAME_SOURCES)
    if(NOT MP7_SELECTED_GAME_SOURCES)
        message(FATAL_ERROR "The source manifest for '${MP7_BUILD_GROUP}' is empty.")
    endif()
    message(STATUS
        "Building generated source group '${MP7_BUILD_GROUP}' "
        "with ${MP7_SELECTED_GAME_SOURCES}")
else()
    set(MP7_SELECTED_GAME_SOURCES
        ${MP7_DOL_SOURCES}
        ${MP7_REL_SOURCES}
        "${MP7_RECOMP_DIR}/recomp_register.cpp")
endif()

# A normal local build compiles an OBJECT library. The parallel CI experiment
# can instead supply prebuilt object files collected from independent matrix
# jobs. In either case objects are passed directly to the final executable so
# REL static registration initializers cannot be discarded by archive linking.
if(MP7_EXTERNAL_GAME_OBJECTS_DIR)
    file(GLOB_RECURSE MP7_PREBUILT_GAME_OBJECTS CONFIGURE_DEPENDS
        "${MP7_EXTERNAL_GAME_OBJECTS_DIR}/*.obj")
    if(NOT MP7_PREBUILT_GAME_OBJECTS)
        message(FATAL_ERROR
            "No prebuilt game object files found under '${MP7_EXTERNAL_GAME_OBJECTS_DIR}'.")
    endif()
    set(MP7_GAME_OBJECTS ${MP7_PREBUILT_GAME_OBJECTS})
    if(MP7_STARTUP_TRACE)
        # Replace exactly one stale prebuilt object with the checkpoint-instrumented source.
        list(FILTER MP7_PREBUILT_GAME_OBJECTS EXCLUDE REGEX "recomp_0000\\.cpp\\.obj$")
        set(MP7_GAME_OBJECTS ${MP7_PREBUILT_GAME_OBJECTS})
        add_library(mp7_startup_trace OBJECT "${MP7_STARTUP_TRACE_SOURCE}")
        target_include_directories(mp7_startup_trace PRIVATE
            "${MP7_RECOMP_DIR}"
            "${gcrecomp_SOURCE_DIR}/include")
        set_property(TARGET mp7_startup_trace PROPERTY CXX_SCAN_FOR_MODULES OFF)
        if(MSVC)
            target_compile_options(mp7_startup_trace PRIVATE /W0 /bigobj)
        else()
            target_compile_options(mp7_startup_trace PRIVATE
                -Wno-overflow -Wno-unused-variable -Wno-unused-but-set-variable)
        endif()
        list(FILTER MP7_PREBUILT_GAME_OBJECTS EXCLUDE REGEX "recomp_0036\\.cpp\\.obj$")
        list(FILTER MP7_PREBUILT_GAME_OBJECTS EXCLUDE REGEX "recomp_0005\\.cpp\\.obj$")
        get_filename_component(_mp7_parser_source_name "${MP7_PARSER_TRACE_SOURCE}" NAME)
        string(REPLACE "." "\\." _mp7_parser_object_regex "${_mp7_parser_source_name}.obj")
        list(FILTER MP7_PREBUILT_GAME_OBJECTS EXCLUDE REGEX "${_mp7_parser_object_regex}$")
        if(NOT MP7_PATH_LOOKUP_TRACE_SOURCE STREQUAL MP7_PARSER_TRACE_SOURCE
           AND NOT MP7_PATH_LOOKUP_TRACE_SOURCE STREQUAL MP7_STARTUP_TRACE_SOURCE
           AND NOT MP7_PATH_LOOKUP_TRACE_SOURCE STREQUAL MP7_PARENT_TRACE_SOURCE
           AND NOT MP7_PATH_LOOKUP_TRACE_SOURCE STREQUAL MP7_RESOURCE_TRACE_SOURCE)
            get_filename_component(_mp7_lookup_source_name "${MP7_PATH_LOOKUP_TRACE_SOURCE}" NAME)
            string(REPLACE "." "\\." _mp7_lookup_object_regex "${_mp7_lookup_source_name}.obj")
            list(FILTER MP7_PREBUILT_GAME_OBJECTS EXCLUDE REGEX "${_mp7_lookup_object_regex}$")
        endif()

        # Remove stale matrix objects for every generated source that was
        # instrumented for the follow-up resource-loader/callback diagnostics.
        foreach(_mp7_extra_source IN LISTS MP7_EXTRA_TRACE_SOURCES)
            if(_mp7_extra_source
               AND NOT _mp7_extra_source STREQUAL MP7_STARTUP_TRACE_SOURCE
               AND NOT _mp7_extra_source STREQUAL MP7_PARENT_TRACE_SOURCE
               AND NOT _mp7_extra_source STREQUAL MP7_RESOURCE_TRACE_SOURCE
               AND NOT _mp7_extra_source STREQUAL MP7_PARSER_TRACE_SOURCE
               AND NOT _mp7_extra_source STREQUAL MP7_PATH_LOOKUP_TRACE_SOURCE)
                get_filename_component(_mp7_extra_source_name "${_mp7_extra_source}" NAME)
                string(REPLACE "." "\\." _mp7_extra_object_regex "${_mp7_extra_source_name}.obj")
                list(FILTER MP7_PREBUILT_GAME_OBJECTS EXCLUDE REGEX "${_mp7_extra_object_regex}$")
            endif()
        endforeach()

        set(MP7_GAME_OBJECTS ${MP7_PREBUILT_GAME_OBJECTS})
        add_library(mp7_parent_trace OBJECT "${MP7_PARENT_TRACE_SOURCE}")
        target_include_directories(mp7_parent_trace PRIVATE
            "${MP7_RECOMP_DIR}"
            "${gcrecomp_SOURCE_DIR}/include")
        set_property(TARGET mp7_parent_trace PROPERTY CXX_SCAN_FOR_MODULES OFF)
        if(MSVC)
            target_compile_options(mp7_parent_trace PRIVATE /W0 /bigobj)
        else()
            target_compile_options(mp7_parent_trace PRIVATE
                -Wno-overflow -Wno-unused-variable -Wno-unused-but-set-variable)
        endif()
        add_library(mp7_resource_trace OBJECT "${MP7_RESOURCE_TRACE_SOURCE}")
        target_include_directories(mp7_resource_trace PRIVATE
            "${MP7_RECOMP_DIR}"
            "${gcrecomp_SOURCE_DIR}/include")
        set_property(TARGET mp7_resource_trace PROPERTY CXX_SCAN_FOR_MODULES OFF)
        if(MSVC)
            target_compile_options(mp7_resource_trace PRIVATE /W0 /bigobj)
        else()
            target_compile_options(mp7_resource_trace PRIVATE
                -Wno-overflow -Wno-unused-variable -Wno-unused-but-set-variable)
        endif()
        list(APPEND MP7_GAME_OBJECTS
            $<TARGET_OBJECTS:mp7_startup_trace>
            $<TARGET_OBJECTS:mp7_parent_trace>
            $<TARGET_OBJECTS:mp7_resource_trace>)

        if(NOT MP7_PARSER_TRACE_SOURCE STREQUAL MP7_STARTUP_TRACE_SOURCE
           AND NOT MP7_PARSER_TRACE_SOURCE STREQUAL MP7_PARENT_TRACE_SOURCE
           AND NOT MP7_PARSER_TRACE_SOURCE STREQUAL MP7_RESOURCE_TRACE_SOURCE)
            add_library(mp7_path_parser_trace OBJECT "${MP7_PARSER_TRACE_SOURCE}")
            target_include_directories(mp7_path_parser_trace PRIVATE
                "${MP7_RECOMP_DIR}"
                "${gcrecomp_SOURCE_DIR}/include")
            set_property(TARGET mp7_path_parser_trace PROPERTY CXX_SCAN_FOR_MODULES OFF)
            if(MSVC)
                target_compile_options(mp7_path_parser_trace PRIVATE /W0 /bigobj)
            else()
                target_compile_options(mp7_path_parser_trace PRIVATE
                    -Wno-overflow -Wno-unused-variable -Wno-unused-but-set-variable)
            endif()
            list(APPEND MP7_GAME_OBJECTS $<TARGET_OBJECTS:mp7_path_parser_trace>)
        endif()

        if(NOT MP7_PATH_LOOKUP_TRACE_SOURCE STREQUAL MP7_PARSER_TRACE_SOURCE
           AND NOT MP7_PATH_LOOKUP_TRACE_SOURCE STREQUAL MP7_STARTUP_TRACE_SOURCE
           AND NOT MP7_PATH_LOOKUP_TRACE_SOURCE STREQUAL MP7_PARENT_TRACE_SOURCE
           AND NOT MP7_PATH_LOOKUP_TRACE_SOURCE STREQUAL MP7_RESOURCE_TRACE_SOURCE)
            add_library(mp7_path_lookup_trace OBJECT "${MP7_PATH_LOOKUP_TRACE_SOURCE}")
            target_include_directories(mp7_path_lookup_trace PRIVATE
                "${MP7_RECOMP_DIR}"
                "${gcrecomp_SOURCE_DIR}/include")
            set_property(TARGET mp7_path_lookup_trace PROPERTY CXX_SCAN_FOR_MODULES OFF)
            if(MSVC)
                target_compile_options(mp7_path_lookup_trace PRIVATE /W0 /bigobj)
            else()
                target_compile_options(mp7_path_lookup_trace PRIVATE
                    -Wno-overflow -Wno-unused-variable -Wno-unused-but-set-variable)
            endif()
            list(APPEND MP7_GAME_OBJECTS $<TARGET_OBJECTS:mp7_path_lookup_trace>)
        endif()

        # Compile one extra object per distinct generated source file touched
        # by the follow-up resource-loader, callback, or DVD IRQ diagnostics.
        # Compare source basenames rather than raw paths: the instrumenter may
        # report forward slashes while CMake's explicit source paths use the
        # platform-native separator. Both still refer to the same translation
        # unit, and compiling it twice creates duplicate generated symbols.
        set(_mp7_existing_trace_source_names)
        foreach(_mp7_existing_trace_source IN ITEMS
            "${MP7_STARTUP_TRACE_SOURCE}"
            "${MP7_PARENT_TRACE_SOURCE}"
            "${MP7_RESOURCE_TRACE_SOURCE}"
            "${MP7_PARSER_TRACE_SOURCE}"
            "${MP7_PATH_LOOKUP_TRACE_SOURCE}")
            if(_mp7_existing_trace_source)
                get_filename_component(_mp7_existing_trace_name "${_mp7_existing_trace_source}" NAME)
                list(APPEND _mp7_existing_trace_source_names "${_mp7_existing_trace_name}")
            endif()
        endforeach()

        set(_mp7_extra_trace_targets)
        set(_mp7_extra_trace_target_names)
        foreach(_mp7_extra_source IN LISTS MP7_EXTRA_TRACE_SOURCES)
            if(_mp7_extra_source)
                get_filename_component(_mp7_extra_source_name "${_mp7_extra_source}" NAME)
                list(FIND _mp7_existing_trace_source_names "${_mp7_extra_source_name}" _mp7_existing_source_index)
                list(FIND _mp7_extra_trace_target_names "${_mp7_extra_source_name}" _mp7_extra_source_index)
                if(_mp7_existing_source_index EQUAL -1 AND _mp7_extra_source_index EQUAL -1)
                    list(APPEND _mp7_extra_trace_target_names "${_mp7_extra_source_name}")
                    # All generated translation units live directly under MP7_RECOMP_DIR.
                    # Rebuild using one canonical path for each basename.
                    list(APPEND _mp7_extra_trace_targets
                        "${MP7_RECOMP_DIR}/${_mp7_extra_source_name}")
                endif()
            endif()
        endforeach()

        set(_mp7_extra_trace_index 0)
        foreach(_mp7_extra_source IN LISTS _mp7_extra_trace_targets)
            set(_mp7_extra_target "mp7_extra_trace_${_mp7_extra_trace_index}")
            add_library(${_mp7_extra_target} OBJECT "${_mp7_extra_source}")
            target_include_directories(${_mp7_extra_target} PRIVATE
                "${MP7_RECOMP_DIR}"
                "${gcrecomp_SOURCE_DIR}/include")
            set_property(TARGET ${_mp7_extra_target} PROPERTY CXX_SCAN_FOR_MODULES OFF)
            if(MSVC)
                target_compile_options(${_mp7_extra_target} PRIVATE /W0 /bigobj)
            else()
                target_compile_options(${_mp7_extra_target} PRIVATE
                    -Wno-overflow -Wno-unused-variable -Wno-unused-but-set-variable)
            endif()
            list(APPEND MP7_GAME_OBJECTS $<TARGET_OBJECTS:${_mp7_extra_target}>)
            math(EXPR _mp7_extra_trace_index "${_mp7_extra_trace_index} + 1")
        endforeach()
    else()
        # The context-restore translation is patched in recomp_0000.cpp. Do
        # not link the stale matrix object when diagnostics are disabled.
        list(FILTER MP7_PREBUILT_GAME_OBJECTS EXCLUDE REGEX "recomp_0000\\.cpp\\.obj$")
        set(MP7_GAME_OBJECTS ${MP7_PREBUILT_GAME_OBJECTS})
        add_library(mp7_context_transfer OBJECT "${MP7_CONTEXT_TRANSFER_SOURCE}")
        target_include_directories(mp7_context_transfer PRIVATE
            "${MP7_RECOMP_DIR}"
            "${gcrecomp_SOURCE_DIR}/include")
        set_property(TARGET mp7_context_transfer PROPERTY CXX_SCAN_FOR_MODULES OFF)
        if(MSVC)
            target_compile_options(mp7_context_transfer PRIVATE /W0 /bigobj)
        else()
            target_compile_options(mp7_context_transfer PRIVATE
                -Wno-overflow -Wno-unused-variable -Wno-unused-but-set-variable)
        endif()
        list(APPEND MP7_GAME_OBJECTS $<TARGET_OBJECTS:mp7_context_transfer>)
    endif()

    # fn_8000e8f4 contains a local OSLoadContext continuation at 0x8000E920.
    # Its source is patched by PatchGcrecompContextTransfer.cmake, so replace
    # the stale prebuilt object unless an existing diagnostic target already
    # recompiles this exact translation unit.
    get_filename_component(_mp7_local_resume_source_name "${MP7_CONTEXT_LOCAL_RESUME_SOURCE}" NAME)
    set(_mp7_local_resume_source_already_built OFF)
    foreach(_mp7_existing_source IN ITEMS
        "${MP7_STARTUP_TRACE_SOURCE}"
        "${MP7_PARENT_TRACE_SOURCE}"
        "${MP7_RESOURCE_TRACE_SOURCE}"
        "${MP7_PARSER_TRACE_SOURCE}"
        "${MP7_PATH_LOOKUP_TRACE_SOURCE}"
        ${MP7_EXTRA_TRACE_SOURCES})
        if(_mp7_existing_source)
            get_filename_component(_mp7_existing_source_name "${_mp7_existing_source}" NAME)
            if("${_mp7_existing_source_name}" STREQUAL "${_mp7_local_resume_source_name}")
                set(_mp7_local_resume_source_already_built ON)
            endif()
        endif()
    endforeach()
    if(NOT _mp7_local_resume_source_already_built)
        string(REPLACE "." "\\." _mp7_local_resume_object_regex "${_mp7_local_resume_source_name}.obj")
        list(FILTER MP7_GAME_OBJECTS EXCLUDE REGEX "${_mp7_local_resume_object_regex}$")
        add_library(mp7_local_context_resume OBJECT "${MP7_CONTEXT_LOCAL_RESUME_SOURCE}")
        target_include_directories(mp7_local_context_resume PRIVATE
            "${MP7_RECOMP_DIR}"
            "${gcrecomp_SOURCE_DIR}/include")
        set_property(TARGET mp7_local_context_resume PROPERTY CXX_SCAN_FOR_MODULES OFF)
        if(MSVC)
            target_compile_options(mp7_local_context_resume PRIVATE /W0 /bigobj)
        else()
            target_compile_options(mp7_local_context_resume PRIVATE
                -Wno-overflow -Wno-unused-variable -Wno-unused-but-set-variable)
        endif()
        list(APPEND MP7_GAME_OBJECTS $<TARGET_OBJECTS:mp7_local_context_resume>)
    endif()

    # fn_8003c3a4 contains the caller continuation at 0x8003C3E8. Its source
    # is patched by PatchGcrecompContextTransfer.cmake, so replace the stale
    # prebuilt object unless an existing diagnostic target already compiles it.
    get_filename_component(_mp7_worker_caller_source_name
        "${MP7_CONTEXT_WORKER_CALLER_RESUME_SOURCE}" NAME)
    set(_mp7_worker_caller_source_already_built OFF)
    foreach(_mp7_existing_source IN ITEMS
        "${MP7_STARTUP_TRACE_SOURCE}"
        "${MP7_PARENT_TRACE_SOURCE}"
        "${MP7_RESOURCE_TRACE_SOURCE}"
        "${MP7_PARSER_TRACE_SOURCE}"
        "${MP7_PATH_LOOKUP_TRACE_SOURCE}"
        "${MP7_CONTEXT_TRANSFER_SOURCE}"
        "${MP7_CONTEXT_LOCAL_RESUME_SOURCE}"
        ${MP7_EXTRA_TRACE_SOURCES})
        if(_mp7_existing_source)
            get_filename_component(_mp7_existing_source_name "${_mp7_existing_source}" NAME)
            if("${_mp7_existing_source_name}" STREQUAL "${_mp7_worker_caller_source_name}")
                set(_mp7_worker_caller_source_already_built ON)
            endif()
        endif()
    endforeach()
    if(NOT _mp7_worker_caller_source_already_built)
        string(REPLACE "." "\\." _mp7_worker_caller_object_regex
            "${_mp7_worker_caller_source_name}.obj")
        list(FILTER MP7_GAME_OBJECTS EXCLUDE REGEX "${_mp7_worker_caller_object_regex}$")
        add_library(mp7_worker_caller_resume OBJECT
            "${MP7_CONTEXT_WORKER_CALLER_RESUME_SOURCE}")
        target_include_directories(mp7_worker_caller_resume PRIVATE
            "${MP7_RECOMP_DIR}"
            "${gcrecomp_SOURCE_DIR}/include")
        set_property(TARGET mp7_worker_caller_resume PROPERTY CXX_SCAN_FOR_MODULES OFF)
        if(MSVC)
            target_compile_options(mp7_worker_caller_resume PRIVATE /W0 /bigobj)
        else()
            target_compile_options(mp7_worker_caller_resume PRIVATE
                -Wno-overflow -Wno-unused-variable -Wno-unused-but-set-variable)
        endif()
        list(APPEND MP7_GAME_OBJECTS $<TARGET_OBJECTS:mp7_worker_caller_resume>)
    endif()

    # fn_8000e864 contains the newly observed worker continuation at
    # 0x8000E888. Compile its patched translation unit unless another
    # diagnostic target (including the E920 local-resume target) already does.
    get_filename_component(_mp7_worker_wait_resume_source_name
        "${MP7_CONTEXT_WORKER_WAIT_RESUME_SOURCE}" NAME)
    set(_mp7_worker_wait_resume_source_already_built OFF)
    foreach(_mp7_existing_source IN ITEMS
        "${MP7_STARTUP_TRACE_SOURCE}"
        "${MP7_PARENT_TRACE_SOURCE}"
        "${MP7_RESOURCE_TRACE_SOURCE}"
        "${MP7_PARSER_TRACE_SOURCE}"
        "${MP7_PATH_LOOKUP_TRACE_SOURCE}"
        "${MP7_CONTEXT_TRANSFER_SOURCE}"
        "${MP7_CONTEXT_LOCAL_RESUME_SOURCE}"
        "${MP7_CONTEXT_WORKER_CALLER_RESUME_SOURCE}"
        ${MP7_EXTRA_TRACE_SOURCES})
        if(_mp7_existing_source)
            get_filename_component(_mp7_existing_source_name "${_mp7_existing_source}" NAME)
            if("${_mp7_existing_source_name}" STREQUAL "${_mp7_worker_wait_resume_source_name}")
                set(_mp7_worker_wait_resume_source_already_built ON)
            endif()
        endif()
    endforeach()
    if(NOT _mp7_worker_wait_resume_source_already_built)
        string(REPLACE "." "\\." _mp7_worker_wait_resume_object_regex
            "${_mp7_worker_wait_resume_source_name}.obj")
        list(FILTER MP7_GAME_OBJECTS EXCLUDE REGEX "${_mp7_worker_wait_resume_object_regex}$")
        add_library(mp7_worker_wait_resume OBJECT
            "${MP7_CONTEXT_WORKER_WAIT_RESUME_SOURCE}")
        target_include_directories(mp7_worker_wait_resume PRIVATE
            "${MP7_RECOMP_DIR}"
            "${gcrecomp_SOURCE_DIR}/include")
        set_property(TARGET mp7_worker_wait_resume PROPERTY CXX_SCAN_FOR_MODULES OFF)
        if(MSVC)
            target_compile_options(mp7_worker_wait_resume PRIVATE /W0 /bigobj)
        else()
            target_compile_options(mp7_worker_wait_resume PRIVATE
                -Wno-overflow -Wno-unused-variable -Wno-unused-but-set-variable)
        endif()
        list(APPEND MP7_GAME_OBJECTS $<TARGET_OBJECTS:mp7_worker_wait_resume>)
    endif()

    # fn_8003d244 owns the next saved caller return at 0x8003D5A0.
    # It may share a TU with one of the other resume patches, so avoid compiling
    # the same generated source twice.
    get_filename_component(_mp7_worker_loop_resume_source_name
        "${MP7_CONTEXT_WORKER_LOOP_RESUME_SOURCE}" NAME)
    set(_mp7_worker_loop_resume_source_already_built OFF)
    foreach(_mp7_existing_source IN ITEMS
        "${MP7_STARTUP_TRACE_SOURCE}"
        "${MP7_PARENT_TRACE_SOURCE}"
        "${MP7_RESOURCE_TRACE_SOURCE}"
        "${MP7_PARSER_TRACE_SOURCE}"
        "${MP7_PATH_LOOKUP_TRACE_SOURCE}"
        "${MP7_CONTEXT_TRANSFER_SOURCE}"
        "${MP7_CONTEXT_LOCAL_RESUME_SOURCE}"
        "${MP7_CONTEXT_WORKER_CALLER_RESUME_SOURCE}"
        "${MP7_CONTEXT_WORKER_WAIT_RESUME_SOURCE}"
        ${MP7_EXTRA_TRACE_SOURCES})
        if(_mp7_existing_source)
            get_filename_component(_mp7_existing_source_name "${_mp7_existing_source}" NAME)
            if("${_mp7_existing_source_name}" STREQUAL "${_mp7_worker_loop_resume_source_name}")
                set(_mp7_worker_loop_resume_source_already_built ON)
            endif()
        endif()
    endforeach()
    if(NOT _mp7_worker_loop_resume_source_already_built)
        string(REPLACE "." "\\." _mp7_worker_loop_resume_object_regex
            "${_mp7_worker_loop_resume_source_name}.obj")
        list(FILTER MP7_GAME_OBJECTS EXCLUDE REGEX "${_mp7_worker_loop_resume_object_regex}$")
        add_library(mp7_worker_loop_resume OBJECT
            "${MP7_CONTEXT_WORKER_LOOP_RESUME_SOURCE}")
        target_include_directories(mp7_worker_loop_resume PRIVATE
            "${MP7_RECOMP_DIR}"
            "${gcrecomp_SOURCE_DIR}/include")
        set_property(TARGET mp7_worker_loop_resume PROPERTY CXX_SCAN_FOR_MODULES OFF)
        if(MSVC)
            target_compile_options(mp7_worker_loop_resume PRIVATE /W0 /bigobj)
        else()
            target_compile_options(mp7_worker_loop_resume PRIVATE
                -Wno-overflow -Wno-unused-variable -Wno-unused-but-set-variable)
        endif()
        list(APPEND MP7_GAME_OBJECTS $<TARGET_OBJECTS:mp7_worker_loop_resume>)
    endif()

    # Crash8's bootmp7Dll function has a local context-transfer continuation.
    # Replace its stale REL object with the patched generated source, unless a
    # diagnostic target already compiles that exact translation unit.
    get_filename_component(_mp7_bootmp7_rel_source_name
        "${MP7_CONTEXT_BOOTMP7_REL_RESUME_SOURCE}" NAME)
    set(_mp7_bootmp7_rel_source_already_built OFF)
    foreach(_mp7_existing_source IN ITEMS
        "${MP7_STARTUP_TRACE_SOURCE}"
        "${MP7_PARENT_TRACE_SOURCE}"
        "${MP7_RESOURCE_TRACE_SOURCE}"
        "${MP7_PARSER_TRACE_SOURCE}"
        "${MP7_PATH_LOOKUP_TRACE_SOURCE}"
        "${MP7_CONTEXT_TRANSFER_SOURCE}"
        "${MP7_CONTEXT_LOCAL_RESUME_SOURCE}"
        "${MP7_CONTEXT_WORKER_CALLER_RESUME_SOURCE}"
        "${MP7_CONTEXT_WORKER_WAIT_RESUME_SOURCE}"
        "${MP7_CONTEXT_WORKER_LOOP_RESUME_SOURCE}"
        ${MP7_EXTRA_TRACE_SOURCES})
        if(_mp7_existing_source)
            get_filename_component(_mp7_existing_source_name "${_mp7_existing_source}" NAME)
            if("${_mp7_existing_source_name}" STREQUAL "${_mp7_bootmp7_rel_source_name}")
                set(_mp7_bootmp7_rel_source_already_built ON)
            endif()
        endif()
    endforeach()
    if(NOT _mp7_bootmp7_rel_source_already_built)
        string(REPLACE "." "\\." _mp7_bootmp7_rel_object_regex
            "${_mp7_bootmp7_rel_source_name}.obj")
        list(FILTER MP7_GAME_OBJECTS EXCLUDE REGEX "${_mp7_bootmp7_rel_object_regex}$")
        add_library(mp7_bootmp7_rel_context_resume OBJECT
            "${MP7_CONTEXT_BOOTMP7_REL_RESUME_SOURCE}")
        target_include_directories(mp7_bootmp7_rel_context_resume PRIVATE
            "${MP7_RECOMP_DIR}"
            "${gcrecomp_SOURCE_DIR}/include")
        set_property(TARGET mp7_bootmp7_rel_context_resume PROPERTY CXX_SCAN_FOR_MODULES OFF)
        if(MSVC)
            target_compile_options(mp7_bootmp7_rel_context_resume PRIVATE /W0 /bigobj)
        else()
            target_compile_options(mp7_bootmp7_rel_context_resume PRIVATE
                -Wno-overflow -Wno-unused-variable -Wno-unused-but-set-variable)
        endif()
        list(APPEND MP7_GAME_OBJECTS $<TARGET_OBJECTS:mp7_bootmp7_rel_context_resume>)
    endif()

    # The synthetic 0xCC entry must be in the active REL registry as well.
    # Replace the stale prebuilt registration object with the patched source.
    get_filename_component(_mp7_bootmp7_rel_registry_name
        "${MP7_CONTEXT_BOOTMP7_REL_REGISTRY_SOURCE}" NAME)
    string(REPLACE "." "\\." _mp7_bootmp7_rel_registry_object_regex
        "${_mp7_bootmp7_rel_registry_name}.obj")
    list(FILTER MP7_GAME_OBJECTS EXCLUDE REGEX "${_mp7_bootmp7_rel_registry_object_regex}$")
    add_library(mp7_bootmp7_rel_resume_registry OBJECT
        "${MP7_CONTEXT_BOOTMP7_REL_REGISTRY_SOURCE}")
    target_include_directories(mp7_bootmp7_rel_resume_registry PRIVATE
        "${MP7_RECOMP_DIR}"
        "${gcrecomp_SOURCE_DIR}/include")
    set_property(TARGET mp7_bootmp7_rel_resume_registry PROPERTY CXX_SCAN_FOR_MODULES OFF)
    if(MSVC)
        target_compile_options(mp7_bootmp7_rel_resume_registry PRIVATE /W0 /bigobj)
    else()
        target_compile_options(mp7_bootmp7_rel_resume_registry PRIVATE
            -Wno-overflow -Wno-unused-variable -Wno-unused-but-set-variable)
    endif()
    list(APPEND MP7_GAME_OBJECTS $<TARGET_OBJECTS:mp7_bootmp7_rel_resume_registry>)

    # The generated registration table now includes synthetic entries for
    # saved mid-function PCs. Exclude the stale prebuilt registry and compile
    # the patched recomp_register.cpp so those entries are present at runtime.
    list(FILTER MP7_GAME_OBJECTS EXCLUDE REGEX "recomp_register\\.cpp\\.obj$")
    add_library(mp7_context_resume_registry OBJECT "${MP7_RECOMP_DIR}/recomp_register.cpp")
    target_include_directories(mp7_context_resume_registry PRIVATE
        "${MP7_RECOMP_DIR}"
        "${gcrecomp_SOURCE_DIR}/include")
    set_property(TARGET mp7_context_resume_registry PROPERTY CXX_SCAN_FOR_MODULES OFF)
    if(MSVC)
        target_compile_options(mp7_context_resume_registry PRIVATE /W0 /bigobj)
    else()
        target_compile_options(mp7_context_resume_registry PRIVATE
            -Wno-overflow -Wno-unused-variable -Wno-unused-but-set-variable)
    endif()
    list(APPEND MP7_GAME_OBJECTS $<TARGET_OBJECTS:mp7_context_resume_registry>)
else()
    add_library(mp7_recompiled_game OBJECT ${MP7_SELECTED_GAME_SOURCES})
    target_include_directories(mp7_recompiled_game PRIVATE
        "${MP7_RECOMP_DIR}"
        "${gcrecomp_SOURCE_DIR}/include")

    # This project uses ordinary C++20 translation units, not named C++ modules.
    set_property(TARGET mp7_recompiled_game PROPERTY CXX_SCAN_FOR_MODULES OFF)

    # Compile-only matrix jobs need the public runtime headers but do not need
    # to build/link the runtime libraries on every worker. The final executable
    # link job builds and links those libraries once.
    if(NOT MP7_BUILD_GROUP)
        target_link_libraries(mp7_recompiled_game PRIVATE
            gcrecomp_runtime
            gcrecomp_gx
            gcrecomp_audio)
    endif()

    if(MSVC)
        target_compile_options(mp7_recompiled_game PRIVATE /W0 /bigobj)
    else()
        target_compile_options(mp7_recompiled_game PRIVATE
            -Wno-overflow -Wno-unused-variable -Wno-unused-but-set-variable)
    endif()
    set(MP7_GAME_OBJECTS $<TARGET_OBJECTS:mp7_recompiled_game>)
endif()

# Compile-only matrix jobs stop after mp7_recompiled_game. Link mode has an
# empty MP7_BUILD_GROUP and combines all downloaded objects into CruiseNavigator.
if(NOT MP7_BUILD_GROUP)
    add_executable(CruiseNavigator WIN32
        src/mp7_main.cpp
        src/mp7_disc.cpp
        src/mp7_launcher.cpp
        ${MP7_GAME_OBJECTS})

    set_property(TARGET CruiseNavigator PROPERTY CXX_SCAN_FOR_MODULES OFF)

    target_include_directories(CruiseNavigator PRIVATE
        "${CMAKE_CURRENT_SOURCE_DIR}/src"
        "${MP7_RECOMP_DIR}"
        "${MP7_SDL2_INCLUDE_DIR}")

    target_link_libraries(CruiseNavigator PRIVATE
        gcrecomp_runtime
        gcrecomp_gx
        gcrecomp_gp
        gcrecomp_audio
        comdlg32
        shell32
        ole32)

    set_target_properties(CruiseNavigator PROPERTIES
        OUTPUT_NAME "CruiseNavigator"
        WIN32_EXECUTABLE TRUE)

    add_custom_command(TARGET CruiseNavigator POST_BUILD
        COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${MP7_SDL2_RUNTIME_DLL}"
            "$<TARGET_FILE_DIR:CruiseNavigator>"
        COMMENT "Copying SDL2 runtime DLL beside CruiseNavigator"
        VERBATIM)
endif()
