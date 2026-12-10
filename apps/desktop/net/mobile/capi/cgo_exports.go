// Package main builds the C-shared native library (libnyadesk_net.so) for
// Android/JNI via `go build -buildmode=c-shared ./mobile/capi`.
package main

/*
#include <stdint.h>
#include <stdlib.h>

typedef void (*nyadesk_event_cb)(void* user_data, const char* role, const char* event, const char* data_json, int32_t data_len);
typedef void (*nyadesk_video_cb)(void* user_data, const uint8_t* data, int32_t data_len);
typedef void (*nyadesk_input_cb)(void* user_data, const char* event_json, int32_t json_len);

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
	handles    = make(map[int64]*mobile.Engine)
	nextHandle atomic.Int64
)

type cCallbacks struct {
	userData unsafe.Pointer
	eventCB  C.nyadesk_event_cb
	videoCB  C.nyadesk_video_cb
	inputCB  C.nyadesk_input_cb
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

func lookupEngine(h int64) *mobile.Engine {
	handlesMu.RLock()
	eng := handles[h]
	handlesMu.RUnlock()
	return eng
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
	handles[h] = eng
	handlesMu.Unlock()
	return C.int64_t(h)
}

//export nyadesk_stop
func nyadesk_stop(handle C.int64_t) {
	h := int64(handle)
	handlesMu.Lock()
	eng := handles[h]
	delete(handles, h)
	handlesMu.Unlock()
	if eng != nil {
		eng.Close()
	}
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
