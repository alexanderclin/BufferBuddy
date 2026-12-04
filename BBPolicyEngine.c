/*
 * BBPolicyEngine.c — see BBPolicyEngine.h.
 *
 * UMP framing, MediaHeader fields and the bitrate tracker are a port of
 * Morphe's SabrReadaheadLimit (GPLv3, MorpheApp/morphe-patches PR #4851).
 * The policy rewrite is BufferBuddy's own: raise targets to a floor,
 * capped by the same bitrate-aware byte limit Morphe uses as a ceiling.
 */

#include "BBPolicyEngine.h"

#include <stdlib.h>
#include <string.h>

/* UMP part types (see docs/UMP.md). */
#define BB_PART_MEDIA_HEADER 20
#define BB_PART_NEXT_REQUEST_POLICY 35

/* NextRequestPolicy protobuf fields (video_streaming.proto). */
#define BB_POLICY_TARGET_AUDIO_MS_FIELD 1
#define BB_POLICY_TARGET_VIDEO_MS_FIELD 2

/* MediaHeader protobuf fields. */
#define BB_HEADER_ITAG_FIELD 3
#define BB_HEADER_DURATION_MS_FIELD 12
#define BB_HEADER_CONTENT_LENGTH_FIELD 14

#define BB_DEFAULT_CAP_BYTES (100L * 1024 * 1024)
#define BB_DEFAULT_MIN_MS 10000L
#define BB_FORMAT_EXPIRATION_MS 30000L
#define BB_BITRATE_DECAY 0.9

/* ------------------------------------------------------------------ */
/* Growable byte buffer                                               */
/* ------------------------------------------------------------------ */

typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
    int failed;
} bb_buf_t;

static void bb_buf_reserve(bb_buf_t *b, size_t extra) {
    if (b->failed) return;
    if (b->len + extra <= b->cap) return;
    size_t cap = b->cap ? b->cap : 256;
    while (cap < b->len + extra) cap *= 2;
    uint8_t *data = (uint8_t *)realloc(b->data, cap);
    if (!data) {
        b->failed = 1;
        return;
    }
    b->data = data;
    b->cap = cap;
}

static void bb_buf_append(bb_buf_t *b, const uint8_t *p, size_t n) {
    if (n == 0) return;
    bb_buf_reserve(b, n);
    if (b->failed) return;
    memcpy(b->data + b->len, p, n);
    b->len += n;
}

/* ------------------------------------------------------------------ */
/* Protobuf varints (standard LEB128)                                 */
/* ------------------------------------------------------------------ */

static int bb_pb_read_varint(const uint8_t *p, size_t avail, uint64_t *value,
                             size_t *consumed) {
    uint64_t result = 0;
    size_t i = 0;
    for (; i < avail && i < 10; i++) {
        uint8_t byte = p[i];
        if (i == 9 && byte > 1) return 0; /* would overflow 64 bits */
        result |= (uint64_t)(byte & 0x7F) << (7 * i);
        if (!(byte & 0x80)) {
            *value = result;
            *consumed = i + 1;
            return 1;
        }
    }
    return 0;
}

static size_t bb_pb_write_varint(uint64_t value, uint8_t *out) {
    size_t n = 0;
    do {
        uint8_t byte = (uint8_t)(value & 0x7F);
        value >>= 7;
        if (value) byte |= 0x80;
        out[n++] = byte;
    } while (value);
    return n;
}

/* ------------------------------------------------------------------ */
/* UMP integers: the leading bits of the first byte give the size.    */
/* 1 byte: 0xxxxxxx, 2: 10xxxxxx, 3: 110xxxxx, 4: 1110xxxx,           */
/* 5: 11110xxx marker + little-endian uint32 follows.                 */
/* ------------------------------------------------------------------ */

