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

include(FetchContent)

# Fetch the runtime/toolkit used to generate this project's recompiled C++.
# Pin the revision so a future upstream API change cannot silently break MP7.
set(GCRECOMP_BUILD_TOOLS OFF CACHE BOOL "" FORCE)
set(GCRECOMP_BUILD_RUNTIME ON CACHE BOOL "" FORCE)
set(GCRECOMP_BUILD_EXAMPLE OFF CACHE BOOL "" FORCE)
set(GCRECOMP_FETCH_SDL3 OFF CACHE BOOL "" FORCE)
set(GCRECOMP_OVERLAY OFF CACHE BOOL "" FORCE)
set(GCRECOMP_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(BUILD_TESTING OFF CACHE BOOL "" FORCE)
FetchContent_Declare(gcrecomp
    GIT_REPOSITORY https://github.com/To-Recomp/gcrecomp.git
    GIT_TAG 4da822cee8bfb590723823cba312ceb418346308)
FetchContent_MakeAvailable(gcrecomp)

# Use the official prebuilt SDL2 Visual C development package. Building SDL2
# from source in every CI run added an unnecessary final archive-link step.
# The package supplies the x64 import library, CMake config, and runtime DLL.
if(NOT SDL2_DIR)
    message(FATAL_ERROR
        "SDL2 was not found. Download SDL2-devel-2.32.10-VC.zip, extract it, "
        "and pass -DSDL2_DIR=<SDL2-2.32.10>/cmake.")
endif()
find_package(SDL2 REQUIRED CONFIG COMPONENTS SDL2 SDL2main)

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
# Diagnostic build variant: disable optimization only for generated translation
# units larger than 8 MiB. This tests whether MSVC's /O2 optimizer is the
# bottleneck on exceptionally large DOL/REL sources. Benchmark runtime before
# considering this as the final performance configuration.
foreach(generated_source IN LISTS MP7_DOL_SOURCES MP7_REL_SOURCES)
    file(SIZE "${generated_source}" generated_source_bytes)
    if(generated_source_bytes GREATER 8000000)
        if(MSVC)
            set_property(SOURCE "${generated_source}" APPEND PROPERTY COMPILE_OPTIONS "/Od")
        else()
            set_property(SOURCE "${generated_source}" APPEND PROPERTY COMPILE_OPTIONS "-O0")
        endif()
        message(STATUS
            "Diagnostic compile mode: optimizations disabled for ${generated_source} "
            "(${generated_source_bytes} bytes)")
    endif()
endforeach()

# Use an OBJECT library rather than a static archive. Each rel_*_register.cpp
# contains a static registration initializer; putting all object files directly
# into CruiseNavigator ensures the linker cannot discard those initializers.
add_library(mp7_recompiled_game OBJECT
    ${MP7_DOL_SOURCES}
    ${MP7_REL_SOURCES}
    "${MP7_RECOMP_DIR}/recomp_register.cpp")
target_include_directories(mp7_recompiled_game PRIVATE "${MP7_RECOMP_DIR}")

# This project uses ordinary C++20 translation units, not named C++ modules.
# CMake 3.28+ otherwise scans every source under CMP0155=NEW, adding an
# unnecessary module-dependency scan step for each generated file.
set_property(TARGET mp7_recompiled_game PROPERTY CXX_SCAN_FOR_MODULES OFF)

target_link_libraries(mp7_recompiled_game PRIVATE
    gcrecomp_runtime
    gcrecomp_gx
    gcrecomp_audio
    gcrecomp_input)

if(MSVC)
    target_compile_options(mp7_recompiled_game PRIVATE /W0 /bigobj)
else()
    target_compile_options(mp7_recompiled_game PRIVATE
        -Wno-overflow -Wno-unused-variable -Wno-unused-but-set-variable)
endif()

add_executable(CruiseNavigator WIN32
    src/mp7_main.cpp
    src/mp7_disc.cpp
    src/mp7_launcher.cpp
    $<TARGET_OBJECTS:mp7_recompiled_game>)

# The native launcher sources also do not use C++20 modules.
set_property(TARGET CruiseNavigator PROPERTY CXX_SCAN_FOR_MODULES OFF)

target_include_directories(CruiseNavigator PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
    "${MP7_RECOMP_DIR}")

target_link_libraries(CruiseNavigator PRIVATE
    gcrecomp_runtime
    gcrecomp_gx
    gcrecomp_audio
    gcrecomp_input
    SDL2::SDL2main
    SDL2::SDL2
    comdlg32
    shell32
    ole32)

set_target_properties(CruiseNavigator PROPERTIES
    OUTPUT_NAME "CruiseNavigator"
    WIN32_EXECUTABLE TRUE)

# Keep the shared SDL2 runtime beside the executable for local runs and CI.
add_custom_command(TARGET CruiseNavigator POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
        "$<TARGET_FILE:SDL2::SDL2>"
        "$<TARGET_FILE_DIR:CruiseNavigator>"
    COMMENT "Copying SDL2 runtime DLL beside CruiseNavigator"
    VERBATIM)
