#ifndef NYADESK_CORE_H
#define NYADESK_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Returns a NUL-terminated static version string. Owned by Rust; never free. */
const char *nyadesk_core_version(void);

/* UTF-8 error or NULL, valid on this thread until the next create/decode call. */
const char *nyadesk_core_last_error(void);

typedef struct NyadeskDecoder NyadeskDecoder;
typedef struct NyadeskDecodedFrame {
    uint8_t *data; /* Packed RGBA8, owned by Rust */
    uint32_t width;
    uint32_t height;
    uint32_t stride; /* Bytes per row */
    int64_t pts_us;  /* -1: Annex-B does not carry the protocol timestamp */
} NyadeskDecodedFrame;

#define NYADESK_PIXFMT_NV12       1
#define NYADESK_PIXFMT_I420       2
#define NYADESK_PIXFMT_P010       3
#define NYADESK_PIXFMT_YUV444     4
#define NYADESK_PIXFMT_D3D11_RGBA 5

#define NYADESK_CODEC_AUTO 0
#define NYADESK_CODEC_H264 1
#define NYADESK_CODEC_HEVC 2
#define NYADESK_CODEC_AV1  3

#define NYADESK_COLOR_BT601   0
#define NYADESK_COLOR_BT709   1
#define NYADESK_RANGE_LIMITED 0
#define NYADESK_RANGE_FULL    1

/* 30-byte video header flags bits (proto/protocol.md §2.3) */
#define NYADESK_FLAG_KEYFRAME         0x01u
#define NYADESK_FLAG_CONFIG           0x02u
#define NYADESK_FLAG_SCREEN_CHANGED   0x04u
#define NYADESK_FLAG_CODEC_MASK       0x18u
#define NYADESK_FLAG_CODEC_SHIFT      3u
#define NYADESK_FLAG_COLOR_BT709      0x20u
#define NYADESK_FLAG_COLOR_FULL_RANGE 0x40u

typedef struct NyadeskYuvFrame {
    uint8_t *data;      /* Packed Y + UV (NV12) or Y + U + V (I420), owned by Rust */
    size_t len;         /* Total byte length for nyadesk_free_rgba(data, len) */
    uint32_t width;
    uint32_t height;
    uint32_t y_stride;
    uint32_t uv_stride;
    uint32_t format;    /* NYADESK_PIXFMT_* */
    uint32_t uv_offset; /* Byte offset of UV (NV12/P010) or U (I420/YUV444) */
    uint32_t v_offset;  /* Byte offset of V (I420/YUV444 only) */
} NyadeskYuvFrame;

typedef struct NyadeskYuvFrameEx {
    uint8_t *data;       /* Pooled CPU planes (NULL when format == NYADESK_PIXFMT_D3D11_RGBA) */
    size_t len;          /* Total byte length for nyadesk_free_rgba(data, len) */
    uint32_t width;
    uint32_t height;
    uint32_t y_stride;
    uint32_t uv_stride;
    uint32_t format;       /* NYADESK_PIXFMT_* (1..5) */
    uint32_t uv_offset;
    uint32_t v_offset;
    uint32_t color_matrix; /* NYADESK_COLOR_BT601 or NYADESK_COLOR_BT709 */
    uint32_t color_range;  /* NYADESK_RANGE_LIMITED or NYADESK_RANGE_FULL */
    void *d3d11_device;    /* ID3D11Device* when format == NYADESK_PIXFMT_D3D11_RGBA */
    void *d3d11_texture;   /* ID3D11Texture2D* (single-slice RGBA8) for WGL_NV_DX_interop2 */
    uint32_t d3d11_slice;
    void *gpu_frame;       /* Opaque lease; release via nyadesk_gpu_frame_release() */
} NyadeskYuvFrameEx;

/* Returns NULL on error. Serialize calls that use the same decoder. */
NyadeskDecoder *nyadesk_decoder_create(void);
/* 1 when the local decoder can open HEVC, 0 for H.264-only clients. */
int nyadesk_decoder_supports_hevc(void);
/* Flushes internal decoder DPB/buffers (call on IDR recovery or clear). */
void nyadesk_decoder_flush(NyadeskDecoder *dec);
/* Supply a complete Annex-B access unit or parameter-set packet.
 * Returns 0 on frame, 1 for no frame, 2 for recoverable stream error, or -1 on fatal error. */
int nyadesk_decoder_decode(NyadeskDecoder *dec, const uint8_t *nal, size_t len,
                           uint32_t width, uint32_t height,
                           NyadeskDecodedFrame *out);
/* Legacy zero-CPU-CSC decode into NV12/I420 planes.
 * Free out->data via nyadesk_free_rgba(out->data, out->len). */
int nyadesk_decoder_decode_yuv(NyadeskDecoder *dec, const uint8_t *nal,
                               size_t len, NyadeskYuvFrame *out);
/* Extended decode supporting explicit codec_hint (NYADESK_CODEC_*), color_flags
 * (NYADESK_FLAG_COLOR_*), optional D3D11 zero-copy interop (prefer_d3d11 != 0),
 * pooled CPU YUV buffers, and recoverable error signaling (rc == 2). */
int nyadesk_decoder_decode_yuv_ex(NyadeskDecoder *dec, const uint8_t *nal,
                                  size_t len, uint32_t codec_hint,
                                  uint32_t color_flags, uint32_t prefer_d3d11,
                                  NyadeskYuvFrameEx *out);
/* Releases an opaque GPU frame lease from NyadeskYuvFrameEx.gpu_frame. */
void nyadesk_gpu_frame_release(void *gpu_frame);
/* 1 when the decoder currently runs on the GPU, 0 for software. */
int nyadesk_decoder_is_hardware(const NyadeskDecoder *dec);
/* 1 = H.264, 2 = HEVC/H.265, 3 = AV1, 0 = unknown. */
int nyadesk_decoder_codec(const NyadeskDecoder *dec);
/* Static NUL-terminated backend label ("D3D11VA", "D3D12VA", "DXVA2", "CUDA",
 * "FFmpeg-SW", "OpenH264"). Owned by Rust; never free. */
const char *nyadesk_decoder_hw_backend(const NyadeskDecoder *dec);
/* Returns an RGBA/YUV buffer from nyadesk_decoder_decode* back to the Rust pool. */
void nyadesk_free_rgba(uint8_t *data, size_t len);
/* Frees data (returning it to pool) and zeroes frame. */
void nyadesk_decoded_frame_free(NyadeskDecodedFrame *frame);
/* Accepts NULL. Returned frames may outlive the decoder. */
void nyadesk_decoder_destroy(NyadeskDecoder *dec);

#ifdef __cplusplus
}
#endif

#endif /* NYADESK_CORE_H */
