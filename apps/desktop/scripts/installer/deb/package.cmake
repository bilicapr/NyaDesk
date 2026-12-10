if (NOT NYADESK_NET_EXECUTABLE)
    message(FATAL_ERROR "Set NYADESK_NET_EXECUTABLE or use scripts/dist-linux.sh")
endif()

# Keep the private core, fonts and helpers relative to the actual UI executable.
set_target_properties(nyadesk-ui PROPERTIES INSTALL_RPATH "$ORIGIN")
install(TARGETS nyadesk-ui RUNTIME DESTINATION lib/nyadesk)
install(FILES "${NYADESK_CORE_LIBRARY}" DESTINATION lib/nyadesk)
install(PROGRAMS "${NYADESK_NET_EXECUTABLE}" "${NYADESK_CARGO_DIR}/release/nyadesk-host"
    DESTINATION lib/nyadesk/bin)
install(DIRECTORY ui/assets/fonts DESTINATION lib/nyadesk)
install(CODE [[
    file(MAKE_DIRECTORY "$ENV{DESTDIR}${CMAKE_INSTALL_PREFIX}/bin")
    file(CREATE_LINK "../lib/nyadesk/nyadesk"
        "$ENV{DESTDIR}${CMAKE_INSTALL_PREFIX}/bin/nyadesk" SYMBOLIC)
]])
install(FILES "${CMAKE_CURRENT_LIST_DIR}/nyadesk.desktop" DESTINATION share/applications)
install(FILES ui/assets/nyadesk.png DESTINATION share/icons/hicolor/512x512/apps)
install(FILES "${CMAKE_CURRENT_SOURCE_DIR}/../../LICENSE" DESTINATION share/doc/nyadesk RENAME copyright)

set(CPACK_GENERATOR DEB)
set(CPACK_PACKAGE_NAME nyadesk)
set(CPACK_PACKAGE_CONTACT "NyaDesk <mc2726944878@gmail.com>")
set(CPACK_PACKAGE_HOMEPAGE_URL "https://github.com/bilicapr/NyaDesk")
set(CPACK_PACKAGE_DESCRIPTION_SUMMARY "Remote desktop and remote assistance client")
set(CPACK_PACKAGING_INSTALL_PREFIX /usr)
set(CPACK_DEBIAN_FILE_NAME DEB-DEFAULT)
set(CPACK_DEBIAN_PACKAGE_SECTION net)
set(CPACK_DEBIAN_PACKAGE_SHLIBDEPS ON)
# Platform plugins and desktop portal services are loaded at runtime.
set(CPACK_DEBIAN_PACKAGE_DEPENDS "qt6-qpa-plugins, qt6-wayland")
set(CPACK_DEBIAN_PACKAGE_RECOMMENDS "pipewire, xdg-desktop-portal")
include(CPack)
