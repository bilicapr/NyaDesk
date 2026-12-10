#include "audiooutput.h"

#include <atomic>
#include <cstring>
#include <mutex>
#include <vector>

#include <QDebug>

#ifdef Q_OS_WIN
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <mmsystem.h>
#endif

namespace {
constexpr int kSampleRate = 16000;
constexpr int kMaxPcmBytes = 24 * 1024; // matches Go MaxAudioFrame
#ifdef Q_OS_WIN
constexpr int kBufferCount = 10; // 10 x 20 ms frames = ~200 ms of slack
constexpr WORD kBitsPerSample = 16;
#endif
} // namespace

struct AudioOutput::Impl {
    std::atomic<quint64> activeSession{0};
    std::atomic<bool> muted{false};

#ifdef Q_OS_WIN
    struct Slot {
        WAVEHDR header{};
        std::vector<char> pcm;
        // Packed into dwUser so a WOM_DONE delivered for an old playback
        // cannot free a header that was already reset and reused.
        quint64 generation = 0;
        bool inFlight = false;
    };

    std::recursive_mutex mutex;
    HWAVEOUT device = nullptr;
    WAVEFORMATEX format{};
    Slot pool[kBufferCount];
    std::vector<int> freeSlots;

    bool open();
    void flush();
    void close();
    // Called from the waveOut driver thread (CALLBACK_FUNCTION). Only touches
    // the header pool under the mutex; returns the slot to the free list.
    void returnBuffer(WAVEHDR *header);
#endif
};

#ifdef Q_OS_WIN
namespace {
void CALLBACK waveOutCallback(HWAVEOUT, UINT message, DWORD_PTR instance,
                              DWORD_PTR param, DWORD_PTR) {
    if (message != WOM_DONE || instance == 0 || param == 0)
        return;
    auto *impl = reinterpret_cast<AudioOutput::Impl *>(instance);
    impl->returnBuffer(reinterpret_cast<WAVEHDR *>(param));
}
} // namespace

