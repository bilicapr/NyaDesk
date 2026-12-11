#include "remoteview.h"

#include <thread>
#include <utility>

#include <QDebug>
#include <QImage>
#include <QLabel>
#include <QMetaObject>
#include <QPointer>
#include <QVector2D>

#include "debuglog.h"
#include "nyadesk_core.h"
#include "preferences.h"
#include "remoteview_p.h"
#include "remoteview_wgl_p.h"

// OpenGL constants that may be missing from older Windows gl.h headers.
#ifndef GL_R8
#define GL_R8 0x8229
#endif
#ifndef GL_RG8
#define GL_RG8 0x822B
#endif
#ifndef GL_R16
#define GL_R16 0x822A
#endif
#ifndef GL_RG16
#define GL_RG16 0x822C
#endif
#ifndef GL_RG
#define GL_RG 0x8227
#endif
#ifndef GL_UNPACK_ROW_LENGTH
#define GL_UNPACK_ROW_LENGTH 0x0CF2
#endif
#ifndef GL_PIXEL_UNPACK_BUFFER
#define GL_PIXEL_UNPACK_BUFFER 0x88EC
#endif
#ifndef WGL_ACCESS_READ_ONLY_NV
#define WGL_ACCESS_READ_ONLY_NV 0x0000
#endif

using RemoteViewDetail::steadyNowUs;

namespace {

const char *kVertexShader = R"(
attribute vec2 aPos;
attribute vec2 aTex;
varying vec2 vTex;
void main() {
    gl_Position = vec4(aPos, 0.0, 1.0);
    vTex = aTex;
}
)";

// Supports:
//  uFormat == 1 (NV12) / 3 (P010): Y on uTexY.r, UV on uTexU.rg
//  uFormat == 2 (I420) / 4 (YUV444): Y on uTexY.r, U on uTexU.r, V on uTexV.r
//  uFormat == 5 (D3D11_RGBA zero-copy): direct RGBA on uTexY
// Supports BT.601 / BT.709 (uColorMatrix 0/1) & Limited / Full range (uColorRange 0/1),
// plus lightweight 4-tap supersampling when downscaling > 1.5x for crisp desktop text.
const char *kFragmentShader = R"(
uniform sampler2D uTexY;
uniform sampler2D uTexU;
uniform sampler2D uTexV;
uniform int uFormat;
uniform int uColorMatrix;
uniform int uColorRange;
uniform vec2 uTexelSize;
uniform float uDownscale;
varying vec2 vTex;

vec3 sampleRgbAt(vec2 uvCoord) {
    if (uFormat == 5) {
        return texture2D(uTexY, uvCoord).rgb;
    }
    float y = texture2D(uTexY, uvCoord).r;
    float u;
    float v;
    if (uFormat == 1 || uFormat == 3) {
        vec2 uv = texture2D(uTexU, uvCoord).rg;
        u = uv.r;
        v = uv.g;
    } else {
        u = texture2D(uTexU, uvCoord).r;
        v = texture2D(uTexV, uvCoord).r;
    }
    float yy;
    float uu = u - (128.0 / 255.0);
    float vv = v - (128.0 / 255.0);
    if (uColorRange == 1) {
        yy = y;
    } else {
        yy = max(0.0, (y - (16.0 / 255.0)) * 1.16438356);
    }
    vec3 rgb;
    if (uColorMatrix == 1) {
        // BT.709
        if (uColorRange == 1) {
            rgb.r = yy + 1.57480000 * vv;
            rgb.g = yy - 0.18732427 * uu - 0.46812427 * vv;
            rgb.b = yy + 1.85560000 * uu;
        } else {
            rgb.r = yy + 1.79274107 * vv;
            rgb.g = yy - 0.21324861 * uu - 0.53290933 * vv;
            rgb.b = yy + 2.11240179 * uu;
        }
    } else {
        // BT.601
        if (uColorRange == 1) {
            rgb.r = yy + 1.40200000 * vv;
            rgb.g = yy - 0.34413629 * uu - 0.71413629 * vv;
            rgb.b = yy + 1.77200000 * uu;
        } else {
            rgb.r = yy + 1.59602678 * vv;
            rgb.g = yy - 0.39176229 * uu - 0.81296764 * vv;
            rgb.b = yy + 2.01723214 * uu;
        }
    }
    return clamp(rgb, 0.0, 1.0);
}

