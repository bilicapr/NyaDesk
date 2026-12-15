// JNI surface for the Android client.
//
// The bridge lives in Go: libnyadesk_net.so is loaded straight from Kotlin via
// System.loadLibrary, exports JNI_OnLoad plus every
// Java_com_nyadesk_android_net_NativeNetBridge_* entry point, and talks to Java
// through the JNI function table. No hand-written .c file, no CMake target and
// no second shared library.
//
// Every helper below passes Java references as void* so the Go side can work
// with plain unsafe.Pointer instead of the dozen distinct cgo typedefs.
package main

/*
#include <jni.h>
#include <stdlib.h>

static inline void* nd_GetObjectClass(JNIEnv* e, void* o) { return (void*)(*e)->GetObjectClass(e, (jobject)o); }
static inline void* nd_GetMethodID(JNIEnv* e, void* c, const char* n, const char* s) { return (void*)(*e)->GetMethodID(e, (jclass)c, n, s); }
static inline void* nd_NewGlobalRef(JNIEnv* e, void* o) { return (void*)(*e)->NewGlobalRef(e, (jobject)o); }
static inline void nd_DeleteGlobalRef(JNIEnv* e, void* o) { (*e)->DeleteGlobalRef(e, (jobject)o); }
static inline void nd_DeleteLocalRef(JNIEnv* e, void* o) { (*e)->DeleteLocalRef(e, (jobject)o); }
static inline jsize nd_GetArrayLength(JNIEnv* e, void* a) { return (*e)->GetArrayLength(e, (jarray)a); }
static inline void nd_GetByteArrayRegion(JNIEnv* e, void* a, jsize off, jsize len, jbyte* buf) { (*e)->GetByteArrayRegion(e, (jbyteArray)a, off, len, buf); }
static inline void* nd_NewByteArray(JNIEnv* e, jsize len) { return (void*)(*e)->NewByteArray(e, len); }
static inline void nd_SetByteArrayRegion(JNIEnv* e, void* a, jsize off, jsize len, const jbyte* buf) { (*e)->SetByteArrayRegion(e, (jbyteArray)a, off, len, buf); }
static inline void* nd_NewStringUTF(JNIEnv* e, const char* s) { return (void*)(*e)->NewStringUTF(e, s); }
static inline jboolean nd_ExceptionCheck(JNIEnv* e) { return (*e)->ExceptionCheck(e); }
static inline void nd_ExceptionDescribe(JNIEnv* e) { (*e)->ExceptionDescribe(e); }
static inline void nd_ExceptionClear(JNIEnv* e) { (*e)->ExceptionClear(e); }
static inline void* nd_FindClass(JNIEnv* e, const char* n) { return (void*)(*e)->FindClass(e, n); }
static inline void nd_ThrowNew(JNIEnv* e, void* c, const char* m) { (*e)->ThrowNew(e, (jclass)c, m); }
static inline const char* nd_GetStringUTFChars(JNIEnv* e, void* s) { return (*e)->GetStringUTFChars(e, (jstring)s, NULL); }
static inline void nd_ReleaseStringUTFChars(JNIEnv* e, void* s, const char* c) { (*e)->ReleaseStringUTFChars(e, (jstring)s, c); }
static inline void* nd_GetDirectBufferAddress(JNIEnv* e, void* b) { return (*e)->GetDirectBufferAddress(e, (jobject)b); }
static inline jlong nd_GetDirectBufferCapacity(JNIEnv* e, void* b) { return (*e)->GetDirectBufferCapacity(e, (jobject)b); }

static inline void nd_CallVoidStr2Bytes(JNIEnv* e, void* o, void* m, void* a, void* b, void* c) {
	(*e)->CallVoidMethod(e, (jobject)o, (jmethodID)m, (jstring)a, (jstring)b, (jbyteArray)c);
}
static inline void nd_CallVoidBytes(JNIEnv* e, void* o, void* m, void* a) {
	(*e)->CallVoidMethod(e, (jobject)o, (jmethodID)m, (jbyteArray)a);
}
static inline void nd_CallVoidBytesIntInt(JNIEnv* e, void* o, void* m, void* a, jint b, jint c) {
	(*e)->CallVoidMethod(e, (jobject)o, (jmethodID)m, (jbyteArray)a, b, c);
}
static inline void nd_CallVoidLongStrBytes(JNIEnv* e, void* o, void* m, jlong a, void* b, void* c) {
	(*e)->CallVoidMethod(e, (jobject)o, (jmethodID)m, a, (jstring)b, (jbyteArray)c);
}

static inline jint nd_GetEnv(JavaVM* vm, void** env) { return (*vm)->GetEnv(vm, env, JNI_VERSION_1_6); }
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wincompatible-pointer-types"
static inline jint nd_AttachCurrentThread(JavaVM* vm, void** env) {
	JavaVMAttachArgs args;
	args.version = JNI_VERSION_1_6;
	args.name = (char*)"nyadesk-go-cb";
	args.group = NULL;
	return (*vm)->AttachCurrentThread(vm, env, &args);
}
static inline jint nd_DetachCurrentThread(JavaVM* vm) {
	return (*vm)->DetachCurrentThread(vm);
}
#pragma GCC diagnostic pop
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

const (
	jniOK     = 0
	maxJNICtx = 16
)

var (
	jniFalse = C.jboolean(0)
	jniTrue  = C.jboolean(1)

	jvmMu  sync.RWMutex
	jvmPtr unsafe.Pointer

	ctxMu    sync.RWMutex
	ctxTable = make(map[int64]*jniCtx, maxJNICtx)
	nextCtx  atomic.Int64
)

// jniCtx mirrors one running Engine plus the Java objects/method ids needed to
// push callbacks back across the boundary.
type jniCtx struct {
	mu     sync.RWMutex
	closed bool
	engine *mobile.Engine

	base  *jniCallback // Kotlin callback object: events, video, input
	audio *jniCallback
	file  *jniCallback
}

// jniCallback is one Java callback object pinned by a global ref plus the
// method ids used to invoke it. refs counts dispatches that are currently
// inside the JNI call; retired marks a callback that has been detached from
// its jniCtx. The global ref is deleted only when it is retired and no lease
// is outstanding, so replacing a callback or stopping the engine can never
// free a reference a push callback is still using.
type jniCallback struct {
	target  unsafe.Pointer // global ref to the Kotlin callback object
	method  unsafe.Pointer // audio / file entry point
	onEvent unsafe.Pointer // base object entry points
	onVideo unsafe.Pointer
	onInput unsafe.Pointer
	refs    int
	retired bool
}

// enterJVM returns a JNIEnv for the calling OS thread and whether this call
// had to attach the thread. The caller must pair attached=true with
// leaveJVM on the same OS thread (callbacks hold runtime.LockOSThread for the
// duration), so Go's thread reuse never leaves an attached native thread
// behind.
func enterJVM() (unsafe.Pointer, bool) {
	jvmMu.RLock()
	vm := (*C.JavaVM)(jvmPtr)
	jvmMu.RUnlock()
	if vm == nil {
		return nil, false
	}
	var e unsafe.Pointer
	if C.nd_GetEnv(vm, (*unsafe.Pointer)(unsafe.Pointer(&e))) == jniOK {
		return e, false
	}
	if C.nd_AttachCurrentThread(vm, (*unsafe.Pointer)(unsafe.Pointer(&e))) == jniOK {
		return e, true
	}
	return nil, false
}

// leaveJVM detaches a thread that enterJVM attached. It is a no-op when the
// thread was already attached by someone else (a Java thread calling in).
func leaveJVM(attached bool) {
	if !attached {
		return
	}
	jvmMu.RLock()
	vm := (*C.JavaVM)(jvmPtr)
	jvmMu.RUnlock()
	if vm != nil {
		C.nd_DetachCurrentThread(vm)
	}
}

func clearException(e unsafe.Pointer, where string) {
	if e == nil || C.nd_ExceptionCheck((*C.JNIEnv)(e)) == 0 {
		return
	}
	C.nd_ExceptionDescribe((*C.JNIEnv)(e))
	C.nd_ExceptionClear((*C.JNIEnv)(e))
	_ = where
}

func throwIllegalState(e unsafe.Pointer, message string) {
	if e == nil {
		return
	}
	name := C.CString("java/lang/IllegalStateException")
	cls := C.nd_FindClass((*C.JNIEnv)(e), name)
	C.free(unsafe.Pointer(name))
	if cls == nil {
		return
	}
	msg := C.CString(message)
	C.nd_ThrowNew((*C.JNIEnv)(e), cls, msg)
	C.free(unsafe.Pointer(msg))
	C.nd_DeleteLocalRef((*C.JNIEnv)(e), cls)
}

func newStringUTF(e unsafe.Pointer, s string) unsafe.Pointer {
	c := C.CString(s)
	defer C.free(unsafe.Pointer(c))
	return C.nd_NewStringUTF((*C.JNIEnv)(e), c)
}

// bytesArray copies b into a fresh Java byte[]; nil b yields a zero-length
// array so Kotlin never has to null-check payloads.
func bytesArray(e unsafe.Pointer, b []byte) unsafe.Pointer {
	arr := C.nd_NewByteArray((*C.JNIEnv)(e), C.jsize(len(b)))
	if arr == nil || len(b) == 0 {
		return arr
	}
	C.nd_SetByteArrayRegion((*C.JNIEnv)(e), arr, 0, C.jsize(len(b)), (*C.jbyte)(unsafe.Pointer(&b[0])))
	return arr
}

func readBytes(e unsafe.Pointer, arr unsafe.Pointer) []byte {
	if e == nil || arr == nil {
		return nil
	}
	n := int(C.nd_GetArrayLength((*C.JNIEnv)(e), arr))
	if n <= 0 {
		return nil
	}
	buf := make([]byte, n)
	C.nd_GetByteArrayRegion((*C.JNIEnv)(e), arr, 0, C.jsize(n), (*C.jbyte)(unsafe.Pointer(&buf[0])))
	return buf
}

// ---------------------------------------------------------------------------
// mobile.Callbacks — Go → Java push paths
// ---------------------------------------------------------------------------

func (c *jniCtx) live() bool {
	c.mu.RLock()
	ok := !c.closed
	c.mu.RUnlock()
	return ok
}

// lease takes a reference-counted lease on the callback in slot. It returns
// nil once the context is closed (nativeStop already began) or the slot is
// empty, so a dispatch that starts after stop can never touch a Java
// reference that is about to be deleted.
func (c *jniCtx) lease(slot **jniCallback) *jniCallback {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed || *slot == nil {
		return nil
	}
	(*slot).refs++
	return *slot
}

// release drops a lease taken by lease. When the callback was retired while
// this dispatch was in flight and it was the last lease, the returned global
// ref must be deleted by the caller on a thread that has a JNIEnv.
func (c *jniCtx) release(cb *jniCallback) unsafe.Pointer {
	if cb == nil {
		return nil
	}
	c.mu.Lock()
	cb.refs--
	var drop unsafe.Pointer
	if cb.retired && cb.refs == 0 {
		drop = cb.target
		cb.target = nil
	}
	c.mu.Unlock()
	return drop
}

// endCallback releases a lease taken by lease and deletes the Java global ref
// when the callback was retired during the dispatch. e must be the JNIEnv of
// the calling thread; if the thread could not attach there is no safe way to
// delete the ref, so it is left to the GC rather than risking a crash.
func (c *jniCtx) endCallback(e unsafe.Pointer, cb *jniCallback) {
	if drop := c.release(cb); drop != nil && e != nil {
		C.nd_DeleteGlobalRef((*C.JNIEnv)(e), drop)
	}
}

// retire detaches the callback in slot and returns its global ref when no
// dispatch holds a lease any more. Otherwise the last endCallback deletes it.
func (c *jniCtx) retire(slot **jniCallback) unsafe.Pointer {
	c.mu.Lock()
	cb := *slot
	*slot = nil
	var drop unsafe.Pointer
	if cb != nil {
		cb.retired = true
		if cb.refs == 0 {
			drop = cb.target
			cb.target = nil
		}
	}
	c.mu.Unlock()
	return drop
}

func deleteGlobalRef(e unsafe.Pointer, ref unsafe.Pointer) {
	if ref != nil && e != nil {
		C.nd_DeleteGlobalRef((*C.JNIEnv)(e), ref)
	}
}

// Each push callback below leases its Java callback object, owns the JVM
// attachment of the calling OS thread for the duration of the dispatch, and
// returns the lease before detaching. The dispatchers are ordinary Go
// goroutines, so the thread is locked for the whole attach -> call -> detach
// window; nothing is kept attached after the callback returns.
func (c *jniCtx) OnEvent(role, event string, dataJSON []byte) {
	cb := c.lease(&c.base)
	if cb == nil {
		return
	}
	runtime.LockOSThread()
	e, attached := enterJVM()
	if e == nil {
		c.endCallback(nil, cb)
		runtime.UnlockOSThread()
		return
	}
	defer func() {
		c.endCallback(e, cb)
		leaveJVM(attached)
		runtime.UnlockOSThread()
	}()
	jRole := newStringUTF(e, role)
	jEvent := newStringUTF(e, event)
	jData := bytesArray(e, dataJSON)
	if jRole != nil && jEvent != nil && jData != nil {
		C.nd_CallVoidStr2Bytes((*C.JNIEnv)(e), cb.target, cb.onEvent, jRole, jEvent, jData)
		clearException(e, "onNativeEvent")
	} else {
		// NewStringUTF/NewByteArray can leave an OutOfMemoryError pending;
		// clear it so later JNI calls on this thread are not poisoned.
		clearException(e, "onNativeEvent allocation")
	}
	if jData != nil {
		C.nd_DeleteLocalRef((*C.JNIEnv)(e), jData)
	}
	if jEvent != nil {
		C.nd_DeleteLocalRef((*C.JNIEnv)(e), jEvent)
	}
	if jRole != nil {
		C.nd_DeleteLocalRef((*C.JNIEnv)(e), jRole)
	}
}

func (c *jniCtx) OnVideoFrame(frame []byte) {
	if len(frame) == 0 {
		return
	}
	cb := c.lease(&c.base)
	if cb == nil {
		return
	}
	runtime.LockOSThread()
	e, attached := enterJVM()
	if e == nil {
		c.endCallback(nil, cb)
		runtime.UnlockOSThread()
		return
	}
	defer func() {
		c.endCallback(e, cb)
		leaveJVM(attached)
		runtime.UnlockOSThread()
	}()
	arr := bytesArray(e, frame)
	if arr == nil {
		clearException(e, "NewByteArray(video)")
		return
	}
	C.nd_CallVoidBytes((*C.JNIEnv)(e), cb.target, cb.onVideo, arr)
	clearException(e, "onNativeVideoFrame")
	C.nd_DeleteLocalRef((*C.JNIEnv)(e), arr)
}

func (c *jniCtx) OnInputEvent(eventJSON []byte) {
	if len(eventJSON) == 0 {
		return
	}
	cb := c.lease(&c.base)
	if cb == nil {
		return
	}
	runtime.LockOSThread()
	e, attached := enterJVM()
	if e == nil {
		c.endCallback(nil, cb)
		runtime.UnlockOSThread()
		return
	}
	defer func() {
		c.endCallback(e, cb)
		leaveJVM(attached)
		runtime.UnlockOSThread()
	}()
	arr := bytesArray(e, eventJSON)
	if arr == nil {
		clearException(e, "NewByteArray(input)")
		return
	}
	C.nd_CallVoidBytes((*C.JNIEnv)(e), cb.target, cb.onInput, arr)
	clearException(e, "onNativeInputEvent")
	C.nd_DeleteLocalRef((*C.JNIEnv)(e), arr)
}

func (c *jniCtx) OnAudio(_ uint64, pcm []byte, sampleRate, channels int) {
	if len(pcm) == 0 {
		return
	}
	cb := c.lease(&c.audio)
	if cb == nil {
		return
	}
	runtime.LockOSThread()
	e, attached := enterJVM()
	if e == nil {
		c.endCallback(nil, cb)
		runtime.UnlockOSThread()
		return
	}
	defer func() {
		c.endCallback(e, cb)
		leaveJVM(attached)
		runtime.UnlockOSThread()
	}()
	arr := bytesArray(e, pcm)
	if arr == nil {
		clearException(e, "NewByteArray(audio)")
		return
	}
	C.nd_CallVoidBytesIntInt((*C.JNIEnv)(e), cb.target, cb.method, arr, C.jint(sampleRate), C.jint(channels))
	clearException(e, "onNativeAudio")
	C.nd_DeleteLocalRef((*C.JNIEnv)(e), arr)
}

func (c *jniCtx) OnFileEvent(sessionID uint64, action string, payloadJSON []byte) {
	cb := c.lease(&c.file)
	if cb == nil {
		return
	}
	runtime.LockOSThread()
	e, attached := enterJVM()
	if e == nil {
		c.endCallback(nil, cb)
		runtime.UnlockOSThread()
		return
	}
	defer func() {
		c.endCallback(e, cb)
		leaveJVM(attached)
		runtime.UnlockOSThread()
	}()
	jAction := newStringUTF(e, action)
	jPayload := bytesArray(e, payloadJSON)
	if jAction != nil && jPayload != nil {
		C.nd_CallVoidLongStrBytes((*C.JNIEnv)(e), cb.target, cb.method, C.jlong(sessionID), jAction, jPayload)
		clearException(e, "onNativeFileEvent")
	} else {
		clearException(e, "onNativeFileEvent allocation")
	}
	if jPayload != nil {
		C.nd_DeleteLocalRef((*C.JNIEnv)(e), jPayload)
	}
	if jAction != nil {
		C.nd_DeleteLocalRef((*C.JNIEnv)(e), jAction)
	}
}

// ---------------------------------------------------------------------------
// context registry
// ---------------------------------------------------------------------------

func registerCtx(c *jniCtx) int64 {
	ctxMu.Lock()
	defer ctxMu.Unlock()
	if len(ctxTable) >= maxJNICtx {
		return 0
	}
	id := nextCtx.Add(1)
	if id <= 0 {
		nextCtx.Store(1)
		id = 1
	}
	ctxTable[id] = c
	return id
}

func acquireCtx(id int64) *jniCtx {
	if id <= 0 {
		return nil
	}
	ctxMu.RLock()
	c := ctxTable[id]
	ctxMu.RUnlock()
	if c == nil || !c.live() {
		return nil
	}
	return c
}

func detachCtx(id int64) *jniCtx {
	if id <= 0 {
		return nil
	}
	ctxMu.Lock()
	c, ok := ctxTable[id]
	if ok {
		delete(ctxTable, id)
	}
	ctxMu.Unlock()
	if !ok || c == nil {
		return nil
	}
	c.mu.Lock()
	c.closed = true
	c.mu.Unlock()
	return c
}

func methodID(e unsafe.Pointer, obj unsafe.Pointer, name, sig string) unsafe.Pointer {
	cls := C.nd_GetObjectClass((*C.JNIEnv)(e), obj)
	if cls == nil {
		clearException(e, "GetObjectClass")
		return nil
	}
	cName := C.CString(name)
	cSig := C.CString(sig)
	mid := C.nd_GetMethodID((*C.JNIEnv)(e), cls, cName, cSig)
	C.free(unsafe.Pointer(cName))
	C.free(unsafe.Pointer(cSig))
	C.nd_DeleteLocalRef((*C.JNIEnv)(e), cls)
	return mid
}

// ---------------------------------------------------------------------------
// JNI entry points
// ---------------------------------------------------------------------------

//export JNI_OnLoad
func JNI_OnLoad(vm *C.JavaVM, reserved unsafe.Pointer) C.jint {
	jvmMu.Lock()
	jvmPtr = unsafe.Pointer(vm)
	jvmMu.Unlock()
	return C.JNI_VERSION_1_6
}

//export Java_com_nyadesk_android_net_NativeNetBridge_nativeStart
func Java_com_nyadesk_android_net_NativeNetBridge_nativeStart(
	jenv *C.JNIEnv, thiz C.jobject, configJSON C.jbyteArray, callback C.jobject,
) C.jlong {
	e := unsafe.Pointer(jenv)
	if unsafe.Pointer(callback) == nil {
		throwIllegalState(e, "callback object is required")
		return 0
	}
	cbObj := unsafe.Pointer(callback)
	cb := C.nd_NewGlobalRef((*C.JNIEnv)(e), cbObj)
	if cb == nil {
		throwIllegalState(e, "failed to pin the callback object")
		return 0
	}
	base := &jniCallback{target: cb}
	base.onEvent = methodID(e, cb, "onNativeEvent", "(Ljava/lang/String;Ljava/lang/String;[B)V")
	base.onVideo = methodID(e, cb, "onNativeVideoFrame", "([B)V")
	base.onInput = methodID(e, cb, "onNativeInputEvent", "([B)V")
	if base.onEvent == nil || base.onVideo == nil || base.onInput == nil {
		C.nd_DeleteGlobalRef((*C.JNIEnv)(e), cb)
		throwIllegalState(e, "missing native callback methods on the callback object")
		return 0
	}
	c := &jniCtx{base: base}

	var cfg mobile.Config
	if raw := readBytes(e, unsafe.Pointer(configJSON)); len(raw) > 0 {
		if err := json.Unmarshal(raw, &cfg); err != nil {
			C.nd_DeleteGlobalRef((*C.JNIEnv)(e), cb)
			throwIllegalState(e, "invalid config JSON: "+err.Error())
			return 0
		}
	}
	if cfg.Platform == "" {
		cfg.Platform = "android"
	}
	if cfg.FriendlyPlatform == "" {
		cfg.FriendlyPlatform = "Android"
	}

	eng, err := mobile.Start(cfg, c)
	if err != nil {
		C.nd_DeleteGlobalRef((*C.JNIEnv)(e), cb)
		throwIllegalState(e, err.Error())
		return 0
	}
	c.engine = eng

	id := registerCtx(c)
	if id == 0 {
		eng.Close()
		// Start may already have dispatchers calling back into the Java
		// callback object; wait for them before dropping its global ref.
		eng.WaitClosed()
		C.nd_DeleteGlobalRef((*C.JNIEnv)(e), cb)
		throwIllegalState(e, "too many active NyaDesk native instances")
		return 0
	}
	return C.jlong(id)
}

//export Java_com_nyadesk_android_net_NativeNetBridge_nativeStop
func Java_com_nyadesk_android_net_NativeNetBridge_nativeStop(jenv *C.JNIEnv, thiz C.jobject, ctxID C.jlong) {
	e := unsafe.Pointer(jenv)
	c := detachCtx(int64(ctxID))
	if c == nil {
		return
	}
	if c.engine != nil {
		c.engine.Close()
		// Close completes asynchronously when a callback is in flight. Wait
		// for every dispatcher to return before releasing the Java references
		// those callbacks use. This is the host's stop thread, never a
		// callback itself, so the wait cannot deadlock.
		c.engine.WaitClosed()
	}
	// All callbacks have returned, so no lease can be outstanding; retire
	// still returns the refs defensively and endCallback would delete a ref
	// that was somehow still leased.
	audio := c.retire(&c.audio)
	file := c.retire(&c.file)
	base := c.retire(&c.base)
	deleteGlobalRef(e, audio)
	deleteGlobalRef(e, file)
	deleteGlobalRef(e, base)
}

//export Java_com_nyadesk_android_net_NativeNetBridge_nativeSetAudioCallback
func Java_com_nyadesk_android_net_NativeNetBridge_nativeSetAudioCallback(
	jenv *C.JNIEnv, thiz C.jobject, ctxID C.jlong, audio C.jobject,
) {
	e := unsafe.Pointer(jenv)
	c := acquireCtx(int64(ctxID))
	if c == nil {
		return
	}
	var next *jniCallback
	if obj := unsafe.Pointer(audio); obj != nil {
		mid := methodID(e, obj, "onNativeAudio", "([BII)V")
		if mid == nil {
			return
		}
		ref := C.nd_NewGlobalRef((*C.JNIEnv)(e), obj)
		if ref == nil {
			clearException(e, "NewGlobalRef(audio)")
			return
		}
		next = &jniCallback{target: ref, method: mid}
	}
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		if next != nil {
			C.nd_DeleteGlobalRef((*C.JNIEnv)(e), next.target)
		}
		return
	}
	old := c.audio
	c.audio = next
	var drop unsafe.Pointer
	if old != nil {
		old.retired = true
		if old.refs == 0 {
			drop = old.target
			old.target = nil
		}
	}
	c.mu.Unlock()
	// old may still be leased by an OnAudio dispatch; in that case the last
	// endCallback deletes the global ref once the Java call has returned.
	deleteGlobalRef(e, drop)
}

//export Java_com_nyadesk_android_net_NativeNetBridge_nativeSetFileCallback
func Java_com_nyadesk_android_net_NativeNetBridge_nativeSetFileCallback(
	jenv *C.JNIEnv, thiz C.jobject, ctxID C.jlong, file C.jobject,
) {
	e := unsafe.Pointer(jenv)
	c := acquireCtx(int64(ctxID))
	if c == nil {
		return
	}
	var next *jniCallback
	if obj := unsafe.Pointer(file); obj != nil {
		mid := methodID(e, obj, "onNativeFileEvent", "(JLjava/lang/String;[B)V")
		if mid == nil {
			return
		}
		ref := C.nd_NewGlobalRef((*C.JNIEnv)(e), obj)
		if ref == nil {
			clearException(e, "NewGlobalRef(file)")
			return
		}
		next = &jniCallback{target: ref, method: mid}
	}
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		if next != nil {
			C.nd_DeleteGlobalRef((*C.JNIEnv)(e), next.target)
		}
		return
	}
	old := c.file
	c.file = next
	var drop unsafe.Pointer
	if old != nil {
		old.retired = true
		if old.refs == 0 {
			drop = old.target
			old.target = nil
		}
	}
	c.mu.Unlock()
	// old may still be leased by an OnFileEvent dispatch; in that case the
	// last endCallback deletes the global ref once the Java call has returned.
	deleteGlobalRef(e, drop)
}

//export Java_com_nyadesk_android_net_NativeNetBridge_nativeCall
func Java_com_nyadesk_android_net_NativeNetBridge_nativeCall(
	jenv *C.JNIEnv, thiz C.jobject, ctxID C.jlong, jRole C.jstring, jMethod C.jstring, params C.jbyteArray,
) unsafe.Pointer {
	e := unsafe.Pointer(jenv)
	c := acquireCtx(int64(ctxID))
	if c == nil || c.engine == nil {
		return nil
	}
	role := getUTF(e, unsafe.Pointer(jRole))
	method := getUTF(e, unsafe.Pointer(jMethod))
	payload := readBytes(e, unsafe.Pointer(params))
	if len(payload) == 0 {
		payload = []byte("{}")
	}
	res := c.engine.CallJSON(nil, role, method, payload)
	if len(res) == 0 {
		return nil
	}
	out := bytesArray(e, res)
	clearException(e, "nativeCall")
	return out
}

func getUTF(e unsafe.Pointer, s unsafe.Pointer) string {
	if e == nil || s == nil {
		return ""
	}
	chars := C.nd_GetStringUTFChars((*C.JNIEnv)(e), s)
	if chars == nil {
		return ""
	}
	defer C.nd_ReleaseStringUTFChars((*C.JNIEnv)(e), s, chars)
	return C.GoString(chars)
}

//export Java_com_nyadesk_android_net_NativeNetBridge_nativeSendVideoFrame
func Java_com_nyadesk_android_net_NativeNetBridge_nativeSendVideoFrame(
	jenv *C.JNIEnv, thiz C.jobject, ctxID C.jlong, packet C.jbyteArray, offset C.jint, length C.jint,
) C.jboolean {
	e := unsafe.Pointer(jenv)
	c := acquireCtx(int64(ctxID))
	arr := unsafe.Pointer(packet)
	if c == nil || c.engine == nil || arr == nil || offset < 0 || length <= 0 {
		return jniFalse
	}
	total := int(C.nd_GetArrayLength((*C.JNIEnv)(e), arr))
	off, n := int(offset), int(length)
	if off > total || n > total-off || n >= ipc.MaxFrame {
		return jniFalse
	}
	frame := make([]byte, n)
	C.nd_GetByteArrayRegion((*C.JNIEnv)(e), arr, C.jsize(off), C.jsize(n), (*C.jbyte)(unsafe.Pointer(&frame[0])))
	if c.engine.SendVideoFrameOwned(frame) {
		return jniTrue
	}
	return jniFalse
}

//export Java_com_nyadesk_android_net_NativeNetBridge_nativeSendVideoFrameDirect
func Java_com_nyadesk_android_net_NativeNetBridge_nativeSendVideoFrameDirect(
	jenv *C.JNIEnv, thiz C.jobject, ctxID C.jlong, buffer C.jobject, offset C.jint, length C.jint,
) C.jboolean {
	e := unsafe.Pointer(jenv)
	c := acquireCtx(int64(ctxID))
	buf := unsafe.Pointer(buffer)
	if c == nil || c.engine == nil || buf == nil || offset < 0 || length <= 0 {
		return jniFalse
	}
	addr := C.nd_GetDirectBufferAddress((*C.JNIEnv)(e), buf)
	limit := int64(C.nd_GetDirectBufferCapacity((*C.JNIEnv)(e), buf))
	off, n := int64(offset), int64(length)
	if addr == nil || limit <= 0 || off > limit || n > limit-off || n >= int64(ipc.MaxFrame) {
		return jniFalse
	}
	base := unsafe.Slice((*byte)(addr), limit)
	frame := make([]byte, n)
	copy(frame, base[off:off+n])
	if c.engine.SendVideoFrameOwned(frame) {
		return jniTrue
	}
	return jniFalse
}

//export Java_com_nyadesk_android_net_NativeNetBridge_nativeSendInput
func Java_com_nyadesk_android_net_NativeNetBridge_nativeSendInput(
	jenv *C.JNIEnv, thiz C.jobject, ctxID C.jlong, input C.jbyteArray,
) C.jboolean {
	e := unsafe.Pointer(jenv)
	c := acquireCtx(int64(ctxID))
	if c == nil || c.engine == nil {
		return jniFalse
	}
	payload := readBytes(e, unsafe.Pointer(input))
	if len(payload) == 0 || len(payload) > ipc.MaxControl {
		return jniFalse
	}
	if c.engine.SendInput(payload) {
		return jniTrue
	}
	return jniFalse
}

//export Java_com_nyadesk_android_net_NativeNetBridge_nativeNotifyNetworkChanged
func Java_com_nyadesk_android_net_NativeNetBridge_nativeNotifyNetworkChanged(
	jenv *C.JNIEnv, thiz C.jobject, ctxID C.jlong,
) {
	if c := acquireCtx(int64(ctxID)); c != nil && c.engine != nil {
		c.engine.NotifyNetworkChanged()
	}
}

//export Java_com_nyadesk_android_net_NativeNetBridge_nativeSetRoleActive
func Java_com_nyadesk_android_net_NativeNetBridge_nativeSetRoleActive(
	jenv *C.JNIEnv, thiz C.jobject, ctxID C.jlong, jRole C.jstring, active C.jboolean,
) {
	c := acquireCtx(int64(ctxID))
	if c == nil || c.engine == nil {
		return
	}
	role := getUTF(unsafe.Pointer(jenv), unsafe.Pointer(jRole))
	if role == "" {
		return
	}
	c.engine.SetRoleActive(role, active != 0)
}

//export Java_com_nyadesk_android_net_NativeNetBridge_nativeNotifyVideoDropped
func Java_com_nyadesk_android_net_NativeNetBridge_nativeNotifyVideoDropped(
	jenv *C.JNIEnv, thiz C.jobject, ctxID C.jlong, header C.jbyteArray,
) {
	e := unsafe.Pointer(jenv)
	c := acquireCtx(int64(ctxID))
	arr := unsafe.Pointer(header)
	if c == nil || c.engine == nil || arr == nil {
		return
	}
	if int(C.nd_GetArrayLength((*C.JNIEnv)(e), arr)) < ipc.VideoHeader {
		return
	}
	hdr := make([]byte, ipc.VideoHeader)
	C.nd_GetByteArrayRegion((*C.JNIEnv)(e), arr, 0, C.jsize(ipc.VideoHeader), (*C.jbyte)(unsafe.Pointer(&hdr[0])))
	c.engine.NotifyVideoDropped(hdr)
}

//export Java_com_nyadesk_android_net_NativeNetBridge_nativeFileSendBegin
func Java_com_nyadesk_android_net_NativeNetBridge_nativeFileSendBegin(
	jenv *C.JNIEnv, thiz C.jobject, ctxID C.jlong, jTransferID C.jbyteArray, jName C.jbyteArray,
	jSize C.jlong, jSHA256 C.jbyteArray,
) C.jboolean {
	e := unsafe.Pointer(jenv)
	c := acquireCtx(int64(ctxID))
	if c == nil || c.engine == nil || jSize <= 0 {
		return jniFalse
	}
	transferID := string(readBytes(e, unsafe.Pointer(jTransferID)))
	name := string(readBytes(e, unsafe.Pointer(jName)))
	sha := string(readBytes(e, unsafe.Pointer(jSHA256)))
	if transferID == "" || name == "" || sha == "" {
		return jniFalse
	}
	if c.engine.SendFileBegin(transferID, name, uint64(jSize), sha) {
		return jniTrue
	}
	return jniFalse
}

//export Java_com_nyadesk_android_net_NativeNetBridge_nativeFileSendChunk
func Java_com_nyadesk_android_net_NativeNetBridge_nativeFileSendChunk(
	jenv *C.JNIEnv, thiz C.jobject, ctxID C.jlong, data C.jbyteArray, length C.jint,
) C.jboolean {
	e := unsafe.Pointer(jenv)
	c := acquireCtx(int64(ctxID))
	arr := unsafe.Pointer(data)
	if c == nil || c.engine == nil || arr == nil || length <= 0 {
		return jniFalse
	}
	total := int(C.nd_GetArrayLength((*C.JNIEnv)(e), arr))
	n := int(length)
	if n > total || n > ipc.MaxFileChunk {
		return jniFalse
	}
	chunk := make([]byte, n)
	C.nd_GetByteArrayRegion((*C.JNIEnv)(e), arr, 0, C.jsize(n), (*C.jbyte)(unsafe.Pointer(&chunk[0])))
	if c.engine.SendFileChunk(chunk) {
		return jniTrue
	}
	return jniFalse
}

//export Java_com_nyadesk_android_net_NativeNetBridge_nativeFileSendEnd
func Java_com_nyadesk_android_net_NativeNetBridge_nativeFileSendEnd(
	jenv *C.JNIEnv, thiz C.jobject, ctxID C.jlong,
) C.jboolean {
	c := acquireCtx(int64(ctxID))
	if c != nil && c.engine != nil && c.engine.SendFileEnd() {
		return jniTrue
	}
	return jniFalse
}

//export Java_com_nyadesk_android_net_NativeNetBridge_nativeFileSendCancel
func Java_com_nyadesk_android_net_NativeNetBridge_nativeFileSendCancel(
	jenv *C.JNIEnv, thiz C.jobject, ctxID C.jlong,
) C.jboolean {
	c := acquireCtx(int64(ctxID))
	if c != nil && c.engine != nil && c.engine.SendFileCancel() {
		return jniTrue
	}
	return jniFalse
}