size_t bb_ump_read_int(const uint8_t *p, size_t avail, uint64_t *value) {
    if (avail == 0) return 0;
    unsigned first = p[0];
    size_t size;
    if (first < 0x80) size = 1;
    else if (first < 0xC0) size = 2;
    else if (first < 0xE0) size = 3;
    else if (first < 0xF0) size = 4;
    else size = 5;
    if (avail < size) return 0;
    if (size == 5) {
        *value = (uint64_t)p[1] | ((uint64_t)p[2] << 8) |
                 ((uint64_t)p[3] << 16) | ((uint64_t)p[4] << 24);
        return 5;
    }
    uint64_t result = first & (0xFFu >> size);
    for (size_t i = 1; i < size; i++) {
        result |= (uint64_t)p[i] << (8 - size + 8 * (i - 1));
    }
    *value = result;
    return size;
}

size_t bb_ump_write_int(uint64_t value, uint8_t *out) {
    if (value < 0x80) {
        out[0] = (uint8_t)value;
        return 1;
    }
    if (value < 0x4000) {
        out[0] = (uint8_t)(0x80 | (value & 0x3F));
        out[1] = (uint8_t)(value >> 6);
        return 2;
    }
    if (value < 0x200000) {
        out[0] = (uint8_t)(0xC0 | (value & 0x1F));
        out[1] = (uint8_t)(value >> 5);
        out[2] = (uint8_t)(value >> 13);
        return 3;
    }
    if (value < 0x10000000) {
        out[0] = (uint8_t)(0xE0 | (value & 0x0F));
        out[1] = (uint8_t)(value >> 4);
        out[2] = (uint8_t)(value >> 12);
        out[3] = (uint8_t)(value >> 20);
        return 4;
    }
    if (value > 0xFFFFFFFFull) return 0;
    out[0] = 0xF0;
    out[1] = (uint8_t)value;
    out[2] = (uint8_t)(value >> 8);
    out[3] = (uint8_t)(value >> 16);
    out[4] = (uint8_t)(value >> 24);
    return 5;
}

/* ------------------------------------------------------------------ */
/* State and effective readahead                                      */
/* ------------------------------------------------------------------ */

size_t bb_ump_part_total_length(const uint8_t *buf, size_t len) {
    uint64_t part_type = 0;
    size_t n = bb_ump_read_int(buf, len, &part_type);
    if (n == 0) return 0;
    uint64_t part_size = 0;
    size_t m = bb_ump_read_int(buf + n, len - n, &part_size);
    if (m == 0) return 0;
    size_t header_len = n + m;
    if (part_size > len - header_len) return 0;
    return header_len + (size_t)part_size;
}

void bb_state_init(bb_state_t *state) {
    memset(state, 0, sizeof(*state));
}

static int64_t bb_cap_bytes(const bb_settings_t *settings) {
    if (settings->cap_bytes > 0) return settings->cap_bytes;
    return BB_DEFAULT_CAP_BYTES;
}

static int64_t bb_min_ms(const bb_settings_t *settings) {
    if (settings->min_ms > 0) return settings->min_ms;
    return BB_DEFAULT_MIN_MS;
}

int64_t bb_effective_readahead_ms(bb_state_t *state,
                                  const bb_settings_t *settings,
                                  int64_t server_ms, uint64_t now_ms) {
    /* Sum the bytes/ms of formats seen in the last 30 s, expiring stale
     * ones, exactly as Morphe's getReadaheadLimitMs does. */
    double bytes_per_ms = 0;
    for (int i = 0; i < state->format_count; i++) {
        if (now_ms - state->formats[i].last_seen_ms > (uint64_t)BB_FORMAT_EXPIRATION_MS) {
            state->formats[i] = state->formats[--state->format_count];
            i--;
            continue;
        }
        bytes_per_ms += state->formats[i].bytes_per_ms;
    }
    int64_t floor_ms = settings->target_ms;
    int64_t effective = server_ms;
    if (effective < floor_ms) effective = floor_ms;
    if (bytes_per_ms > 0) {
        int64_t ceiling_ms = (int64_t)(bb_cap_bytes(settings) / bytes_per_ms);
        if (ceiling_ms < bb_min_ms(settings)) ceiling_ms = bb_min_ms(settings);
        if (effective > ceiling_ms) effective = ceiling_ms;
    }
    return effective < server_ms ? server_ms : effective;
}

/* ------------------------------------------------------------------ */
/* MediaHeader parsing -> bitrate tracking                            */
/* ------------------------------------------------------------------ */