void main() {
    if (uDownscale > 1.5) {
        vec2 o = uTexelSize * (0.35 * min(uDownscale, 3.0));
        vec3 c = 0.25 * (
            sampleRgbAt(vTex + vec2(-o.x, -o.y)) +
            sampleRgbAt(vTex + vec2( o.x, -o.y)) +
            sampleRgbAt(vTex + vec2(-o.x,  o.y)) +
            sampleRgbAt(vTex + vec2( o.x,  o.y))
        );
        gl_FragColor = vec4(c, 1.0);
    } else {
        gl_FragColor = vec4(sampleRgbAt(vTex), 1.0);
    }
}
)";

} // namespace

#ifdef Q_OS_WIN
void RemoteView::initWglDxInterop() {
    auto loadWgl = []<typename Fn>(const char *name) -> Fn {
        return reinterpret_cast<Fn>(reinterpret_cast<void *>(wglGetProcAddress(name)));
    };
    m_wglDx = std::make_unique<WglDxFns>();
    m_wglDx->openDevice = loadWgl.operator()<WglDxFns::PfnOpenDevice>("wglDXOpenDeviceNV");
    m_wglDx->closeDevice = loadWgl.operator()<WglDxFns::PfnCloseDevice>("wglDXCloseDeviceNV");
    m_wglDx->registerObject =
        loadWgl.operator()<WglDxFns::PfnRegisterObject>("wglDXRegisterObjectNV");
    m_wglDx->unregisterObject =
        loadWgl.operator()<WglDxFns::PfnUnregisterObject>("wglDXUnregisterObjectNV");
    m_wglDx->lockObjects = loadWgl.operator()<WglDxFns::PfnLockObjects>("wglDXLockObjectsNV");
    m_wglDx->unlockObjects = loadWgl.operator()<WglDxFns::PfnUnlockObjects>("wglDXUnlockObjectsNV");
    m_wglDx->swapInterval = loadWgl.operator()<WglDxFns::PfnSwapInterval>("wglSwapIntervalEXT");

    // The zero-copy path shares one ID3D11DeviceContext between the decode thread
    // (ID3D11VideoContext::VideoProcessorBlt) and the GUI thread
    // (wglDXLockObjectsNV). The NVIDIA UMD faults inside nvwgf2umx.dll under that
    // concurrency while a session tears down, so the path is opt-in until the
    // shared immediate context is properly serialised. Falling back to the PBO
    // YUV upload still decodes on the GPU via D3D11VA, only the transfer is CPU.
    const bool enabledByEnv = qEnvironmentVariableIntValue("NYADESK_D3D11_INTEROP") != 0;
    const bool disabledByEnv =
        qEnvironmentVariableIntValue("NYADESK_DISABLE_D3D11_INTEROP") != 0;
    const bool ok = enabledByEnv && !disabledByEnv && m_wglDx->hasDxInterop();
    m_d3d11InteropSupported.store(ok, std::memory_order_release);
    qInfo() << "D3D11 GPU zero-copy interop" << (ok ? "enabled" : "disabled (PBO YUV path)");
}

void RemoteView::cleanupWglDxInterop() {
    if (m_wglDx && m_wglDxDevice) {
        for (auto &kv : m_dxTexMap) {
            if (kv.second.dxObj && m_wglDx->unregisterObject)
                m_wglDx->unregisterObject(m_wglDxDevice, kv.second.dxObj);
            if (kv.second.glTex)
                glDeleteTextures(1, &kv.second.glTex);
        }
        m_dxTexMap.clear();
        if (m_wglDx->closeDevice)
            m_wglDx->closeDevice(m_wglDxDevice);
        m_wglDxDevice = nullptr;
        m_wglDxD3dDevice = nullptr;
    } else {
        for (auto &kv : m_dxTexMap) {
            if (kv.second.glTex)
                glDeleteTextures(1, &kv.second.glTex);
        }
        m_dxTexMap.clear();
    }
    m_zeroCopyActive.store(false, std::memory_order_relaxed);
}

