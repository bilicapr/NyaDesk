#ifndef NYADESK_NET_H
#define NYADESK_NET_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*nyadesk_event_cb)(
    void* user_data,
    const char* role,
    const char* event,
    const char* data_json,
    int32_t data_len
);

typedef void (*nyadesk_video_cb)(
    void* user_data,
    const uint8_t* data,
    int32_t data_len
);

typedef void (*nyadesk_input_cb)(
    void* user_data,
    const char* event_json,
    int32_t json_len
);

typedef void (*nyadesk_audio_cb)(
    void* user_data,
    uint64_t session_id,
    const uint8_t* pcm,
    int32_t pcm_len,
    int32_t sample_rate,
    int32_t channels
);

typedef void (*nyadesk_file_cb)(
    void* user_data,
    uint64_t session_id,
    const char* action,
    const char* payload_json,
    int32_t payload_len
);

int64_t nyadesk_start(
    char* config_json,
    void* user_data,
    nyadesk_event_cb event_cb,
    nyadesk_video_cb video_cb,
    nyadesk_input_cb input_cb,
    char** err_out
);

void nyadesk_stop(int64_t handle);

char* nyadesk_call(
    int64_t handle,
    char* role,
    char* method,
    char* params_json
);

int32_t nyadesk_send_video_frame(
    int64_t handle,
    uint8_t* data,
    int32_t length
);

int32_t nyadesk_send_input(
    int64_t handle,
    char* event_json,
    int32_t length
);

void nyadesk_notify_network_changed(int64_t handle);

void nyadesk_set_role_active(int64_t handle, char* role, int32_t active);

void nyadesk_notify_video_dropped(int64_t handle, uint8_t* header, int32_t length);

void nyadesk_set_audio_callback(int64_t handle, nyadesk_audio_cb cb);

void nyadesk_set_file_callback(int64_t handle, nyadesk_file_cb cb);

int32_t nyadesk_file_send_begin(
    int64_t handle,
    char* transfer_id,
    char* name,
    uint64_t size,
    char* sha256_hex
);

int32_t nyadesk_file_send_chunk(
    int64_t handle,
    uint8_t* data,
    int32_t length
);

int32_t nyadesk_file_send_end(int64_t handle);

int32_t nyadesk_file_send_cancel(int64_t handle);

void nyadesk_free(void* ptr);

#ifdef __cplusplus
}
#endif

#endif // NYADESK_NET_H
