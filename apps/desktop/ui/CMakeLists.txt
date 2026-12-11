find_package(Qt6 REQUIRED COMPONENTS Widgets Network OpenGL OpenGLWidgets Svg LinguistTools)

set(CMAKE_AUTOMOC ON)
set(CMAKE_AUTORCC ON)

add_executable(nyadesk-ui WIN32
    src/main.cpp
    src/appstyle.cpp
    src/androidnavrail.cpp
    src/androidnavrail.h
    src/approvalpopup.cpp
    src/approvalpopup.h
    src/audiooutput.cpp
    src/audiooutput.h
    src/controlcenter.cpp
    src/controlcenter.h
    src/debuglog.cpp
    src/debuglog.h
    src/framelessdialog.cpp
    src/framelessdialog.h
    src/framelesswindow.cpp
    src/framelesswindow.h
    src/icons.cpp
    src/icons.h
    src/appstyle.h
    src/mainwindow.cpp
    src/mainwindow_ipc.cpp
    src/mainwindow_session.cpp
    src/mainwindow.h
    src/mediareader.cpp
    src/mediareader.h
    src/ipcwire.h
    src/localipc.cpp
    src/localipc.h
    src/netclient.cpp
    src/netclient.h
    src/assistpage.cpp
    src/favoritespage.cpp
    src/devicestore.cpp
    src/pagewidgets.cpp
    src/settingspage.cpp
    src/settings_general.cpp
    src/settings_network.cpp
    src/settings_security.cpp
    src/preferences.cpp
    src/preferences.h
    src/processmanager.cpp
    src/processmanager.h
    src/pages.h
    src/remoteview.cpp
    src/remoteview_decode.cpp
    src/remoteview_input.cpp
    src/remoteview_render.cpp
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

if (BUILD_TESTING)
    find_package(Qt6 REQUIRED COMPONENTS Test)
    add_executable(nyadesk-screenshot-path-test
        tests/screenshot_path_test.cpp
        src/screenshot_path.h
    )
    target_include_directories(nyadesk-screenshot-path-test PRIVATE src)
    target_link_libraries(nyadesk-screenshot-path-test PRIVATE Qt6::Gui Qt6::Test)
    add_test(NAME screenshot-path-concurrent-allocation
        COMMAND nyadesk-screenshot-path-test)
    set_tests_properties(screenshot-path-concurrent-allocation PROPERTIES
        ENVIRONMENT_MODIFICATION "PATH=path_list_prepend:$<TARGET_FILE_DIR:Qt6::Core>")
endif()

if (WIN32)
    # remoteview.cpp calls wglGetProcAddress directly for the WGL_NV_DX_interop2
    # zero-copy path, so the system OpenGL import library has to be linked
    # explicitly (Qt6::OpenGL does not guarantee it on every Qt build).
    # dbghelp writes the crash minidump from the unhandled-exception filter.
    # gdi32 provides GetPixel for the frameless window's edge diagnostics.
    # winmm backs AudioOutput's waveOut playback (Qt has no Multimedia module).
    target_link_libraries(nyadesk-ui PRIVATE opengl32 dwmapi dbghelp gdi32 winmm "${NYADESK_CORE_IMPLIB}")
    add_custom_command(TARGET nyadesk-ui POST_BUILD
        COMMAND ${CMAKE_COMMAND} -E copy_if_different
            "${NYADESK_CORE_LIBRARY}"
            "$<TARGET_FILE_DIR:nyadesk-ui>"
        COMMENT "Copying nyadesk_core.dll next to nyadesk-ui"
        VERBATIM
    )
elseif (APPLE)
    target_link_libraries(nyadesk-ui PRIVATE "${NYADESK_CORE_LIBRARY}")
    set_target_properties(nyadesk-ui PROPERTIES BUILD_RPATH "${NYADESK_CORE_OUT}")
else()
    # Rust's ELF cdylib may have no SONAME. Link by name, otherwise the
    # absolute build path would be embedded as DT_NEEDED instead of an rpath.
    target_link_directories(nyadesk-ui PRIVATE "${NYADESK_CORE_OUT}")
    target_link_libraries(nyadesk-ui PRIVATE -lnyadesk_core)
    set_property(TARGET nyadesk-ui APPEND PROPERTY LINK_DEPENDS "${NYADESK_CORE_LIBRARY}")
    set_target_properties(nyadesk-ui PROPERTIES BUILD_RPATH "${NYADESK_CORE_OUT}")
endif()

add_custom_command(TARGET nyadesk-ui POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_directory
        "${CMAKE_CURRENT_SOURCE_DIR}/assets/fonts"
        "$<TARGET_FILE_DIR:nyadesk-ui>/fonts"
    COMMENT "Copying the bundled font next to nyadesk-ui"
    VERBATIM
)

qt_add_translations(nyadesk-ui
    TS_FILES i18n/nyadesk_en.ts i18n/nyadesk_ja.ts i18n/nyadesk_zh_TW.ts
    LUPDATE_OPTIONS -no-obsolete -locations none
    RESOURCE_PREFIX /i18n
)
# Bundle Qt's standard dialog/button strings next to the application catalogs.
get_target_property(qt_qmake Qt6::qmake IMPORTED_LOCATION)
if (qt_qmake)
    execute_process(COMMAND "${qt_qmake}" -query QT_INSTALL_TRANSLATIONS
                    OUTPUT_VARIABLE qt_translations OUTPUT_STRIP_TRAILING_WHITESPACE)
endif()
set(qt_dialog_catalogs)
foreach(lang zh_CN zh_TW ja)
    if (EXISTS "${qt_translations}/qtbase_${lang}.qm")
        list(APPEND qt_dialog_catalogs "${qt_translations}/qtbase_${lang}.qm")
    endif()
endforeach()
if (qt_dialog_catalogs)
    qt_add_resources(nyadesk-ui qt_dialog_translations PREFIX /i18n
                     BASE "${qt_translations}" FILES ${qt_dialog_catalogs})
endif()

set(NYADESK_NET_EXECUTABLE "" CACHE FILEPATH "Native nyadesk-net used for the Unix IPC smoke test")
if (UNIX AND BUILD_TESTING AND NYADESK_NET_EXECUTABLE)
    add_executable(nyadesk-ipc-smoke tests/desktop_ipc_smoke.cpp src/localipc.cpp)
    target_include_directories(nyadesk-ipc-smoke PRIVATE src)
    target_link_libraries(nyadesk-ipc-smoke PRIVATE Qt6::Network)
    add_test(NAME desktop-unix-ipc
        COMMAND nyadesk-ipc-smoke "${NYADESK_NET_EXECUTABLE}" "${PROJECT_VERSION}")
    set_tests_properties(desktop-unix-ipc PROPERTIES TIMEOUT 30)
endif()
