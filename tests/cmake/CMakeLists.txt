# keel_add_plugin itself: a plugin seeing another's headers, linking an outside library, and
# CMake refusing to link a plugin into another (-DKEEL_LINK_A_PLUGIN=ON must fail to configure)
cmake_minimum_required(VERSION 3.21)
project(keel_cmake_tests LANGUAGES C CXX)

set(KEEL_EXAMPLES OFF)
add_subdirectory(../.. keel)
find_package(Threads REQUIRED)

keel_add_plugin(cpp_counter SOURCES ../fixtures/cpp/counter.cpp INCLUDE ../fixtures/cpp)
keel_add_plugin(cpp_hud SOURCES ../fixtures/cpp/hud.cpp PLUGINS cpp_counter LINK Threads::Threads)

option(KEEL_LINK_A_PLUGIN "Link cpp_counter into cpp_hud, which must be refused" OFF)
if(KEEL_LINK_A_PLUGIN)
    target_link_libraries(cpp_hud PRIVATE cpp_counter)
endif()