bool RemoteView::prepareD3d11InteropTexture(const YuvFrameData &frame, GLuint &outTex,
                                            void *&outDxObj) {
    if (!m_wglDx || !m_wglDx->hasDxInterop() || !frame.d3d11Device || !frame.d3d11Texture)
        return false;

    if (m_wglDxDevice && m_wglDxD3dDevice != frame.d3d11Device)
        cleanupWglDxInterop();

    if (!m_wglDxDevice) {
        m_wglDxDevice = m_wglDx->openDevice(frame.d3d11Device);
        if (!m_wglDxDevice) {
            qWarning() << "WGL_NV_DX_interop2 wglDXOpenDeviceNV failed; falling back to PBO YUV";
            m_d3d11InteropSupported.store(false, std::memory_order_release);
            return false;
        }
        m_wglDxD3dDevice = frame.d3d11Device;
    }

    auto it = m_dxTexMap.find(frame.d3d11Texture);
    if (it == m_dxTexMap.end()) {
        // Evict stale registrations if resolution changed (more than 4 textures).
        if (m_dxTexMap.size() >= 4) {
            for (auto &kv : m_dxTexMap) {
                if (kv.second.dxObj)
                    m_wglDx->unregisterObject(m_wglDxDevice, kv.second.dxObj);
                if (kv.second.glTex)
                    glDeleteTextures(1, &kv.second.glTex);
            }
            m_dxTexMap.clear();
        }
        GLuint glTex = 0;
        glGenTextures(1, &glTex);
        glBindTexture(GL_TEXTURE_2D, glTex);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        glBindTexture(GL_TEXTURE_2D, 0);

        HANDLE dxObj = m_wglDx->registerObject(m_wglDxDevice, frame.d3d11Texture, glTex,
                                               GL_TEXTURE_2D, WGL_ACCESS_READ_ONLY_NV);
        if (!dxObj) {
            glDeleteTextures(1, &glTex);
            qWarning() << "WGL_NV_DX_interop2 wglDXRegisterObjectNV failed; falling back to PBO YUV";
            cleanupWglDxInterop();
            m_d3d11InteropSupported.store(false, std::memory_order_release);
            return false;
        }
        it = m_dxTexMap.emplace(frame.d3d11Texture, RegisteredDxTex{glTex, dxObj}).first;
    }
    outTex = it->second.glTex;
    outDxObj = it->second.dxObj;
    m_zeroCopyActive.store(true, std::memory_order_relaxed);
    return true;
}
#endif

void RemoteView::applySwapInterval() {
    m_vsyncDirty = false;
#ifdef Q_OS_WIN
    if (m_wglDx && m_wglDx->swapInterval)
        m_wglDx->swapInterval(m_vsyncEnabled ? 1 : 0);
#endif
}

void RemoteView::destroyGlResources() {
#ifdef Q_OS_WIN
    cleanupWglDxInterop();
#endif
    if (m_vbo) { glDeleteBuffers(1, &m_vbo); m_vbo = 0; }
    for (int i = 0; i < 2; ++i) {
        if (m_pbo[i]) { glDeleteBuffers(1, &m_pbo[i]); m_pbo[i] = 0; }
        m_pboSize[i] = 0;
    }
    if (m_texY) { glDeleteTextures(1, &m_texY); m_texY = 0; }
    if (m_texU) { glDeleteTextures(1, &m_texU); m_texU = 0; }
    if (m_texV) { glDeleteTextures(1, &m_texV); m_texV = 0; }
    m_program.reset();
    m_texWidth = 0;
    m_texHeight = 0;
    m_texFormat = 0;
    m_glReady = false;
}

