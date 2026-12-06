cmake_minimum_required(VERSION 3.24)

project(NyaDesk VERSION 0.1.0 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

# Cargo output is shared by all configurations for now; M0 builds debug only.
set(NYADESK_CARGO_DIR "${CMAKE_CURRENT_SOURCE_DIR}/target")
set(NYADESK_CORE_DLL "${NYADESK_CARGO_DIR}/debug/nyadesk_core.dll")
set(NYADESK_CORE_IMPLIB "${NYADESK_CARGO_DIR}/debug/nyadesk_core.dll.lib")
set(NYADESK_CORE_SO "${NYADESK_CARGO_DIR}/debug/libnyadesk_core.so")

add_custom_target(nyadesk_core ALL
    COMMAND cargo build -p nyadesk-core
    WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
    BYPRODUCTS "${NYADESK_CORE_DLL}" "${NYADESK_CORE_IMPLIB}" "${NYADESK_CORE_SO}"
    COMMENT "Building nyadesk-core (cargo debug)"
    VERBATIM
)

add_subdirectory(ui)
