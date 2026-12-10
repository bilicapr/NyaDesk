#include <android/log.h>
#include <dlfcn.h>
#include <jni.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "nyadesk_net.h"

#define LOG_TAG "NyaDeskJNI"
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)

#define NYADESK_MAX_INSTANCES 16
#define NYADESK_VIDEO_HEADER_LEN 30

static JavaVM* g_vm = NULL;
static pthread_key_t g_detach_key;
static pthread_once_t g_key_once = PTHREAD_ONCE_INIT;

typedef struct {
    jlong id;
    jobject callback_ref;
    jmethodID on_event;
    jmethodID on_video;
    jmethodID on_input;
    int64_t go_handle;
    int refcount;
    int closing;
} jni_bridge_ctx;

// Mutex + condvar guarded instance table eliminating use-after-free when
// nativeStop races with concurrent JNI calls (sendVideoFrame/sendInput/call).
static pthread_mutex_t g_ctx_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_ctx_cond = PTHREAD_COND_INITIALIZER;
static jni_bridge_ctx* g_ctx_table[NYADESK_MAX_INSTANCES] = {0};
static jlong g_next_ctx_id = 1;

static jlong register_ctx(jni_bridge_ctx* ctx) {
    pthread_mutex_lock(&g_ctx_mu);
    for (int i = 0; i < NYADESK_MAX_INSTANCES; i++) {
        if (g_ctx_table[i] == NULL) {
            jlong id = g_next_ctx_id++;
            if (g_next_ctx_id <= 0) {
                g_next_ctx_id = 1;
            }
            ctx->id = id;
            g_ctx_table[i] = ctx;
            pthread_mutex_unlock(&g_ctx_mu);
            return id;
        }
    }
    pthread_mutex_unlock(&g_ctx_mu);
    return 0;
}

static jni_bridge_ctx* acquire_ctx(jlong id) {
    if (id <= 0) {
        return NULL;
    }
    pthread_mutex_lock(&g_ctx_mu);
    for (int i = 0; i < NYADESK_MAX_INSTANCES; i++) {
        jni_bridge_ctx* c = g_ctx_table[i];
        if (c != NULL && c->id == id) {
            if (c->closing) {
                pthread_mutex_unlock(&g_ctx_mu);
                return NULL;
            }
            c->refcount++;
            pthread_mutex_unlock(&g_ctx_mu);
            return c;
        }
    }
    pthread_mutex_unlock(&g_ctx_mu);
    return NULL;
}

static void release_ctx(jni_bridge_ctx* ctx) {
    if (ctx == NULL) {
        return;
    }
    pthread_mutex_lock(&g_ctx_mu);
    ctx->refcount--;
    if (ctx->refcount == 0 && ctx->closing) {
        pthread_cond_broadcast(&g_ctx_cond);
    }
    pthread_mutex_unlock(&g_ctx_mu);
}

static jni_bridge_ctx* detach_ctx_for_stop(jlong id) {
    if (id <= 0) {
        return NULL;
    }
    pthread_mutex_lock(&g_ctx_mu);
    for (int i = 0; i < NYADESK_MAX_INSTANCES; i++) {
        jni_bridge_ctx* c = g_ctx_table[i];
        if (c != NULL && c->id == id) {
            g_ctx_table[i] = NULL;
            c->closing = 1;
            pthread_mutex_unlock(&g_ctx_mu);
            return c;
        }
    }
    pthread_mutex_unlock(&g_ctx_mu);
    return NULL;
}

static void wait_ctx_drained(jni_bridge_ctx* ctx) {
    pthread_mutex_lock(&g_ctx_mu);
    while (ctx->refcount > 0) {
        pthread_cond_wait(&g_ctx_cond, &g_ctx_mu);
    }
    pthread_mutex_unlock(&g_ctx_mu);
}

// Function table supporting both direct link-time binding (when libnyadesk_net.so
// is present in jniLibs/<abi>/) and runtime dlopen fallback.
typedef int64_t (*fn_start)(char*, void*, nyadesk_event_cb, nyadesk_video_cb, nyadesk_input_cb, char**);
typedef void (*fn_stop)(int64_t);
typedef char* (*fn_call)(int64_t, char*, char*, char*);
typedef int32_t (*fn_send_video)(int64_t, uint8_t*, int32_t);
typedef int32_t (*fn_send_input)(int64_t, char*, int32_t);
typedef void (*fn_notify_net)(int64_t);
typedef void (*fn_set_role)(int64_t, char*, int32_t);
typedef void (*fn_notify_drop)(int64_t, uint8_t*, int32_t);
typedef void (*fn_free)(void*);