static void bb_note_media_header(bb_state_t *state, const uint8_t *part,
                                 size_t len, uint64_t now_ms) {
    int64_t itag = -1;
    int64_t duration_ms = 0;
    int64_t content_length = 0;
    size_t pos = 0;
    while (pos < len) {
        uint64_t tag = 0;
        size_t consumed = 0;
        if (!bb_pb_read_varint(part + pos, len - pos, &tag, &consumed)) return;
        pos += consumed;
        uint32_t field = (uint32_t)(tag >> 3);
        uint32_t wire = (uint32_t)(tag & 7);
        if (wire == 0) {
            uint64_t value = 0;
            if (!bb_pb_read_varint(part + pos, len - pos, &value, &consumed)) return;
            pos += consumed;
            if (field == BB_HEADER_ITAG_FIELD) itag = (int64_t)value;
            else if (field == BB_HEADER_DURATION_MS_FIELD) duration_ms = (int64_t)value;
            else if (field == BB_HEADER_CONTENT_LENGTH_FIELD) content_length = (int64_t)value;
        } else if (wire == 1) {
            if (len - pos < 8) return;
            pos += 8;
        } else if (wire == 2) {
            uint64_t size = 0;
            if (!bb_pb_read_varint(part + pos, len - pos, &size, &consumed)) return;
            pos += consumed;
            if (size > len - pos) return;
            pos += (size_t)size;
        } else if (wire == 5) {
            if (len - pos < 4) return;
            pos += 4;
        } else {
            return;
        }
    }
    /* Init segments have no duration. */
    if (itag < 0 || duration_ms <= 0 || content_length <= 0) return;

    double bytes_per_ms = (double)content_length / (double)duration_ms;
    for (int i = 0; i < state->format_count; i++) {
        if (state->formats[i].itag == (int32_t)itag) {
            double decayed = state->formats[i].bytes_per_ms * BB_BITRATE_DECAY;
            state->formats[i].bytes_per_ms =
                bytes_per_ms > decayed ? bytes_per_ms : decayed;
            state->formats[i].last_seen_ms = now_ms;
            return;
        }
    }
    if (state->format_count < BB_MAX_FORMATS) {
        bb_format_bitrate_t *slot = &state->formats[state->format_count++];
        slot->itag = (int32_t)itag;
        slot->bytes_per_ms = bytes_per_ms;
        slot->last_seen_ms = now_ms;
    }
}

/* ------------------------------------------------------------------ */
/* NextRequestPolicy rewrite                                          */
/* ------------------------------------------------------------------ */

/* Rebuild one policy message, raising fields 1 and 2 to the
 * effective readahead. Returns 1 and appends the rebuilt message to out
 * (setting *rewrote if any target value changed), or 0 if the message
 * cannot be parsed, in which case the caller must copy it verbatim. */
static int bb_rewrite_policy(bb_state_t *state, const bb_settings_t *settings,
                             const uint8_t *part, size_t len, uint64_t now_ms,
                             bb_buf_t *out, int *rewrote) {
    bb_buf_t rebuilt = {0};
    size_t pos = 0;
    int changed_any = 0;
    while (pos < len) {
        size_t field_start = pos;
        uint64_t tag = 0;
        size_t consumed = 0;
        if (!bb_pb_read_varint(part + pos, len - pos, &tag, &consumed)) goto fail;
        pos += consumed;
        uint32_t field = (uint32_t)(tag >> 3);
        uint32_t wire = (uint32_t)(tag & 7);
        if (wire == 0) {
            uint64_t value = 0;
            if (!bb_pb_read_varint(part + pos, len - pos, &value, &consumed)) goto fail;
            size_t value_len = consumed;
            pos += consumed;
            if (field == BB_POLICY_TARGET_AUDIO_MS_FIELD ||
                field == BB_POLICY_TARGET_VIDEO_MS_FIELD) {
                int64_t effective = bb_effective_readahead_ms(
                    state, settings, (int64_t)value, now_ms);
                if (effective != (int64_t)value) {
                    uint8_t varint[10];
                    size_t n = bb_pb_write_varint((uint64_t)effective, varint);
                    bb_buf_append(&rebuilt, part + field_start, pos - value_len - field_start);
                    bb_buf_append(&rebuilt, varint, n);
                    changed_any = 1;
                    continue;
                }
            }
            bb_buf_append(&rebuilt, part + field_start, pos - field_start);
        } else if (wire == 1) {
            if (len - pos < 8) goto fail;
            pos += 8;
            bb_buf_append(&rebuilt, part + field_start, pos - field_start);
        } else if (wire == 2) {
            uint64_t size = 0;
            if (!bb_pb_read_varint(part + pos, len - pos, &size, &consumed)) goto fail;
            pos += consumed;
            if (size > len - pos) goto fail;
            pos += (size_t)size;
            bb_buf_append(&rebuilt, part + field_start, pos - field_start);
        } else if (wire == 5) {
            if (len - pos < 4) goto fail;
            pos += 4;
            bb_buf_append(&rebuilt, part + field_start, pos - field_start);
        } else {
            goto fail;
        }
    }
    if (rebuilt.failed) goto fail;
    bb_buf_append(out, rebuilt.data, rebuilt.len);
    free(rebuilt.data);
    *rewrote = changed_any;
    return 1;
fail:
    free(rebuilt.data);
    return 0;
}

