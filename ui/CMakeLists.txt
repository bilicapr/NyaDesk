find_package(Qt6 REQUIRED COMPONENTS Widgets Network OpenGL OpenGLWidgets Svg)

set(CMAKE_AUTOMOC ON)
set(CMAKE_AUTORCC ON)

add_executable(nyadesk-ui WIN32
    src/main.cpp
    src/appstyle.cpp
    src/approvalpopup.cpp
    src/approvalpopup.h
    src/controlcenter.cpp
    src/controlcenter.h
    src/debuglog.cpp
    src/debuglog.h
    src/framelesswindow.cpp
    src/framelesswindow.h
    src/icons.cpp
    src/icons.h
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

target_compile_definitions(nyadesk-ui PRIVATE NYADESK_VERSION="${PROJECT_VERSION}")
target_include_directories(nyadesk-ui PRIVATE include)
target_link_libraries(nyadesk-ui PRIVATE Qt6::Widgets Qt6::Network Qt6::OpenGL Qt6::OpenGLWidgets Qt6::Svg)

add_dependencies(nyadesk-ui nyadesk_core)

if (WIN32)
    # remoteview.cpp calls wglGetProcAddress directly for the WGL_NV_DX_interop2
    # zero-copy path, so the system OpenGL import library has to be linked
    # explicitly (Qt6::OpenGL does not guarantee it on every Qt build).
    # dbghelp writes the crash minidump from the unhandled-exception filter.
    # gdi32 provides GetPixel for the frameless window's edge diagnostics.
    target_link_libraries(nyadesk-ui PRIVATE opengl32 dwmapi dbghelp gdi32 "${NYADESK_CORE_IMPLIB}")
    add_custom_command(TARGET nyadesk-ui POST_BUILD
        COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${NYADESK_CORE_DLL}"
            "$<TARGET_FILE_DIR:nyadesk-ui>"
        COMMAND ${CMAKE_COMMAND} -E remove_directory
            "$<TARGET_FILE_DIR:nyadesk-ui>/fonts"
        COMMAND ${CMAKE_COMMAND} -E copy_directory
            "${CMAKE_CURRENT_SOURCE_DIR}/assets/fonts"
            "$<TARGET_FILE_DIR:nyadesk-ui>/fonts"
        COMMENT "Copying nyadesk_core.dll and HarmonyOS Sans SC font next to nyadesk-ui"
        VERBATIM
    )
else()
    target_link_libraries(nyadesk-ui PRIVATE "${NYADESK_CORE_SO}")
    set_target_properties(nyadesk-ui PROPERTIES
        BUILD_RPATH "${NYADESK_CARGO_DIR}/debug"
    )
endif()