typedef struct {
    int loaded;
    void* dl_handle;
    fn_start start;
    fn_stop stop;
    fn_call call;
    fn_send_video send_video;
    fn_send_input send_input;
    fn_notify_net notify_net;
    fn_set_role set_role;
    fn_notify_drop notify_drop;
    fn_free free_mem;
} go_api_table;

static go_api_table g_api = {0};
static pthread_mutex_t g_api_mu = PTHREAD_MUTEX_INITIALIZER;

static int ensure_go_api_loaded(char* err_buf, size_t err_buf_len) {
    pthread_mutex_lock(&g_api_mu);
    if (g_api.loaded) {
        pthread_mutex_unlock(&g_api_mu);
        return 1;
    }

#if defined(NYADESK_LINKED_GO_NET) && NYADESK_LINKED_GO_NET
    g_api.start = nyadesk_start;
    g_api.stop = nyadesk_stop;
    g_api.call = nyadesk_call;
    g_api.send_video = nyadesk_send_video_frame;
    g_api.send_input = nyadesk_send_input;
    g_api.notify_net = nyadesk_notify_network_changed;
    g_api.set_role = nyadesk_set_role_active;
    g_api.notify_drop = nyadesk_notify_video_dropped;
    g_api.free_mem = nyadesk_free;
    g_api.loaded = 1;
    pthread_mutex_unlock(&g_api_mu);
    return 1;
#else
    void* handle = dlopen("libnyadesk_net.so", RTLD_NOW | RTLD_LOCAL);
    if (handle == NULL) {
        const char* dl_err = dlerror();
        if (err_buf != NULL && err_buf_len > 0) {
            snprintf(
                err_buf,
                err_buf_len,
                "Failed to load libnyadesk_net.so (%s). Run scripts/build-go-net to compile Go native libs.",
                dl_err ? dl_err : "unknown dlopen error"
            );
        }
        pthread_mutex_unlock(&g_api_mu);
        return 0;
    }

    g_api.dl_handle = handle;
    g_api.start = (fn_start)dlsym(handle, "nyadesk_start");
    g_api.stop = (fn_stop)dlsym(handle, "nyadesk_stop");
    g_api.call = (fn_call)dlsym(handle, "nyadesk_call");
    g_api.send_video = (fn_send_video)dlsym(handle, "nyadesk_send_video_frame");
    g_api.send_input = (fn_send_input)dlsym(handle, "nyadesk_send_input");
    g_api.notify_net = (fn_notify_net)dlsym(handle, "nyadesk_notify_network_changed");
    g_api.set_role = (fn_set_role)dlsym(handle, "nyadesk_set_role_active");
    g_api.notify_drop = (fn_notify_drop)dlsym(handle, "nyadesk_notify_video_dropped");
    g_api.free_mem = (fn_free)dlsym(handle, "nyadesk_free");

    if (!g_api.start || !g_api.stop || !g_api.call || !g_api.send_video ||
        !g_api.send_input || !g_api.notify_net || !g_api.set_role || !g_api.free_mem) {
        if (err_buf != NULL && err_buf_len > 0) {
            snprintf(err_buf, err_buf_len, "libnyadesk_net.so is missing required C ABI symbols");
        }
        dlclose(handle);
        memset(&g_api, 0, sizeof(g_api));
        pthread_mutex_unlock(&g_api_mu);
        return 0;
    }

    g_api.loaded = 1;
    pthread_mutex_unlock(&g_api_mu);
    return 1;
#endif
}

static void detach_jni_thread(void* arg) {
    (void)arg;
    if (g_vm != NULL) {
        (*g_vm)->DetachCurrentThread(g_vm);
    }
}

static void init_detach_key(void) {
    pthread_key_create(&g_detach_key, detach_jni_thread);
}