void RemoteView::initializeGL() {
    initializeOpenGLFunctions();
    glClearColor(0.04f, 0.05f, 0.07f, 1.0f);

#ifdef Q_OS_WIN
    initWglDxInterop();
#endif
    applySwapInterval();

    m_program = std::make_unique<QOpenGLShaderProgram>();
    const bool ok = m_program->addShaderFromSourceCode(QOpenGLShader::Vertex, kVertexShader) &&
                    m_program->addShaderFromSourceCode(QOpenGLShader::Fragment, kFragmentShader) &&
                    m_program->link();
    if (!ok) {
        const QString log = m_program->log();
        qWarning() << "RemoteView GL shader link failed:" << log;
        DebugLog::instance()->append(QStringLiteral("UI"), QStringLiteral("ERR"),
                                     QStringLiteral("OpenGL shader init failed: %1").arg(log));
        m_program.reset();
        if (m_waitingLabel) {
            m_waitingLabel->setText(
                I18n::tr("OpenGL 渲染初始化失败，请更新显卡驱动或切换渲染模式"));
            m_waitingLabel->show();
        }
        return;
    }

    // Cache shader locations once (avoid per-frame string hash lookups).
    m_locPos = m_program->attributeLocation("aPos");
    m_locTex = m_program->attributeLocation("aTex");
    m_locTexY = m_program->uniformLocation("uTexY");
    m_locTexU = m_program->uniformLocation("uTexU");
    m_locTexV = m_program->uniformLocation("uTexV");
    m_locFormat = m_program->uniformLocation("uFormat");
    m_locColorMatrix = m_program->uniformLocation("uColorMatrix");
    m_locColorRange = m_program->uniformLocation("uColorRange");
    m_locTexelSize = m_program->uniformLocation("uTexelSize");
    m_locDownscale = m_program->uniformLocation("uDownscale");

    // Static interleaved quad VBO: [pos.x, pos.y, tex.u, tex.v] * 4
    static constexpr GLfloat kQuadVerts[16] = {
        -1.0f, -1.0f, 0.0f, 1.0f,
         1.0f, -1.0f, 1.0f, 1.0f,
        -1.0f,  1.0f, 0.0f, 0.0f,
         1.0f,  1.0f, 1.0f, 0.0f,
    };
    glGenBuffers(1, &m_vbo);
    glBindBuffer(GL_ARRAY_BUFFER, m_vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(kQuadVerts), kQuadVerts, GL_STATIC_DRAW);
    glBindBuffer(GL_ARRAY_BUFFER, 0);

    // Double-buffered PBOs for asynchronous CPU -> GPU texture upload.
    glGenBuffers(2, m_pbo);

    auto makeTex = [this](GLuint &id) {
        glGenTextures(1, &id);
        glBindTexture(GL_TEXTURE_2D, id);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    };
    makeTex(m_texY);
    makeTex(m_texU);
    makeTex(m_texV);
    glBindTexture(GL_TEXTURE_2D, 0);
    m_glReady = true;
}

void RemoteView::resizeGL(int, int) {}

