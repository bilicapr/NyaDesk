#include "remoteview.h"

#include <chrono>
#include <utility>

#include <QDebug>
#include <QMetaObject>

#include "debuglog.h"
#include "nyadesk_core.h"
#include "remoteview_p.h"

using RemoteViewDetail::codecLabel;
using RemoteViewDetail::steadyNowUs;

namespace {

// 队列按"时间预算"限流，而不是固定帧数：3 帧在 60fps 下是 50ms，240fps 下只剩
// 12.5ms，连首帧解码初始化（实测 ~83ms）都撑不过，必然触发溢出。
// 100ms 预算覆盖初始化/长帧抖动，32 帧硬上限只做安全阀（正常由时间预算先触发）。
constexpr qint64 kMaxQueueLatencyUs = 100'000;
constexpr size_t kMaxPendingPackets = 32;
// Fast IDR recovery cooldown (400ms instead of 2000ms).
constexpr qint64 kIdrCooldownUs = 400'000;

} // namespace

YuvFrameData::~YuvFrameData() {
    if (data && len > 0)
        nyadesk_free_rgba(data, len);
    if (gpuFrame)
        nyadesk_gpu_frame_release(gpuFrame);
}

void RemoteView::enqueueVideoPacket(VideoPacket &&pkt) {
    if (pkt.nalLength <= 0)
        return;

    // Validate session_id to drop stale packets from closed/previous sessions.
    const quint64 expectedSid = m_sessionId.load(std::memory_order_acquire);
    if (expectedSid == 0 || pkt.sessionId != expectedSid)
        return;

    const qint64 nowUs = steadyNowUs();
    // Media IO 线程建包时已打点；旧路径若漏打则在此补一个，保证队列始终有时间基准。
    if (pkt.rxSteadyUs <= 0)
        pkt.rxSteadyUs = nowUs;
    qint64 expectedStart = 0;
    m_sessionStartUs.compare_exchange_strong(expectedStart, nowUs, std::memory_order_acq_rel);

    const bool keyframe = pkt.keyframe();
    const quint64 seq = pkt.seq;
    bool requestIdr = false;
    bool notifyDecode = false;

    m_rxFramesWindow.fetch_add(1, std::memory_order_relaxed);
    m_rxBytesWindow.fetch_add(quint64(pkt.buffer.size()), std::memory_order_relaxed);
    if (keyframe)
        m_idrFramesWindow.fetch_add(1, std::memory_order_relaxed);

    {
        std::lock_guard<std::mutex> lock(m_queueMutex);
        if (m_hasSeq && seq <= m_lastSeq)
            return;
        if (m_hasSeq && seq > m_lastSeq + 1 && seq - m_lastSeq < 1000) {
            const quint64 gap = seq - m_lastSeq - 1;
            m_lostFramesWindow.fetch_add(gap, std::memory_order_relaxed);
            if (!keyframe) {
                m_awaitingIdr = true;
                requestIdr = true;
            }
        }
        m_lastSeq = seq;
        m_hasSeq = true;

        if (keyframe) {
            if (m_awaitingIdr) {
                m_awaitingIdr = false;
                m_flushRequested.store(true, std::memory_order_release);
            }
        }

        if (m_awaitingIdr && !keyframe) {
            // 参考链已断，非关键帧解了也是花屏/报错，丢弃但单独计数，不污染溢出读数。
            m_dropIdrWindow.fetch_add(1, std::memory_order_relaxed);
            requestIdr = true;
        } else if (keyframe && !m_packetQueue.empty()) {
            // Fresh IDR supersedes all queued older frames immediately.
            m_dropKfWindow.fetch_add(static_cast<quint64>(m_packetQueue.size()),
                                     std::memory_order_relaxed);
            m_packetQueue.clear();
            m_packetQueue.push_back(std::move(pkt));
            notifyDecode = true;
        } else if (m_packetQueue.size() >= kMaxPendingPackets ||
                   (!m_packetQueue.empty() &&
                    nowUs - m_packetQueue.front().rxSteadyUs > kMaxQueueLatencyUs)) {
            // 积压超过 100ms（或撞到 32 帧硬上限）：画面已经"过期"，继续解只会越拖越久。
            // 整队丢弃并请求 IDR，用一次关键帧换回低延迟。
            m_dropOvfWindow.fetch_add(static_cast<quint64>(m_packetQueue.size()) + 1,
                                      std::memory_order_relaxed);
            m_packetQueue.clear();
            m_awaitingIdr = true;
            requestIdr = true;
        } else {
            m_packetQueue.push_back(std::move(pkt));
            notifyDecode = true;
        }
    }

    if (notifyDecode)
        m_queueCv.notify_one();
    if (requestIdr)
        requestIdrThrottled();
}

void RemoteView::requestIdrThrottled() {
    const qint64 now = steadyNowUs();
    bool shouldEmit = false;
    {
        std::lock_guard<std::mutex> lock(m_queueMutex);
        if (m_lastIdrRequestUs == 0 || (now - m_lastIdrRequestUs) >= kIdrCooldownUs) {
            m_lastIdrRequestUs = now;
            shouldEmit = true;
        }
    }
    if (shouldEmit) {
        QMetaObject::invokeMethod(
            this, [this] { emit idrRecoveryNeeded(); }, Qt::QueuedConnection);
    }
}