static JNIEnv* get_jni_env(void) {
    if (g_vm == NULL) {
        return NULL;
    }
    JNIEnv* env = NULL;
    jint status = (*g_vm)->GetEnv(g_vm, (void**)&env, JNI_VERSION_1_6);
    if (status == JNI_OK) {
        return env;
    }
    if (status == JNI_EDETACHED) {
        JavaVMAttachArgs args;
        args.version = JNI_VERSION_1_6;
        args.name = "nyadesk-go-cb";
        args.group = NULL;
        if ((*g_vm)->AttachCurrentThread(g_vm, &env, &args) == JNI_OK) {
            pthread_once(&g_key_once, init_detach_key);
            pthread_setspecific(g_detach_key, (void*)1);
            return env;
        }
        LOGE("AttachCurrentThread failed");
    }
    return NULL;
}

static void clear_exception_if_any(JNIEnv* env, const char* where) {
    if ((*env)->ExceptionCheck(env)) {
        LOGE("Uncaught Java exception in %s", where);
        (*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
    }
}

static void c_on_event(
    void* user_data,
    const char* role,
    const char* event,
    const char* data_json,
    int32_t data_len
) {
    jni_bridge_ctx* ctx = (jni_bridge_ctx*)user_data;
    if (ctx == NULL || ctx->callback_ref == NULL) {
        return;
    }
    JNIEnv* env = get_jni_env();
    if (env == NULL) {
        return;
    }

    jstring j_role = (*env)->NewStringUTF(env, role ? role : "");
    jstring j_event = (*env)->NewStringUTF(env, event ? event : "");
    jbyteArray j_data = (*env)->NewByteArray(env, data_len > 0 ? data_len : 0);
    if (j_data != NULL && data_json != NULL && data_len > 0) {
        (*env)->SetByteArrayRegion(env, j_data, 0, data_len, (const jbyte*)data_json);
    }

    if (j_role != NULL && j_event != NULL && j_data != NULL) {
        (*env)->CallVoidMethod(env, ctx->callback_ref, ctx->on_event, j_role, j_event, j_data);
        clear_exception_if_any(env, "onNativeEvent");
    }

    if (j_data != NULL) (*env)->DeleteLocalRef(env, j_data);
    if (j_event != NULL) (*env)->DeleteLocalRef(env, j_event);
    if (j_role != NULL) (*env)->DeleteLocalRef(env, j_role);
}

static void c_on_video(void* user_data, const uint8_t* data, int32_t data_len) {
    jni_bridge_ctx* ctx = (jni_bridge_ctx*)user_data;
    if (ctx == NULL || ctx->callback_ref == NULL || data == NULL || data_len <= 0) {
        return;
    }
    JNIEnv* env = get_jni_env();
    if (env == NULL) {
        return;
    }

    jbyteArray j_frame = (*env)->NewByteArray(env, data_len);
    if (j_frame == NULL) {
        clear_exception_if_any(env, "NewByteArray(video)");
        return;
    }
    (*env)->SetByteArrayRegion(env, j_frame, 0, data_len, (const jbyte*)data);
    (*env)->CallVoidMethod(env, ctx->callback_ref, ctx->on_video, j_frame);
    clear_exception_if_any(env, "onNativeVideoFrame");
    (*env)->DeleteLocalRef(env, j_frame);
}

static void c_on_input(void* user_data, const char* event_json, int32_t json_len) {
    jni_bridge_ctx* ctx = (jni_bridge_ctx*)user_data;
    if (ctx == NULL || ctx->callback_ref == NULL || event_json == NULL || json_len <= 0) {
        return;
    }
    JNIEnv* env = get_jni_env();
    if (env == NULL) {
        return;
    }

    jbyteArray j_input = (*env)->NewByteArray(env, json_len);
    if (j_input == NULL) {
        clear_exception_if_any(env, "NewByteArray(input)");
        return;
    }
    (*env)->SetByteArrayRegion(env, j_input, 0, json_len, (const jbyte*)event_json);
    (*env)->CallVoidMethod(env, ctx->callback_ref, ctx->on_input, j_input);
    clear_exception_if_any(env, "onNativeInputEvent");
    (*env)->DeleteLocalRef(env, j_input);
}

static void throw_runtime_exception(JNIEnv* env, const char* message) {
    jclass ex_cls = (*env)->FindClass(env, "java/lang/IllegalStateException");
    if (ex_cls != NULL) {
        (*env)->ThrowNew(env, ex_cls, message ? message : "Native NyaDesk error");
        (*env)->DeleteLocalRef(env, ex_cls);
    }
}

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM* vm, void* reserved) {
    (void)reserved;
    g_vm = vm;
    pthread_once(&g_key_once, init_detach_key);
    return JNI_VERSION_1_6;
}