void RemoteView::uploadTextures(const YuvFrameData &frame) {
    if (!m_glReady || !frame.data || frame.len == 0 || frame.width == 0 || frame.height == 0)
        return;

    const bool realloc = (m_texWidth != frame.width || m_texHeight != frame.height ||
                          m_texFormat != frame.format);
    const uint32_t w = frame.width;
    const uint32_t h = frame.height;
    const uint32_t cw = (w + 1) / 2;
    const uint32_t ch = (h + 1) / 2;

    // Bounds verification prevents any out-of-bounds GPU texture reads (including odd-width NV12).
    const size_t yStride = frame.yStride;
    const size_t uvStride = frame.uvStride;
    if (yStride == 0 || yStride * h > frame.len)
        return;

    // Upload the entire contiguous YUV buffer into the ping-pong PBO asynchronously.
    m_pboIndex = (m_pboIndex + 1) & 1;
    const GLuint pbo = m_pbo[m_pboIndex];
    const bool usePbo = (pbo != 0);
    if (usePbo) {
        glBindBuffer(GL_PIXEL_UNPACK_BUFFER, pbo);
        // Orphan previous storage to avoid implicit driver synchronization stalls.
        glBufferData(GL_PIXEL_UNPACK_BUFFER, GLsizeiptr(frame.len), nullptr, GL_STREAM_DRAW);
        glBufferSubData(GL_PIXEL_UNPACK_BUFFER, 0, GLsizeiptr(frame.len), frame.data);
        m_pboSize[m_pboIndex] = frame.len;
    }

    auto ptrAt = [&](size_t byteOffset) -> const void * {
        return usePbo ? reinterpret_cast<const void *>(byteOffset)
                      : static_cast<const void *>(frame.data + byteOffset);
    };

    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);

    if (frame.format == NYADESK_PIXFMT_P010) {
        if (yStride < size_t(w) * 2 || uvStride < size_t(cw) * 4 ||
            size_t(frame.uvOffset) + uvStride * ch > frame.len) {
            if (usePbo) glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);
            return;
        }
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, m_texY);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, GLint(yStride / 2));
        if (realloc) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_R16, GLsizei(w), GLsizei(h), 0, GL_RED,
                         GL_UNSIGNED_SHORT, ptrAt(0));
        } else {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, GLsizei(w), GLsizei(h), GL_RED,
                            GL_UNSIGNED_SHORT, ptrAt(0));
        }

        glActiveTexture(GL_TEXTURE1);
        glBindTexture(GL_TEXTURE_2D, m_texU);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, GLint(uvStride / 4));
        if (realloc) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_RG16, GLsizei(cw), GLsizei(ch), 0, GL_RG,
                         GL_UNSIGNED_SHORT, ptrAt(frame.uvOffset));
        } else {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, GLsizei(cw), GLsizei(ch), GL_RG,
                            GL_UNSIGNED_SHORT, ptrAt(frame.uvOffset));
        }
    } else if (frame.format == NYADESK_PIXFMT_NV12) {
        if (yStride < w || uvStride < size_t(cw) * 2 ||
            size_t(frame.uvOffset) + uvStride * ch > frame.len) {
            if (usePbo) glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);
            return;
        }
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, m_texY);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, GLint(yStride));
        if (realloc) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_R8, GLsizei(w), GLsizei(h), 0, GL_RED,
                         GL_UNSIGNED_BYTE, ptrAt(0));
        } else {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, GLsizei(w), GLsizei(h), GL_RED,
                            GL_UNSIGNED_BYTE, ptrAt(0));
        }

        glActiveTexture(GL_TEXTURE1);
        glBindTexture(GL_TEXTURE_2D, m_texU);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, GLint(uvStride / 2));
        if (realloc) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_RG8, GLsizei(cw), GLsizei(ch), 0, GL_RG,
                         GL_UNSIGNED_BYTE, ptrAt(frame.uvOffset));
        } else {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, GLsizei(cw), GLsizei(ch), GL_RG,
                            GL_UNSIGNED_BYTE, ptrAt(frame.uvOffset));
        }
    } else {
        // I420 (cw x ch) or YUV444 (w x h)
        const bool is444 = (frame.format == NYADESK_PIXFMT_YUV444);
        const uint32_t planeW = is444 ? w : cw;
        const uint32_t planeH = is444 ? h : ch;
        if (yStride < w || uvStride < planeW ||
            size_t(frame.uvOffset) + uvStride * planeH > frame.len ||
            size_t(frame.vOffset) + uvStride * planeH > frame.len) {
            if (usePbo) glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);
            return;
        }

        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, m_texY);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, GLint(yStride));
        if (realloc) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_R8, GLsizei(w), GLsizei(h), 0, GL_RED,
                         GL_UNSIGNED_BYTE, ptrAt(0));
        } else {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, GLsizei(w), GLsizei(h), GL_RED,
                            GL_UNSIGNED_BYTE, ptrAt(0));
        }

        glActiveTexture(GL_TEXTURE1);
        glBindTexture(GL_TEXTURE_2D, m_texU);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, GLint(uvStride));
        if (realloc) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_R8, GLsizei(planeW), GLsizei(planeH), 0, GL_RED,
                         GL_UNSIGNED_BYTE, ptrAt(frame.uvOffset));
        } else {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, GLsizei(planeW), GLsizei(planeH), GL_RED,
                            GL_UNSIGNED_BYTE, ptrAt(frame.uvOffset));
        }

        glActiveTexture(GL_TEXTURE2);
        glBindTexture(GL_TEXTURE_2D, m_texV);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, GLint(uvStride));
        if (realloc) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_R8, GLsizei(planeW), GLsizei(planeH), 0, GL_RED,
                         GL_UNSIGNED_BYTE, ptrAt(frame.vOffset));
        } else {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, GLsizei(planeW), GLsizei(planeH), GL_RED,
                            GL_UNSIGNED_BYTE, ptrAt(frame.vOffset));
        }
    }

    glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
    if (usePbo)
        glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);

    m_texWidth = w;
    m_texHeight = h;
    m_texFormat = frame.format;
    m_zeroCopyActive.store(false, std::memory_order_relaxed);
}

