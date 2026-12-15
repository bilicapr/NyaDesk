// Package main builds the C-shared native library (libnyadesk_net.so) for
// Android/JNI via `go build -buildmode=c-shared ./mobile/capi`.
package main

/*
#include <stdint.h>
#include <stdlib.h>

typedef void (*nyadesk_event_cb)(void* user_data, const char* role, const char* event, const char* data_json, int32_t data_len);
typedef void (*nyadesk_video_cb)(void* user_data, const uint8_t* data, int32_t data_len);
typedef void (*nyadesk_input_cb)(void* user_data, const char* event_json, int32_t json_len);
typedef void (*nyadesk_audio_cb)(void* user_data, uint64_t session_id, const uint8_t* pcm, int32_t pcm_len, int32_t sample_rate, int32_t channels);
typedef void (*nyadesk_file_cb)(void* user_data, uint64_t session_id, const char* action, const char* payload_json, int32_t payload_len);

static inline void nyadesk_invoke_event(nyadesk_event_cb cb, void* user_data, const char* role, const char* event, const char* data_json, int32_t data_len) {
	if (cb != NULL) {
		cb(user_data, role, event, data_json, data_len);
	}
}

static inline void nyadesk_invoke_video(nyadesk_video_cb cb, void* user_data, const uint8_t* data, int32_t data_len) {
	if (cb != NULL) {
		cb(user_data, data, data_len);
	}
}

static inline void nyadesk_invoke_input(nyadesk_input_cb cb, void* user_data, const char* event_json, int32_t json_len) {
	if (cb != NULL) {
		cb(user_data, event_json, json_len);
	}
}

static inline void nyadesk_invoke_audio(nyadesk_audio_cb cb, void* user_data, uint64_t session_id, const uint8_t* pcm, int32_t pcm_len, int32_t sample_rate, int32_t channels) {
	if (cb != NULL) {
		cb(user_data, session_id, pcm, pcm_len, sample_rate, channels);
	}
}

static inline void nyadesk_invoke_file(nyadesk_file_cb cb, void* user_data, uint64_t session_id, const char* action, const char* payload_json, int32_t payload_len) {
	if (cb != NULL) {
		cb(user_data, session_id, action, payload_json, payload_len);
	}
}
*/
import "C"

import (
	"encoding/json"
	"runtime"
	"sync"
	"sync/atomic"
	"unsafe"

	"nyadesk/net/internal/ipc"
	"nyadesk/net/mobile"
)

var (
	handlesMu  sync.RWMutex
	handles    = make(map[int64]*engineHandle)
	nextHandle atomic.Int64
)

type engineHandle struct {
	engine *mobile.Engine
	cb     *cCallbacks
}

type cCallbacks struct {
	userData unsafe.Pointer
	eventCB  C.nyadesk_event_cb
	videoCB  C.nyadesk_video_cb
	inputCB  C.nyadesk_input_cb

	audioMu sync.Mutex
	audioCB C.nyadesk_audio_cb

	fileMu sync.Mutex
	fileCB C.nyadesk_file_cb
}

func (c *cCallbacks) OnEvent(role, event string, dataJSON []byte) {
	if c.eventCB == nil {
		return
	}
	cRole := C.CString(role)
	cEvent := C.CString(event)
	defer C.free(unsafe.Pointer(cRole))
	defer C.free(unsafe.Pointer(cEvent))

	var dataPtr *C.char
	dataLen := C.int32_t(len(dataJSON))
	if len(dataJSON) > 0 {
		dataPtr = (*C.char)(unsafe.Pointer(&dataJSON[0]))
	}
	C.nyadesk_invoke_event(c.eventCB, c.userData, cRole, cEvent, dataPtr, dataLen)
	runtime.KeepAlive(dataJSON)
}

func (c *cCallbacks) OnVideoFrame(frame []byte) {
	if c.videoCB == nil || len(frame) == 0 {
		return
	}
	C.nyadesk_invoke_video(
		c.videoCB,
		c.userData,
		(*C.uint8_t)(unsafe.Pointer(&frame[0])),
		C.int32_t(len(frame)),
	)
	runtime.KeepAlive(frame)
}

func (c *cCallbacks) OnInputEvent(eventJSON []byte) {
	if c.inputCB == nil || len(eventJSON) == 0 {
		return
	}
	C.nyadesk_invoke_input(
		c.inputCB,
		c.userData,
		(*C.char)(unsafe.Pointer(&eventJSON[0])),
		C.int32_t(len(eventJSON)),
	)
	runtime.KeepAlive(eventJSON)
}

func (c *cCallbacks) OnAudio(sessionID uint64, pcm []byte, sampleRate, channels int) {
	c.audioMu.Lock()
	cb := c.audioCB
	c.audioMu.Unlock()
	if cb == nil {
		return
	}
	var pcmPtr *C.uint8_t
	if len(pcm) > 0 {
		pcmPtr = (*C.uint8_t)(unsafe.Pointer(&pcm[0]))
	}
	C.nyadesk_invoke_audio(
		cb,
		c.userData,
		C.uint64_t(sessionID),
		pcmPtr,
		C.int32_t(len(pcm)),
		C.int32_t(sampleRate),
		C.int32_t(channels),
	)
	runtime.KeepAlive(pcm)
}

