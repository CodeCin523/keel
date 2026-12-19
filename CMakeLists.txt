cmake_minimum_required(VERSION 3.21)
project(keel VERSION 0.0.1 LANGUAGES NONE)

# keel for C and C++ plugins: the headers as keel::keel, and keel_add_plugin().
# The host is Zig and is built with `zig build`; nothing here builds it.
#   add_subdirectory(keel)  or  find_package(keel)  then
#   keel_add_plugin(counter SOURCES counter.cpp)

include(CMakePackageConfigHelpers)
include(cmake/keel.cmake)

option(KEEL_EXAMPLES "Build the C and C++ example plugins" ${PROJECT_IS_TOP_LEVEL})


# ################################################################################ #
# # HEADERS                                                                      # #
# ################################################################################ #

add_library(keel INTERFACE)
add_library(keel::keel ALIAS keel)
target_include_directories(keel INTERFACE
    $<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/include>
    $<INSTALL_INTERFACE:include>)


# ################################################################################ #
# # INSTALL                                                                      # #
# ################################################################################ #

# headers and cmake files only, nothing compiled: the package doesn't depend on the architecture
install(DIRECTORY include/ DESTINATION include)
install(TARGETS keel EXPORT keelTargets)
install(EXPORT keelTargets NAMESPACE keel:: DESTINATION share/cmake/keel)
configure_package_config_file(cmake/keelConfig.cmake.in ${CMAKE_CURRENT_BINARY_DIR}/keelConfig.cmake
    INSTALL_DESTINATION share/cmake/keel)
write_basic_package_version_file(${CMAKE_CURRENT_BINARY_DIR}/keelConfigVersion.cmake COMPATIBILITY SameMinorVersion ARCH_INDEPENDENT)
install(FILES
    ${CMAKE_CURRENT_BINARY_DIR}/keelConfig.cmake
    ${CMAKE_CURRENT_BINARY_DIR}/keelConfigVersion.cmake
    cmake/keel.cmake
    DESTINATION share/cmake/keel)


# ################################################################################ #
# # EXAMPLES                                                                     # #
# ################################################################################ #

if(KEEL_EXAMPLES)
    add_subdirectory(examples)
endif()