void RemoteView::decodeLoop() {
    NyadeskDecoder *decoder = nyadesk_decoder_create();
    quint64 decodedTotal = 0;
    quint64 decodeErrTotal = 0;
    int consecutiveFailures = 0;

    for (;;) {
        VideoPacket pkt;
        {
            std::unique_lock<std::mutex> lock(m_queueMutex);
            m_queueCv.wait(lock, [this] { return m_stopping || !m_packetQueue.empty(); });
            if (m_stopping)
                break;
            pkt = std::move(m_packetQueue.front());
            m_packetQueue.pop_front();
        }

        if (!decoder)
            decoder = nyadesk_decoder_create();
        if (!decoder || pkt.nalLength <= 0)
            continue;

        if (m_flushRequested.exchange(false, std::memory_order_acq_rel)) {
            nyadesk_decoder_flush(decoder);
            consecutiveFailures = 0;
        }

        const uint32_t preferD3d11 =
            m_d3d11InteropSupported.load(std::memory_order_acquire) ? 1u : 0u;
        const auto t0 = std::chrono::steady_clock::now();
        NyadeskYuvFrameEx raw{};
        const int rc = nyadesk_decoder_decode_yuv_ex(
            decoder, pkt.nalData(), static_cast<size_t>(pkt.nalLength), pkt.codecId(),
            pkt.colorFlags(), preferD3d11, &raw);
        const auto t1 = std::chrono::steady_clock::now();

        const bool hasFrame = (rc == 0) && (raw.data != nullptr || raw.gpu_frame != nullptr);
        if (!hasFrame) {
            if (rc != 1) {
                m_decodeFailWindow.fetch_add(1, std::memory_order_relaxed);
                ++consecutiveFailures;
                ++decodeErrTotal;
                if (decodeErrTotal == 1 || decodeErrTotal % 50 == 0) {
                    const char *err = nyadesk_core_last_error();
                    DebugLog::instance()->append(
                        QStringLiteral("UI"), QStringLiteral("ERR"),
                        QStringLiteral("video decode error #%1 (rc=%2, codec=%3, bytes=%4): %5")
                            .arg(decodeErrTotal)
                            .arg(rc)
                            .arg(pkt.codecId())
                            .arg(pkt.nalLength)
                            .arg(err ? QString::fromUtf8(err) : QStringLiteral("unknown")));
                }
                // Recoverable stream error (rc == 2) or repeated failure: flush & ask host for IDR.
                if (rc == 2 || consecutiveFailures >= 3) {
                    nyadesk_decoder_flush(decoder);
                    {
                        std::lock_guard<std::mutex> lock(m_queueMutex);
                        m_awaitingIdr = true;
                    }
                    requestIdrThrottled();
                    consecutiveFailures = 0;
                }
            }
            continue;
        }

        consecutiveFailures = 0;
        const auto us = static_cast<quint64>(
            std::chrono::duration_cast<std::chrono::microseconds>(t1 - t0).count());
        quint64 prevMax = m_decodeUsMaxWindow.load(std::memory_order_relaxed);
        while (us > prevMax && !m_decodeUsMaxWindow.compare_exchange_weak(
                                   prevMax, us, std::memory_order_relaxed)) {}
        const double ms = double(us) / 1000.0;
        const double prev = m_decodeMs.load(std::memory_order_relaxed);
        m_decodeMs.store(prev <= 0.0 ? ms : (prev * 0.8 + ms * 0.2), std::memory_order_relaxed);
        m_hwDecode.store(nyadesk_decoder_is_hardware(decoder) != 0, std::memory_order_relaxed);
        m_codecId.store(nyadesk_decoder_codec(decoder), std::memory_order_relaxed);
        m_decodedFramesWindow.fetch_add(1, std::memory_order_relaxed);

        auto yuv = std::make_shared<YuvFrameData>();
        yuv->data = raw.data;
        yuv->len = raw.len;
        yuv->width = raw.width;
        yuv->height = raw.height;
        yuv->yStride = raw.y_stride;
        yuv->uvStride = raw.uv_stride;
        yuv->format = raw.format;
        yuv->uvOffset = raw.uv_offset;
        yuv->vOffset = raw.v_offset;
        yuv->colorMatrix = raw.color_matrix;
        yuv->colorRange = raw.color_range;
        yuv->d3d11Device = raw.d3d11_device;
        yuv->d3d11Texture = raw.d3d11_texture;
        yuv->d3d11Slice = raw.d3d11_slice;
        yuv->gpuFrame = raw.gpu_frame;
        yuv->screen = pkt.screen;
        yuv->rxSteadyUs = pkt.rxSteadyUs;
        yuv->hostPtsUs = pkt.ptsUs;

        if (decodedTotal++ == 0) {
            qInfo() << "first decoded frame" << yuv->width << "x" << yuv->height
                    << "fmt" << yuv->format
                    << "backend" << nyadesk_decoder_hw_backend(decoder)
                    << "codec" << codecLabel(m_codecId.load())
                    << "color(bt709=" << yuv->colorMatrix << ",full=" << yuv->colorRange << ")";
        }

        {
            std::lock_guard<std::mutex> lock(m_frameMutex);
            m_pendingFrame = std::move(yuv);
            m_frameDirty = true;
        }
        if (!m_updatePending.exchange(true, std::memory_order_acq_rel)) {
            QMetaObject::invokeMethod(this, QOverload<>::of(&QWidget::update),
                                      Qt::QueuedConnection);
        }
    }

    if (decoder)
        nyadesk_decoder_destroy(decoder);
}
