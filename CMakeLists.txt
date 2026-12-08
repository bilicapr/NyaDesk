cmake_minimum_required(VERSION 3.24)

project(NyaDesk VERSION 0.2.53 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

# Cargo output: [profile.dev] uses opt-level=2 for real-time codec performance,
# and Release builds use full cargo --release with LTO.
set(NYADESK_CARGO_DIR "${CMAKE_CURRENT_SOURCE_DIR}/target")
set(NYADESK_CARGO_PROFILE $<IF:$<CONFIG:Debug>,debug,release>)
set(NYADESK_CARGO_PROFILE_NAME $<IF:$<CONFIG:Debug>,dev,release>)
set(NYADESK_CORE_DLL "${NYADESK_CARGO_DIR}/${NYADESK_CARGO_PROFILE}/nyadesk_core.dll")
set(NYADESK_CORE_IMPLIB "${NYADESK_CARGO_DIR}/${NYADESK_CARGO_PROFILE}/nyadesk_core.dll.lib")
set(NYADESK_CORE_SO "${NYADESK_CARGO_DIR}/${NYADESK_CARGO_PROFILE}/libnyadesk_core.so")

add_custom_target(nyadesk_core ALL
    COMMAND cargo build -p nyadesk-core --profile ${NYADESK_CARGO_PROFILE_NAME}
    WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
    COMMENT "Building nyadesk-core"
    VERBATIM
)

add_subdirectory(ui)
