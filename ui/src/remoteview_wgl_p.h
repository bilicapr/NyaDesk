#pragma once

#include "remoteview.h"

#ifdef Q_OS_WIN
#include <windows.h>

// Complete type needed by the widget lifecycle and the WGL renderer.
struct RemoteView::WglDxFns {
    using PfnOpenDevice = HANDLE(WINAPI *)(void *dxDevice);
    using PfnCloseDevice = BOOL(WINAPI *)(HANDLE hDevice);
    using PfnRegisterObject = HANDLE(WINAPI *)(HANDLE hDevice, void *dxObject, GLuint name,
                                               GLenum type, GLenum access);
    using PfnUnregisterObject = BOOL(WINAPI *)(HANDLE hDevice, HANDLE hObject);
    using PfnLockObjects = BOOL(WINAPI *)(HANDLE hDevice, GLint count, HANDLE *hObjects);
    using PfnUnlockObjects = BOOL(WINAPI *)(HANDLE hDevice, GLint count, HANDLE *hObjects);
    using PfnSwapInterval = BOOL(WINAPI *)(int interval);

    PfnOpenDevice openDevice = nullptr;
    PfnCloseDevice closeDevice = nullptr;
    PfnRegisterObject registerObject = nullptr;
    PfnUnregisterObject unregisterObject = nullptr;
    PfnLockObjects lockObjects = nullptr;
    PfnUnlockObjects unlockObjects = nullptr;
    PfnSwapInterval swapInterval = nullptr;

    bool hasDxInterop() const {
        return openDevice && closeDevice && registerObject && unregisterObject &&
               lockObjects && unlockObjects;
    }
};
#endif