bool AudioOutput::Impl::open() {
    std::memset(&format, 0, sizeof(format));
    format.wFormatTag = WAVE_FORMAT_PCM;
    format.nChannels = 1;
    format.nSamplesPerSec = kSampleRate;
    format.wBitsPerSample = kBitsPerSample;
    format.nBlockAlign = WORD(format.nChannels * format.wBitsPerSample / 8);
    format.nAvgBytesPerSec = format.nSamplesPerSec * format.nBlockAlign;
    format.cbSize = 0;

    const MMRESULT result = waveOutOpen(
        &device, WAVE_MAPPER, &format,
        reinterpret_cast<DWORD_PTR>(&waveOutCallback),
        reinterpret_cast<DWORD_PTR>(this), CALLBACK_FUNCTION);
    if (result != MMSYSERR_NOERROR) {
        device = nullptr;
        return false;
    }

    std::lock_guard<std::recursive_mutex> lock(mutex);
    freeSlots.clear();
    freeSlots.reserve(kBufferCount);
    for (int i = 0; i < kBufferCount; ++i) {
        Slot &slot = pool[i];
        slot.pcm.assign(kMaxPcmBytes, 0);
        std::memset(&slot.header, 0, sizeof(slot.header));
        slot.header.lpData = slot.pcm.data();
        slot.header.dwBufferLength = DWORD(kMaxPcmBytes);
        slot.header.dwUser = DWORD_PTR(i);
        slot.inFlight = false;
        // Prepare once for the lifetime of the device. Reuse only changes the
        // buffer length and clears WHDR_DONE, which keeps enqueue() to a
        // memcpy + waveOutWrite.
        if (waveOutPrepareHeader(device, &slot.header, sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
            for (int j = 0; j < i; ++j)
                waveOutUnprepareHeader(device, &pool[j].header, sizeof(WAVEHDR));
            waveOutClose(device);
            device = nullptr;
            freeSlots.clear();
            return false;
        }
        freeSlots.push_back(i);
    }
    return true;
}

void AudioOutput::Impl::flush() {
    HWAVEOUT dev = nullptr;
    {
        std::lock_guard<std::recursive_mutex> lock(mutex);
        dev = device;
    }
    if (!dev)
        return;
    // Must be called without the mutex: waveOutReset hands every queued block
    // back through returnBuffer(), which locks the same mutex.
    waveOutReset(dev);
    // waveOutReset returns every queued buffer to the application. Reclaim any
    // header whose WOM_DONE has not arrived yet; bumping the generation makes
    // a late callback a no-op even if the slot is already reused.
    std::lock_guard<std::recursive_mutex> lock(mutex);
    for (int i = 0; i < kBufferCount; ++i) {
        Slot &slot = pool[i];
        if (!slot.inFlight)
            continue;
        slot.inFlight = false;
        ++slot.generation;
        freeSlots.push_back(i);
    }
}

void AudioOutput::Impl::returnBuffer(WAVEHDR *header) {
    if (!header)
        return;
    std::lock_guard<std::recursive_mutex> lock(mutex);
    const DWORD_PTR packed = header->dwUser;
    const int index = int(packed & DWORD_PTR(0xff));
    if (index >= kBufferCount)
        return;
    Slot &slot = pool[index];
    if (!slot.inFlight || slot.generation != (quint64(packed) >> 8))
        return;
    slot.inFlight = false;
    freeSlots.push_back(index);
}

void AudioOutput::Impl::close() {
    HWAVEOUT dev = nullptr;
    {
        std::lock_guard<std::recursive_mutex> lock(mutex);
        dev = device;
        device = nullptr;
        freeSlots.clear();
        for (Slot &slot : pool)
            slot.inFlight = false;
    }
    if (!dev)
        return;
    waveOutReset(dev);
    for (Slot &slot : pool)
        waveOutUnprepareHeader(dev, &slot.header, sizeof(WAVEHDR));
    waveOutClose(dev);
}
#endif // Q_OS_WIN

AudioOutput::AudioOutput() : m_impl(std::make_unique<Impl>()) {
#ifdef Q_OS_WIN
    if (!m_impl->open()) {
        qWarning().noquote()
            << QStringLiteral("[audio] waveOutOpen failed; remote audio playback disabled");
    }
#endif
}

AudioOutput::~AudioOutput() {
#ifdef Q_OS_WIN
    if (m_impl)
        m_impl->close();
#endif
}

void AudioOutput::setActiveSession(quint64 sessionId) {
    const quint64 previous = m_impl->activeSession.exchange(sessionId);
    if (previous != sessionId)
        flush(); // drop audio queued for the previous session
}

quint64 AudioOutput::activeSession() const {
    return m_impl->activeSession.load(std::memory_order_acquire);
}

void AudioOutput::setMuted(bool muted) {
    const bool changed = m_impl->muted.exchange(muted);
    if (changed && muted)
        flush(); // silence immediately instead of draining ~200 ms of audio
}

bool AudioOutput::muted() const {
    return m_impl->muted.load(std::memory_order_relaxed);
}

void AudioOutput::enqueue(quint64 sessionId, const AudioFrame &frame) {
    if (!frame.pcm || frame.pcmBytes < 2 || (frame.pcmBytes & 1) != 0 ||
        frame.pcmBytes > kMaxPcmBytes || frame.sampleRate != kSampleRate ||
        frame.channels != 1 || frame.format != 0)
        return;
    if (sessionId == 0 || m_impl->activeSession.load(std::memory_order_acquire) != sessionId)
        return;
    if (m_impl->muted.load(std::memory_order_relaxed))
        return;

#ifdef Q_OS_WIN
    Impl &d = *m_impl;
    bool needFlush = false;
    {
        // Hold the pool lock across fill-and-write so a concurrent flush()
        // (mute, session switch, stop) can never reclaim a slot between the
        // memcpy and waveOutWrite. waveOutWrite only enqueues and does not
        // wait on playback; a recursive mutex also tolerates a hypothetical
        // synchronous WOM_DONE.
        std::lock_guard<std::recursive_mutex> lock(d.mutex);
        const HWAVEOUT device = d.device;
        if (!device)
            return;
        if (d.freeSlots.empty()) {
            // Low-latency policy: rather than blocking the Media IO thread or
            // letting latency grow, flush the stale backlog (including the
            // oldest queued frame) and drop this frame. The reset returns the
            // pool.
            needFlush = true;
        } else {
            const int index = d.freeSlots.back();
            d.freeSlots.pop_back();
            Impl::Slot &slot = d.pool[index];
            slot.inFlight = true;
            std::memcpy(slot.pcm.data(), frame.pcm, size_t(frame.pcmBytes));
            slot.header.dwBufferLength = DWORD(frame.pcmBytes);
            slot.header.dwFlags &= ~WHDR_DONE;
            ++slot.generation;
            slot.header.dwUser = DWORD_PTR((slot.generation << 8) | quint64(index));
            if (waveOutWrite(device, &slot.header, sizeof(WAVEHDR)) != MMSYSERR_NOERROR) {
                slot.inFlight = false;
                d.freeSlots.push_back(index);
            }
        }
    }
    if (needFlush)
        flush();
#else
    Q_UNUSED(sessionId);
    Q_UNUSED(frame);
#endif
}

void AudioOutput::stop() {
    m_impl->activeSession.store(0);
    flush();
}

void AudioOutput::flush() {
#ifdef Q_OS_WIN
    m_impl->flush();
#endif
}