func (c *cCallbacks) OnFileEvent(sessionID uint64, action string, payloadJSON []byte) {
	c.fileMu.Lock()
	cb := c.fileCB
	c.fileMu.Unlock()
	if cb == nil {
		return
	}
	cAction := C.CString(action)
	defer C.free(unsafe.Pointer(cAction))
	var payloadPtr *C.char
	if len(payloadJSON) > 0 {
		payloadPtr = (*C.char)(unsafe.Pointer(&payloadJSON[0]))
	}
	C.nyadesk_invoke_file(
		cb,
		c.userData,
		C.uint64_t(sessionID),
		cAction,
		payloadPtr,
		C.int32_t(len(payloadJSON)),
	)
	runtime.KeepAlive(payloadJSON)
}

func lookupHandle(h int64) *engineHandle {
	handlesMu.RLock()
	handle := handles[h]
	handlesMu.RUnlock()
	return handle
}

func lookupEngine(h int64) *mobile.Engine {
	if handle := lookupHandle(h); handle != nil {
		return handle.engine
	}
	return nil
}

//export nyadesk_start
func nyadesk_start(
	configJSON *C.char,
	userData unsafe.Pointer,
	eventCB C.nyadesk_event_cb,
	videoCB C.nyadesk_video_cb,
	inputCB C.nyadesk_input_cb,
	errOut **C.char,
) C.int64_t {
	if errOut != nil {
		*errOut = nil
	}
	var cfg mobile.Config
	if configJSON != nil {
		if err := json.Unmarshal([]byte(C.GoString(configJSON)), &cfg); err != nil {
			if errOut != nil {
				*errOut = C.CString("invalid config JSON: " + err.Error())
			}
			return 0
		}
	}
	if cfg.Platform == "" {
		cfg.Platform = "android"
	}
	if cfg.FriendlyPlatform == "" {
		cfg.FriendlyPlatform = "Android"
	}
	cb := &cCallbacks{
		userData: userData,
		eventCB:  eventCB,
		videoCB:  videoCB,
		inputCB:  inputCB,
	}
	eng, err := mobile.Start(cfg, cb)
	if err != nil {
		if errOut != nil {
			*errOut = C.CString(err.Error())
		}
		return 0
	}
	h := nextHandle.Add(1)
	handlesMu.Lock()
	handles[h] = &engineHandle{engine: eng, cb: cb}
	handlesMu.Unlock()
	return C.int64_t(h)
}

//export nyadesk_stop
func nyadesk_stop(handle C.int64_t) {
	h := int64(handle)
	handlesMu.Lock()
	entry := handles[h]
	delete(handles, h)
	handlesMu.Unlock()
	if entry != nil {
		entry.engine.Close()
		// Close returns early when a callback is in flight (it must, so a
		// callback can close its own engine without deadlocking). Block the
		// host's stop thread until every dispatcher and callback has returned:
		// callers may free user_data or unload the library as soon as
		// nyadesk_stop returns. nyadesk_stop must not be called from inside a
		// callback.
		entry.engine.WaitClosed()
	}
}

// nyadesk_set_audio_callback registers the controller audio callback for an
// engine handle. It is a separate export so the existing nyadesk_start ABI
// stays untouched; Android may call it after nyadesk_start.
//
//export nyadesk_set_audio_callback
func nyadesk_set_audio_callback(handle C.int64_t, audioCB C.nyadesk_audio_cb) {
	entry := lookupHandle(int64(handle))
	if entry == nil {
		return
	}
	entry.cb.audioMu.Lock()
	entry.cb.audioCB = audioCB
	entry.cb.audioMu.Unlock()
}

// nyadesk_set_file_callback registers the controller file transfer callback for
// an engine handle. Separate from the audio callback so both can be set (or
// cleared) independently after nyadesk_start.
//
//export nyadesk_set_file_callback
func nyadesk_set_file_callback(handle C.int64_t, fileCB C.nyadesk_file_cb) {
	entry := lookupHandle(int64(handle))
	if entry == nil {
		return
	}
	entry.cb.fileMu.Lock()
	entry.cb.fileCB = fileCB
	entry.cb.fileMu.Unlock()
}

//export nyadesk_call
func nyadesk_call(handle C.int64_t, role *C.char, method *C.char, paramsJSON *C.char) *C.char {
	eng := lookupEngine(int64(handle))
	if eng == nil {
		return C.CString(`{"ok":false,"error":{"code":"DEVICE_OFFLINE","message":"engine not started"}}`)
	}
	var roleStr, methodStr string
	if role != nil {
		roleStr = C.GoString(role)
	}
	if method != nil {
		methodStr = C.GoString(method)
	}
	var params []byte
	if paramsJSON != nil {
		params = []byte(C.GoString(paramsJSON))
	} else {
		params = []byte("{}")
	}
	// Pass nil context so Engine.Call uses e.ctx and nyadesk_stop cancels in-flight RPCs.
	res := eng.CallJSON(nil, roleStr, methodStr, params)
	return C.CString(string(res))
}

