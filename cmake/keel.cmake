# keel_add_plugin(<name>
#     SOURCES <files...>
#     [INCLUDE <dirs...>]      headers other plugins may include: this plugin's contract
#     [PLUGINS <plugins...>]   plugins whose INCLUDE dirs this one sees
#     [LINK <libraries...>])   anything else to link: Vulkan::Vulkan, Threads::Threads, ...
#
# Makes two targets:
#   <name>           the plugin: a MODULE library, loaded by the host, never linked by anyone
#   <name>_headers   an INTERFACE target with its INCLUDE dirs and keel::keel
#
# Plugins only see each other's headers: calls between them go through keel, so a plugin
# never links another (it would load it outside keel and stop it from reloading). CMake
# refuses to link a MODULE library, so `target_link_libraries(hud PRIVATE counter)` is an
# error; `hud` uses `PLUGINS counter`, which links `counter_headers`.
#
# C sources build as C11, C++ as C++20 without exceptions, every symbol hidden but the two
# keel exports. On MSVC the conforming preprocessor is on: keel.h and keel.hpp need it.
# Both targets are ordinary CMake targets: target_link_libraries, target_compile_definitions
# and the rest work on them as usual.
function(keel_add_plugin name)
    cmake_parse_arguments(PARSE_ARGV 1 KEEL "" "" "SOURCES;INCLUDE;PLUGINS;LINK")
    if(NOT KEEL_SOURCES)
        message(FATAL_ERROR "keel_add_plugin(${name}): no SOURCES")
    endif()
    if(KEEL_UNPARSED_ARGUMENTS)
        message(FATAL_ERROR "keel_add_plugin(${name}): unknown arguments ${KEEL_UNPARSED_ARGUMENTS}")
    endif()

    add_library(${name}_headers INTERFACE)
    target_link_libraries(${name}_headers INTERFACE keel::keel)
    foreach(dir IN LISTS KEEL_INCLUDE)
        cmake_path(ABSOLUTE_PATH dir BASE_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR} NORMALIZE OUTPUT_VARIABLE dir)
        target_include_directories(${name}_headers INTERFACE $<BUILD_INTERFACE:${dir}>)
    endforeach()

    add_library(${name} MODULE ${KEEL_SOURCES})
    target_link_libraries(${name} PRIVATE ${name}_headers ${KEEL_LINK})
    foreach(plugin IN LISTS KEEL_PLUGINS)
        target_link_libraries(${name} PRIVATE ${plugin}_headers)
    endforeach()

    set_target_properties(${name} PROPERTIES
        # the host looks for the platform's shared library suffix (.so, .dll, .dylib)
        SUFFIX ${CMAKE_SHARED_LIBRARY_SUFFIX}
        C_STANDARD 11
        C_STANDARD_REQUIRED ON
        C_EXTENSIONS ON
        CXX_STANDARD 20
        CXX_STANDARD_REQUIRED ON
        C_VISIBILITY_PRESET hidden
        CXX_VISIBILITY_PRESET hidden
        VISIBILITY_INLINES_HIDDEN ON)
    target_compile_options(${name} PRIVATE
        $<$<COMPILE_LANG_AND_ID:CXX,GNU,Clang,AppleClang>:-fno-exceptions>
        $<$<COMPILE_LANG_AND_ID:CXX,MSVC>:/EHs-c- /Zc:preprocessor>
        $<$<COMPILE_LANG_AND_ID:C,MSVC>:/Zc:preprocessor>)
endfunction()