/* ------------------------------------------------------------------ */
/* Whole-buffer processing                                            */
/* ------------------------------------------------------------------ */

int bb_process_ump(bb_state_t *state, const bb_settings_t *settings,
                   const uint8_t *in, size_t in_len, uint64_t now_ms,
                   uint8_t **out, size_t *out_len, int *changed) {
    bb_buf_t result = {0};
    int changed_any = 0;

    if (!settings->enabled) {
        bb_buf_append(&result, in, in_len);
        goto done;
    }

    size_t pos = 0;
    while (pos < in_len) {
        size_t part_start = pos;
        uint64_t part_type = 0;
        size_t n = bb_ump_read_int(in + pos, in_len - pos, &part_type);
        if (n == 0) {
            /* Truncated header: copy the rest verbatim, fail-open. */
            bb_buf_append(&result, in + part_start, in_len - part_start);
            pos = in_len;
            break;
        }
        pos += n;
        uint64_t part_size = 0;
        n = bb_ump_read_int(in + pos, in_len - pos, &part_size);
        if (n == 0) {
            bb_buf_append(&result, in + part_start, in_len - part_start);
            pos = in_len;
            break;
        }
        pos += n;
        size_t header_len = pos - part_start;
        if (part_size > in_len - pos) {
            /* Split part (its tail is in a later chunk): leave it alone. */
            bb_buf_append(&result, in + part_start, in_len - part_start);
            pos = in_len;
            break;
        }

        const uint8_t *part = in + pos;
        size_t part_len = (size_t)part_size;
        if (part_type == BB_PART_MEDIA_HEADER) {
            bb_note_media_header(state, part, part_len, now_ms);
            bb_buf_append(&result, in + part_start, header_len + part_len);
        } else if (part_type == BB_PART_NEXT_REQUEST_POLICY) {
            bb_buf_t policy = {0};
            int rewrote = 0;
            if (bb_rewrite_policy(state, settings, part, part_len, now_ms,
                                  &policy, &rewrote)) {
                uint8_t header[10];
                size_t hlen = bb_ump_write_int(part_type, header);
                hlen += bb_ump_write_int(policy.len, header + hlen);
                if (hlen == 0) {
                    /* Cannot re-encode the header: copy verbatim. */
                    free(policy.data);
                    bb_buf_append(&result, in + part_start, header_len + part_len);
                } else {
                    bb_buf_append(&result, header, hlen);
                    bb_buf_append(&result, policy.data, policy.len);
                    free(policy.data);
                    if (rewrote) changed_any = 1;
                }
            } else {
                bb_buf_append(&result, in + part_start, header_len + part_len);
            }
        } else {
            bb_buf_append(&result, in + part_start, header_len + part_len);
        }
        pos += part_len;
        if (result.failed) goto alloc_fail;
    }

done:
    if (result.failed) goto alloc_fail;
    *out = result.data;
    *out_len = result.len;
    *changed = changed_any;
    return 0;
alloc_fail:
    free(result.data);
    *out = NULL;
    *out_len = 0;
    *changed = 0;
    return 1;
}