void RemoteView::paintGL() {
    m_updatePending.store(false, std::memory_order_release);
    if (m_vsyncDirty)
        applySwapInterval();

    std::shared_ptr<YuvFrameData> frameToUpload;
    {
        std::lock_guard<std::mutex> lock(m_frameMutex);
        if (m_frameDirty && m_pendingFrame) {
            m_activeFrame = m_pendingFrame;
            frameToUpload = m_activeFrame;
            m_frameDirty = false;
        }
    }

    if (frameToUpload) {
        const QSize frameSize(int(frameToUpload->width), int(frameToUpload->height));
        if (frameSize != m_sourceSize) {
            m_sourceSize = frameSize;
            emit sourceSizeChanged(m_sourceSize);
        }
        const int scr = int(frameToUpload->screen);
        if (scr != m_lastScreen) {
            m_lastScreen = scr;
            emit screenChanged(scr);
        }
        if (frameToUpload->format != NYADESK_PIXFMT_D3D11_RGBA) {
            uploadTextures(*frameToUpload);
        } else {
            m_texWidth = frameToUpload->width;
            m_texHeight = frameToUpload->height;
            m_texFormat = frameToUpload->format;
        }
        if (frameToUpload->rxSteadyUs > 0) {
            const double pipeMs = double(steadyNowUs() - frameToUpload->rxSteadyUs) / 1000.0;
            const double prev = m_pipelineMs.load(std::memory_order_relaxed);
            m_pipelineMs.store(prev <= 0.0 ? pipeMs : (prev * 0.8 + pipeMs * 0.2),
                               std::memory_order_relaxed);
        }
        m_renderedFramesWindow.fetch_add(1, std::memory_order_relaxed);
    }

    glClearColor(0.05f, 0.06f, 0.08f, 1.0f);
    glClear(GL_COLOR_BUFFER_BIT);

    if (m_glReady && m_program && m_activeFrame && m_texWidth > 0 && m_texHeight > 0) {
        GLuint drawTexY = m_texY;
        int drawFormat = int(m_texFormat);
#ifdef Q_OS_WIN
        HANDLE lockedDxObj = nullptr;
        if (m_activeFrame->format == NYADESK_PIXFMT_D3D11_RGBA) {
            void *dxObj = nullptr;
            GLuint dxGlTex = 0;
            if (prepareD3d11InteropTexture(*m_activeFrame, dxGlTex, dxObj) &&
                m_wglDx->lockObjects(m_wglDxDevice, 1, &dxObj)) {
                drawTexY = dxGlTex;
                lockedDxObj = dxObj;
                drawFormat = NYADESK_PIXFMT_D3D11_RGBA;
            } else {
                // Interop failed at lock time: drop back to PBO YUV on next frame.
                m_d3d11InteropSupported.store(false, std::memory_order_release);
                return;
            }
        }
#endif

        const QRect dst = imageRect();
        const qreal dpr = devicePixelRatioF();
        const int vx = qRound(dst.x() * dpr);
        const int vy = qRound((height() - (dst.y() + dst.height())) * dpr);
        const int vw = qMax(1, qRound(dst.width() * dpr));
        const int vh = qMax(1, qRound(dst.height() * dpr));
        glViewport(vx, vy, vw, vh);

        const float downscale =
            qMax(float(m_texWidth) / float(vw), float(m_texHeight) / float(vh));

        m_program->bind();
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, drawTexY);
        if (drawFormat != NYADESK_PIXFMT_D3D11_RGBA) {
            glActiveTexture(GL_TEXTURE1);
            glBindTexture(GL_TEXTURE_2D, m_texU);
            glActiveTexture(GL_TEXTURE2);
            glBindTexture(GL_TEXTURE_2D, m_texV);
        }

        m_program->setUniformValue(m_locTexY, 0);
        m_program->setUniformValue(m_locTexU, 1);
        m_program->setUniformValue(m_locTexV, 2);
        m_program->setUniformValue(m_locFormat, drawFormat);
        m_program->setUniformValue(m_locColorMatrix, int(m_activeFrame->colorMatrix));
        m_program->setUniformValue(m_locColorRange, int(m_activeFrame->colorRange));
        m_program->setUniformValue(m_locTexelSize,
                                   QVector2D(1.0f / float(m_texWidth), 1.0f / float(m_texHeight)));
        m_program->setUniformValue(m_locDownscale, downscale);

        glBindBuffer(GL_ARRAY_BUFFER, m_vbo);
        m_program->enableAttributeArray(m_locPos);
        m_program->enableAttributeArray(m_locTex);
        m_program->setAttributeBuffer(m_locPos, GL_FLOAT, 0, 2, 4 * sizeof(GLfloat));
        m_program->setAttributeBuffer(m_locTex, GL_FLOAT, 2 * sizeof(GLfloat), 2,
                                      4 * sizeof(GLfloat));
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        m_program->disableAttributeArray(m_locPos);
        m_program->disableAttributeArray(m_locTex);
        glBindBuffer(GL_ARRAY_BUFFER, 0);
        m_program->release();

        glActiveTexture(GL_TEXTURE2);
        glBindTexture(GL_TEXTURE_2D, 0);
        glActiveTexture(GL_TEXTURE1);
        glBindTexture(GL_TEXTURE_2D, 0);
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, 0);
        glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
        glViewport(0, 0, qRound(width() * dpr), qRound(height() * dpr));

