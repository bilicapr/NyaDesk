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
    int64_t pts_us; /* -1: Annex-B does not carry the protocol timestamp */
} NyadeskDecodedFrame;

/* Returns NULL on error. Serialize calls that use the same decoder. */
NyadeskDecoder *nyadesk_decoder_create(void);
/* Supply a complete Annex-B access unit or parameter-set packet. width and
 * height are the coded frame size from the video header (hardware decode uses
 * them for output negotiation). Returns 0 and fills out on success, 1 for no
 * frame, or a negative error code. Free the previous frame before reusing out.
 * On nonzero return out is zeroed. */
int nyadesk_decoder_decode(NyadeskDecoder *dec, const uint8_t *nal, size_t len,
                           uint32_t width, uint32_t height,
                           NyadeskDecodedFrame *out);
/* 1 when the decoder currently runs on the GPU, 0 for software. */
int nyadesk_decoder_is_hardware(const NyadeskDecoder *dec);
/* Frees an RGBA buffer from nyadesk_decoder_decode when the caller keeps it
 * (e.g. wraps it in QImage with a cleanup function) instead of copying. */
void nyadesk_free_rgba(uint8_t *data, size_t len);
/* Frees data and zeroes frame. The caller owns the structure itself. Pass NULL,
 * a zeroed frame, or one whose data and layout fields are unmodified. */
void nyadesk_decoded_frame_free(NyadeskDecodedFrame *frame);
/* Accepts NULL. Returned frames may outlive the decoder. */
void nyadesk_decoder_destroy(NyadeskDecoder *dec);

#ifdef __cplusplus
}
#endif

#endif /* NYADESK_CORE_H */