JNIEXPORT jlong JNICALL
Java_com_nyadesk_android_net_NativeNetBridge_nativeStart(
    JNIEnv* env,
    jobject thiz,
    jbyteArray config_json_bytes,
    jobject callback_obj
) {
    (void)thiz;
    char load_err[256] = {0};
    if (!ensure_go_api_loaded(load_err, sizeof(load_err))) {
        throw_runtime_exception(env, load_err);
        return 0;
    }
    if (config_json_bytes == NULL || callback_obj == NULL) {
        throw_runtime_exception(env, "config_json_bytes and callback_obj are required");
        return 0;
    }

    jclass cb_cls = (*env)->GetObjectClass(env, callback_obj);
    if (cb_cls == NULL) {
        throw_runtime_exception(env, "Failed to resolve callback class");
        return 0;
    }
    jmethodID on_event = (*env)->GetMethodID(env, cb_cls, "onNativeEvent", "(Ljava/lang/String;Ljava/lang/String;[B)V");
    jmethodID on_video = (*env)->GetMethodID(env, cb_cls, "onNativeVideoFrame", "([B)V");
    jmethodID on_input = (*env)->GetMethodID(env, cb_cls, "onNativeInputEvent", "([B)V");
    (*env)->DeleteLocalRef(env, cb_cls);
    if (on_event == NULL || on_video == NULL || on_input == NULL) {
        clear_exception_if_any(env, "GetMethodID");
        throw_runtime_exception(env, "Missing native callback methods on callback object");
        return 0;
    }

    jni_bridge_ctx* ctx = (jni_bridge_ctx*)calloc(1, sizeof(jni_bridge_ctx));
    if (ctx == NULL) {
        throw_runtime_exception(env, "Out of native memory");
        return 0;
    }
    ctx->callback_ref = (*env)->NewGlobalRef(env, callback_obj);
    ctx->on_event = on_event;
    ctx->on_video = on_video;
    ctx->on_input = on_input;

    jsize cfg_len = (*env)->GetArrayLength(env, config_json_bytes);
    char* cfg_cstr = (char*)malloc((size_t)cfg_len + 1);
    if (cfg_cstr == NULL) {
        (*env)->DeleteGlobalRef(env, ctx->callback_ref);
        free(ctx);
        throw_runtime_exception(env, "Out of native memory");
        return 0;
    }
    if (cfg_len > 0) {
        (*env)->GetByteArrayRegion(env, config_json_bytes, 0, cfg_len, (jbyte*)cfg_cstr);
    }
    cfg_cstr[cfg_len] = '\0';

    char* err_out = NULL;
    int64_t handle = g_api.start(cfg_cstr, ctx, c_on_event, c_on_video, c_on_input, &err_out);
    free(cfg_cstr);

    if (handle == 0) {
        (*env)->DeleteGlobalRef(env, ctx->callback_ref);
        free(ctx);
        throw_runtime_exception(env, err_out ? err_out : "nyadesk_start failed");
        if (err_out != NULL) {
            g_api.free_mem(err_out);
        }
        return 0;
    }

    ctx->go_handle = handle;
    jlong ctx_id = register_ctx(ctx);
    if (ctx_id == 0) {
        g_api.stop(handle);
        (*env)->DeleteGlobalRef(env, ctx->callback_ref);
        free(ctx);
        throw_runtime_exception(env, "Too many active NyaDesk native instances");
        return 0;
    }

    LOGI("Started Go nyadesk-net engine id=%lld handle=%lld", (long long)ctx_id, (long long)handle);
    return ctx_id;
}