#ifdef Q_OS_WIN
        if (lockedDxObj && m_wglDx && m_wglDxDevice)
            m_wglDx->unlockObjects(m_wglDxDevice, 1, &lockedDxObj);
#endif
    }

    if (m_waitingLabel && m_waitingLabel->isVisible() == bool(m_activeFrame))
        m_waitingLabel->setVisible(!m_activeFrame);
}

void RemoteView::setVsyncEnabled(bool enabled) {
    if (m_vsyncEnabled == enabled)
        return;
    m_vsyncEnabled = enabled;
    m_vsyncDirty = true;
    update();
}

void RemoteView::saveScreenshotAsync(const QString &filePath) {
    QImage img = grabFramebuffer();
    if (img.isNull()) {
        emit screenshotSaved(filePath, false);
        return;
    }
    // Encode PNG & write file on a detached worker thread so GUI never freezes.
    QPointer<RemoteView> self(this);
    std::thread([self, img = std::move(img), filePath] {
        const bool ok = img.save(filePath, "PNG");
        if (self) {
            QMetaObject::invokeMethod(
                self, [self, filePath, ok] {
                    if (self)
                        emit self->screenshotSaved(filePath, ok);
                },
                Qt::QueuedConnection);
        }
    }).detach();
}

bool RemoteView::saveScreenshot(const QString &filePath) {
    return grabFramebuffer().save(filePath, "PNG");
}