//export nyadesk_send_video_frame
func nyadesk_send_video_frame(handle C.int64_t, data *C.uint8_t, length C.int32_t) C.int32_t {
	eng := lookupEngine(int64(handle))
	if eng == nil || data == nil || length <= 0 {
		return 0
	}
	// Validate the caller-declared size before allocating: a bogus length must
	// never trigger a multi-gigabyte GoBytes copy.
	if int(length) >= ipc.MaxFrame {
		return 0
	}
	frame := C.GoBytes(unsafe.Pointer(data), C.int(length))
	if eng.SendVideoFrameOwned(frame) {
		return 1
	}
	return 0
}

//export nyadesk_notify_video_dropped
func nyadesk_notify_video_dropped(handle C.int64_t, header *C.uint8_t, length C.int32_t) {
	eng := lookupEngine(int64(handle))
	if eng == nil || header == nil || length <= 0 {
		return
	}
	// Only the fixed header is consumed; cap the copy at its real size.
	n := int(length)
	if n > ipc.VideoHeader {
		n = ipc.VideoHeader
	}
	eng.NotifyVideoDropped(C.GoBytes(unsafe.Pointer(header), C.int(n)))
}

//export nyadesk_send_input
func nyadesk_send_input(handle C.int64_t, eventJSON *C.char, length C.int32_t) C.int32_t {
	eng := lookupEngine(int64(handle))
	if eng == nil || eventJSON == nil {
		return 0
	}
	var payload []byte
	if length < 0 {
		payload = []byte(C.GoString(eventJSON))
	} else if length > 0 {
		// Validate before allocating; control frames are capped at 64 KiB.
		if int(length) > ipc.MaxControl {
			return 0
		}
		payload = C.GoBytes(unsafe.Pointer(eventJSON), C.int(length))
	} else {
		return 0
	}
	if eng.SendInput(payload) {
		return 1
	}
	return 0
}

//export nyadesk_notify_network_changed
func nyadesk_notify_network_changed(handle C.int64_t) {
	if eng := lookupEngine(int64(handle)); eng != nil {
		eng.NotifyNetworkChanged()
	}
}

// nyadesk_file_send_begin starts a protocol.md §2.6 transfer on the active
// controller session. size is the exact byte count; sha256Hex is the 64-char
// lowercase/uppercase hex digest.
//
//export nyadesk_file_send_begin
func nyadesk_file_send_begin(handle C.int64_t, transferID, name *C.char, size C.uint64_t, sha256Hex *C.char) C.int32_t {
	eng := lookupEngine(int64(handle))
	if eng == nil || transferID == nil || name == nil || sha256Hex == nil {
		return 0
	}
	if eng.SendFileBegin(C.GoString(transferID), C.GoString(name), uint64(size), C.GoString(sha256Hex)) {
		return 1
	}
	return 0
}

// nyadesk_file_send_chunk writes one raw file chunk (at most 64 KiB) to the
// open file stream. Returns 0 if there is no streaming transfer or the write
// failed (the transfer is then aborted and the peer notified).
//
//export nyadesk_file_send_chunk
func nyadesk_file_send_chunk(handle C.int64_t, data *C.uint8_t, length C.int32_t) C.int32_t {
	eng := lookupEngine(int64(handle))
	if eng == nil || data == nil || length <= 0 {
		return 0
	}
	if int(length) > ipc.MaxFileChunk {
		return 0
	}
	chunk := C.GoBytes(unsafe.Pointer(data), C.int(length))
	if eng.SendFileChunk(chunk) {
		return 1
	}
	return 0
}

// nyadesk_file_send_end closes the send direction and waits for file_done.
//
//export nyadesk_file_send_end
func nyadesk_file_send_end(handle C.int64_t) C.int32_t {
	eng := lookupEngine(int64(handle))
	if eng != nil && eng.SendFileEnd() {
		return 1
	}
	return 0
}

// nyadesk_file_send_cancel aborts the active transfer and notifies the peer.
//
//export nyadesk_file_send_cancel
func nyadesk_file_send_cancel(handle C.int64_t) C.int32_t {
	eng := lookupEngine(int64(handle))
	if eng != nil && eng.SendFileCancel() {
		return 1
	}
	return 0
}

//export nyadesk_set_role_active
func nyadesk_set_role_active(handle C.int64_t, role *C.char, active C.int32_t) {
	if eng := lookupEngine(int64(handle)); eng != nil && role != nil {
		eng.SetRoleActive(C.GoString(role), active != 0)
	}
}

//export nyadesk_free
func nyadesk_free(ptr unsafe.Pointer) {
	if ptr != nil {
		C.free(ptr)
	}
}

func main() {}