JNIEXPORT void JNICALL
Java_com_nyadesk_android_net_NativeNetBridge_nativeStop(JNIEnv* env, jobject thiz, jlong ctx_id) {
    (void)thiz;
    jni_bridge_ctx* ctx = detach_ctx_for_stop(ctx_id);
    if (ctx == NULL) {
        return;
    }
    if (g_api.loaded && ctx->go_handle != 0) {
        // Cancels e.ctx (unblocking any in-flight RPCs) and waits for all Go callback goroutines.
        g_api.stop(ctx->go_handle);
    }
    // Wait until any concurrent JNI threads holding ctx finish before freeing memory.
    wait_ctx_drained(ctx);
    if (ctx->callback_ref != NULL) {
        (*env)->DeleteGlobalRef(env, ctx->callback_ref);
    }
    free(ctx);
}

JNIEXPORT jbyteArray JNICALL
Java_com_nyadesk_android_net_NativeNetBridge_nativeCall(
    JNIEnv* env,
    jobject thiz,
    jlong ctx_id,
    jstring j_role,
    jstring j_method,
    jbyteArray j_params_bytes
) {
    (void)thiz;
    if (!g_api.loaded) {
        return NULL;
    }
    jni_bridge_ctx* ctx = acquire_ctx(ctx_id);
    if (ctx == NULL) {
        return NULL;
    }

    const char* role = j_role ? (*env)->GetStringUTFChars(env, j_role, NULL) : "";
    const char* method = j_method ? (*env)->GetStringUTFChars(env, j_method, NULL) : "";

    jsize p_len = j_params_bytes ? (*env)->GetArrayLength(env, j_params_bytes) : 0;
    char* params_cstr = (char*)malloc((size_t)p_len + 1);
    if (params_cstr == NULL) {
        if (j_role && role) (*env)->ReleaseStringUTFChars(env, j_role, role);
        if (j_method && method) (*env)->ReleaseStringUTFChars(env, j_method, method);
        release_ctx(ctx);
        return NULL;
    }
    if (p_len > 0) {
        (*env)->GetByteArrayRegion(env, j_params_bytes, 0, p_len, (jbyte*)params_cstr);
    }
    params_cstr[p_len] = '\0';

    char* resp = g_api.call(ctx->go_handle, (char*)role, (char*)method, params_cstr);

    free(params_cstr);
    if (j_role && role) (*env)->ReleaseStringUTFChars(env, j_role, role);
    if (j_method && method) (*env)->ReleaseStringUTFChars(env, j_method, method);
    release_ctx(ctx);

    if (resp == NULL) {
        return NULL;
    }
    jsize resp_len = (jsize)strlen(resp);
    jbyteArray out = (*env)->NewByteArray(env, resp_len);
    if (out != NULL && resp_len > 0) {
        (*env)->SetByteArrayRegion(env, out, 0, resp_len, (const jbyte*)resp);
    }
    g_api.free_mem(resp);
    return out;
}

