cmake_minimum_required(VERSION 3.22.1)
project(nyadesk_jni LANGUAGES C)

add_library(nyadesk_jni SHARED
    nyadesk_jni.c
)

target_include_directories(nyadesk_jni PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
)

target_compile_options(nyadesk_jni PRIVATE
    -Wall
    -Wextra
    -Wno-unused-parameter
    -O2
)

# Android 15+ 16 KB page-size ELF alignment compliance
target_link_options(nyadesk_jni PRIVATE
    "-Wl,-z,max-page-size=16384"
)

find_library(log-lib log)

set(NYADESK_GO_SO "${CMAKE_CURRENT_SOURCE_DIR}/../jniLibs/${ANDROID_ABI}/libnyadesk_net.so")
if(EXISTS "${NYADESK_GO_SO}")
    message(STATUS "NyaDesk JNI: linking directly against ${NYADESK_GO_SO}")
    add_library(nyadesk_net SHARED IMPORTED)
    set_target_properties(nyadesk_net PROPERTIES
        IMPORTED_LOCATION "${NYADESK_GO_SO}"
    )
    target_compile_definitions(nyadesk_jni PRIVATE NYADESK_LINKED_GO_NET=1)
    target_link_libraries(nyadesk_jni PRIVATE nyadesk_net ${log-lib} dl)
else()
    message(WARNING "NyaDesk JNI: ${NYADESK_GO_SO} not found; building with dlopen fallback. Run scripts/build-go-net.ps1 (or .sh) to build Go native libs.")
    target_compile_definitions(nyadesk_jni PRIVATE NYADESK_LINKED_GO_NET=0)
    target_link_libraries(nyadesk_jni PRIVATE ${log-lib} dl)
endif()
