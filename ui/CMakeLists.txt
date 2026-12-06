find_package(Qt6 REQUIRED COMPONENTS Widgets Network)

set(CMAKE_AUTOMOC ON)
set(CMAKE_AUTORCC ON)

add_executable(nyadesk-ui WIN32
    src/main.cpp
    src/appstyle.cpp
    src/framelesswindow.cpp
    src/framelesswindow.h
    src/appstyle.h
    src/mainwindow.cpp
    src/mainwindow.h
    src/netclient.cpp
    src/netclient.h
    src/pages.cpp
    src/processmanager.cpp
    src/processmanager.h
    src/pages.h
    src/remoteview.cpp
    src/remoteview.h
    src/remoteviewwindow.cpp
    src/remoteviewwindow.h
    src/switchbutton.cpp
    src/switchbutton.h
    resources.qrc
)

if (WIN32)
    target_sources(nyadesk-ui PRIVATE app.rc)
    # FFmpeg runtime (D3D11VA decoder); staged next to the executable.
    if (DEFINED ENV{FFMPEG_DIR})
        foreach(_ff_dll avcodec-63.dll avutil-61.dll swresample-7.dll swscale-10.dll)
            if (EXISTS "$ENV{FFMPEG_DIR}/bin/${_ff_dll}")
                add_custom_command(TARGET nyadesk-ui POST_BUILD
                    COMMAND ${CMAKE_COMMAND} -E copy_if_different
                        "$ENV{FFMPEG_DIR}/bin/${_ff_dll}"
                        "$<TARGET_FILE_DIR:nyadesk-ui>"
                    VERBATIM)
            endif()
        endforeach()
    endif()
endif()

# Ship the control UI as nyadesk.exe; the CMake target keeps its old name.
set_target_properties(nyadesk-ui PROPERTIES OUTPUT_NAME nyadesk)

target_include_directories(nyadesk-ui PRIVATE include)
target_link_libraries(nyadesk-ui PRIVATE Qt6::Widgets Qt6::Network)

add_dependencies(nyadesk-ui nyadesk_core)

if (WIN32)
    target_link_libraries(nyadesk-ui PRIVATE "${NYADESK_CORE_IMPLIB}")
    add_custom_command(TARGET nyadesk-ui POST_BUILD
        COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${NYADESK_CORE_DLL}"
            "$<TARGET_FILE_DIR:nyadesk-ui>"
        COMMENT "Copying nyadesk_core.dll next to nyadesk-ui"
        VERBATIM
    )
else()
    target_link_libraries(nyadesk-ui PRIVATE "${NYADESK_CORE_SO}")
    set_target_properties(nyadesk-ui PROPERTIES
        BUILD_RPATH "${NYADESK_CARGO_DIR}/debug"
    )
endif()