JNIEXPORT jboolean JNICALL
Java_com_nyadesk_android_net_NativeNetBridge_nativeSendVideoFrame(
    JNIEnv* env,
    jobject thiz,
    jlong ctx_id,
    jbyteArray j_packet,
    jint offset,
    jint length
) {
    (void)thiz;
    if (!g_api.loaded || j_packet == NULL || offset < 0 || length <= 0) {
        return JNI_FALSE;
    }
    jni_bridge_ctx* ctx = acquire_ctx(ctx_id);
    if (ctx == NULL) {
        return JNI_FALSE;
    }
    jsize total_len = (*env)->GetArrayLength(env, j_packet);
    if (offset > total_len || length > total_len - offset) {
        release_ctx(ctx);
        return JNI_FALSE;
    }
    jbyte* elems = (*env)->GetByteArrayElements(env, j_packet, NULL);
    if (elems == NULL) {
        release_ctx(ctx);
        return JNI_FALSE;
    }
    int32_t ok = g_api.send_video(ctx->go_handle, (uint8_t*)(elems + offset), (int32_t)length);
    (*env)->ReleaseByteArrayElements(env, j_packet, elems, JNI_ABORT);
    release_ctx(ctx);
    return ok ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL
Java_com_nyadesk_android_net_NativeNetBridge_nativeSendVideoFrameDirect(
    JNIEnv* env,
    jobject thiz,
    jlong ctx_id,
    jobject direct_buffer,
    jint offset,
    jint length
) {
    (void)thiz;
    if (!g_api.loaded || direct_buffer == NULL || offset < 0 || length <= 0) {
        return JNI_FALSE;
    }
    jni_bridge_ctx* ctx = acquire_ctx(ctx_id);
    if (ctx == NULL) {
        return JNI_FALSE;
    }
    uint8_t* addr = (uint8_t*)(*env)->GetDirectBufferAddress(env, direct_buffer);
    jlong cap = (*env)->GetDirectBufferCapacity(env, direct_buffer);
    if (addr == NULL || cap <= 0 || (jlong)offset > cap || (jlong)length > cap - (jlong)offset) {
        release_ctx(ctx);
        return JNI_FALSE;
    }
    int32_t ok = g_api.send_video(ctx->go_handle, addr + offset, (int32_t)length);
    release_ctx(ctx);
    return ok ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jboolean JNICALL
Java_com_nyadesk_android_net_NativeNetBridge_nativeSendInput(
    JNIEnv* env,
    jobject thiz,
    jlong ctx_id,
    jbyteArray j_input_bytes
) {
    (void)thiz;
    if (!g_api.loaded || j_input_bytes == NULL) {
        return JNI_FALSE;
    }
    jsize len = (*env)->GetArrayLength(env, j_input_bytes);
    if (len <= 0) {
        return JNI_FALSE;
    }
    jni_bridge_ctx* ctx = acquire_ctx(ctx_id);
    if (ctx == NULL) {
        return JNI_FALSE;
    }
    jbyte* elems = (*env)->GetByteArrayElements(env, j_input_bytes, NULL);
    if (elems == NULL) {
        release_ctx(ctx);
        return JNI_FALSE;
    }
    int32_t ok = g_api.send_input(ctx->go_handle, (char*)elems, (int32_t)len);
    (*env)->ReleaseByteArrayElements(env, j_input_bytes, elems, JNI_ABORT);
    release_ctx(ctx);
    return ok ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT void JNICALL
Java_com_nyadesk_android_net_NativeNetBridge_nativeNotifyNetworkChanged(
    JNIEnv* env,
    jobject thiz,
    jlong ctx_id
) {
    (void)env;
    (void)thiz;
    if (!g_api.loaded) {
        return;
    }
    jni_bridge_ctx* ctx = acquire_ctx(ctx_id);
    if (ctx != NULL) {
        g_api.notify_net(ctx->go_handle);
        release_ctx(ctx);
    }
}

JNIEXPORT void JNICALL
Java_com_nyadesk_android_net_NativeNetBridge_nativeSetRoleActive(
    JNIEnv* env,
    jobject thiz,
    jlong ctx_id,
    jstring j_role,
    jboolean active
) {
    (void)thiz;
    if (!g_api.loaded || j_role == NULL) {
        return;
    }
    jni_bridge_ctx* ctx = acquire_ctx(ctx_id);
    if (ctx == NULL) {
        return;
    }
    const char* role = (*env)->GetStringUTFChars(env, j_role, NULL);
    if (role != NULL) {
        g_api.set_role(ctx->go_handle, (char*)role, active ? 1 : 0);
        (*env)->ReleaseStringUTFChars(env, j_role, role);
    }
    release_ctx(ctx);
}

JNIEXPORT void JNICALL
Java_com_nyadesk_android_net_NativeNetBridge_nativeNotifyVideoDropped(
    JNIEnv* env,
    jobject thiz,
    jlong ctx_id,
    jbyteArray j_header
) {
    (void)thiz;
    if (!g_api.loaded || g_api.notify_drop == NULL || j_header == NULL) {
        return;
    }
    jsize len = (*env)->GetArrayLength(env, j_header);
    if (len < NYADESK_VIDEO_HEADER_LEN) {
        return;
    }
    jni_bridge_ctx* ctx = acquire_ctx(ctx_id);
    if (ctx == NULL) {
        return;
    }
    // Only copy the 30-byte protocol header to avoid copying the entire NAL payload into Go.
    uint8_t hdr[NYADESK_VIDEO_HEADER_LEN];
    (*env)->GetByteArrayRegion(env, j_header, 0, NYADESK_VIDEO_HEADER_LEN, (jbyte*)hdr);
    g_api.notify_drop(ctx->go_handle, hdr, NYADESK_VIDEO_HEADER_LEN);
    release_ctx(ctx);
}
