#pragma once

#include <cstdint>
#include <memory>

#include <QtGlobal>

// One remote system-audio frame as parsed on the Media IO thread. The first
// release pins the host format: 16 kHz, mono, signed 16-bit little-endian.
struct AudioFrame {
    const char *pcm = nullptr;
    int pcmBytes = 0;
    int sampleRate = 16000;
    int channels = 1;
    int format = 0;
};

// Thread-safe remote audio sink. On Windows it plays PCM through WinMM
// waveOut on the default output device; other platforms compile to a no-op
// because this Qt build has no QtMultimedia.
//
// enqueue() is called from the Media IO thread and never blocks. All WinMM
// driver callbacks stay on the driver thread and only touch the header pool
// under a mutex; no Qt object or signal is involved.
class AudioOutput {
public:
    // Opaque WinMM state, defined in audiooutput.cpp so <windows.h> never
    // leaks into the Qt headers.
    struct Impl;

    AudioOutput();
    ~AudioOutput();

    AudioOutput(const AudioOutput &) = delete;
    AudioOutput &operator=(const AudioOutput &) = delete;

    // Called from the GUI thread when a remote session attaches or detaches.
    void setActiveSession(quint64 sessionId);
    quint64 activeSession() const;

    void setMuted(bool muted);
    bool muted() const;

    // Called from the Media IO thread for every validated audio frame. Drops
    // frames of unknown sessions and unsupported formats. When the driver
    // queue is full the queued backlog (including the oldest frame) is flushed
    // so latency stays bounded instead of blocking the media reader.
    void enqueue(quint64 sessionId, const AudioFrame &frame);

    // Drops the active session and discards audio still queued in the driver.
    void stop();

private:
    void flush();

    std::unique_ptr<Impl> m_impl;
};
