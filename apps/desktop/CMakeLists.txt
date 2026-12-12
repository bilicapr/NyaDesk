cmake_minimum_required(VERSION 3.24)

project(NyaDesk VERSION 0.2.81 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

# Keep the existing Windows packaging layout. Unix builds have separate Cargo
# output so that a checkout can also be built from WSL or to multiple build dirs.
find_program(CARGO_EXECUTABLE cargo REQUIRED)
if (WIN32)
    set(NYADESK_CARGO_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../core/target")
else()
    set(NYADESK_CARGO_DIR "${CMAKE_CURRENT_BINARY_DIR}/cargo")
endif()
set(NYADESK_CORE_OUT "${NYADESK_CARGO_DIR}/$<IF:$<CONFIG:Debug>,debug,release>")
set(NYADESK_CARGO_PROFILE "$<IF:$<CONFIG:Debug>,dev,release>")
set(NYADESK_CORE_NAME "${CMAKE_SHARED_LIBRARY_PREFIX}nyadesk_core${CMAKE_SHARED_LIBRARY_SUFFIX}")
set(NYADESK_CORE_LIBRARY "${NYADESK_CORE_OUT}/${NYADESK_CORE_NAME}")
set(NYADESK_CARGO_COMMAND build)
set(NYADESK_CARGO_LINK_ARGS)
set(NYADESK_CORE_BYPRODUCTS "${NYADESK_CORE_LIBRARY}")
if (WIN32)
    # Keep using the MSVC import library emitted by rustc.
    set(NYADESK_CORE_IMPLIB "${NYADESK_CORE_LIBRARY}.lib")
    list(APPEND NYADESK_CORE_BYPRODUCTS "${NYADESK_CORE_IMPLIB}")
elseif (APPLE)
    # Cargo's dylib must be located via an rpath, not a build-time path to deps/.
    set(NYADESK_CARGO_COMMAND rustc --lib)
    set(NYADESK_CARGO_LINK_ARGS -- "-C" "link-arg=-Wl,-install_name,@rpath/${NYADESK_CORE_NAME}")
endif()

add_custom_target(nyadesk_core ALL
    COMMAND "${CARGO_EXECUTABLE}" ${NYADESK_CARGO_COMMAND} --locked -p nyadesk-core
        --target-dir "${NYADESK_CARGO_DIR}" --profile "${NYADESK_CARGO_PROFILE}"
        ${NYADESK_CARGO_LINK_ARGS}
    BYPRODUCTS ${NYADESK_CORE_BYPRODUCTS}
    WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/../core"
    COMMENT "Building nyadesk-core"
    VERBATIM
)

include(CTest)
add_subdirectory(ui)

if (CMAKE_SYSTEM_NAME STREQUAL "Linux")
    option(NYADESK_PACKAGE_DEB "Configure Debian package generation" OFF)
    if (NYADESK_PACKAGE_DEB)
        include(scripts/installer/deb/package.cmake)
    endif()
endif()
