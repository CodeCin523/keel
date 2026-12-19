# The C and C++ plugins of the example scene, built through keel_add_plugin. The Zig plugins
# (clock, game) and the app come from `zig build plugins` / `zig build run-example`.
enable_language(C)
enable_language(CXX)

# counter.hpp is the counter's contract: a C++ plugin calling it would say `PLUGINS counter`
keel_add_plugin(counter SOURCES cpp/counter/counter.cpp INCLUDE cpp/counter)
keel_add_plugin(logger SOURCES c/logger/logger.c)
keel_add_plugin(abi_logger SOURCES abi/logger/logger.c)

foreach(plugin counter logger abi_logger)
    if(NOT MSVC)
        target_compile_options(${plugin} PRIVATE -Wall -Wextra -Werror)
    endif()
endforeach()
