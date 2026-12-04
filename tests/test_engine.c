/*
 * test_engine.c — host tests for BBPolicyEngine (no iOS APIs).
 * Build: cc -std=c99 -Wall -Wextra -O2 -o test_engine test_engine.c ../BBPolicyEngine.c
 * Run: ./test_engine
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../BBPolicyEngine.h"

static int failures = 0;
static int checks = 0;

#define CHECK(cond) do { \
    checks++; \
    if (!(cond)) { failures++; printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); } \
} while (0)

#define CHECK_EQ(a, b) do { \
    checks++; \
    long long _a = (long long)(a), _b = (long long)(b); \
    if (_a != _b) { failures++; printf("FAIL %s:%d: %s == %lld, want %lld\n", __FILE__, __LINE__, #a, _a, _b); } \
} while (0)

/* --- tiny byte buffer ------------------------------------------------ */

typedef struct { uint8_t *data; size_t len, cap; } tbuf_t;

static void tb_put(tbuf_t *b, const uint8_t *p, size_t n) {
    if (b->len + n > b->cap) {
        b->cap = (b->len + n) * 2 + 64;
        b->data = (uint8_t *)realloc(b->data, b->cap);
    }
    memcpy(b->data + b->len, p, n);
    b->len += n;
}

static void tb_varint(tbuf_t *b, uint64_t v) {
    uint8_t tmp[10];
    size_t n = 0;
    do { uint8_t c = (uint8_t)(v & 0x7F); v >>= 7; if (v) c |= 0x80; tmp[n++] = c; } while (v);
    tb_put(b, tmp, n);
}

static void tb_ump_int(tbuf_t *b, uint64_t v) {
    uint8_t tmp[5];
    size_t n = bb_ump_write_int(v, tmp);
    CHECK(n > 0);
    tb_put(b, tmp, n);
}

static void tb_part(tbuf_t *b, uint64_t type, const uint8_t *payload, size_t len) {
    tb_ump_int(b, type);
    tb_ump_int(b, (uint64_t)len);
    tb_put(b, payload, len);
}

static void tb_pb_varint_field(tbuf_t *b, uint32_t field, uint64_t value) {
    tb_varint(b, ((uint64_t)field << 3) | 0);
    tb_varint(b, value);
}

static void tb_pb_bytes_field(tbuf_t *b, uint32_t field, const char *s) {
    tb_varint(b, ((uint64_t)field << 3) | 2);
    tb_varint(b, (uint64_t)strlen(s));
    tb_put(b, (const uint8_t *)s, strlen(s));
}

/* --- builders -------------------------------------------------------- */

static tbuf_t make_policy(uint64_t audio_ms, uint64_t video_ms, int with_id) {
    tbuf_t msg = {0};
    tb_pb_varint_field(&msg, 1, audio_ms);
    tb_pb_varint_field(&msg, 2, video_ms);
    if (with_id) tb_pb_bytes_field(&msg, 8, "dQw4w9WgXcQ");
    return msg;
}

static tbuf_t make_media_header(int32_t itag, int64_t duration_ms, int64_t length) {
    tbuf_t msg = {0};
    tb_pb_varint_field(&msg, 3, (uint64_t)itag);
    tb_pb_varint_field(&msg, 12, (uint64_t)duration_ms);
    tb_pb_varint_field(&msg, 14, (uint64_t)length);
    return msg;
}

/* Find the first part of `type` in a UMP buffer; return its payload. */
static int find_part(const uint8_t *buf, size_t len, uint64_t type,
                     const uint8_t **payload, size_t *plen) {
    size_t pos = 0;
    while (pos < len) {
        uint64_t t = 0, sz = 0;
        size_t n = bb_ump_read_int(buf + pos, len - pos, &t);
        if (!n) return 0;
        pos += n;
        n = bb_ump_read_int(buf + pos, len - pos, &sz);
        if (!n || sz > len - pos) return 0;
        pos += n;
        if (t == type) { *payload = buf + pos; *plen = (size_t)sz; return 1; }
        pos += (size_t)sz;
    }
    return 0;
}

/* Read varint fields 1 and 2 out of a policy payload. */
static void read_policy(const uint8_t *p, size_t len, int64_t *audio, int64_t *video) {
    *audio = -1; *video = -1;
    size_t pos = 0;
    while (pos < len) {
        uint64_t tag = 0; size_t n = 0;
        /* local varint reader */
        uint64_t v = 0; size_t i = 0;
        for (; i < len - pos && i < 10; i++) { uint8_t c = p[pos + i]; v |= (uint64_t)(c & 0x7F) << (7 * i); if (!(c & 0x80)) break; }
        tag = v; n = i + 1; pos += n;
        uint32_t field = (uint32_t)(tag >> 3), wire = (uint32_t)(tag & 7);
        if (wire == 0) {
            v = 0; i = 0;
            for (; i < len - pos && i < 10; i++) { uint8_t c = p[pos + i]; v |= (uint64_t)(c & 0x7F) << (7 * i); if (!(c & 0x80)) break; }
            pos += i + 1;
            if (field == 1) *audio = (int64_t)v;
            if (field == 2) *video = (int64_t)v;
        } else if (wire == 2) {
            v = 0; i = 0;
            for (; i < len - pos && i < 10; i++) { uint8_t c = p[pos + i]; v |= (uint64_t)(c & 0x7F) << (7 * i); if (!(c & 0x80)) break; }
            pos += i + 1 + (size_t)v;
        } else if (wire == 1) pos += 8;
        else if (wire == 5) pos += 4;
        else return;
    }
}

static bb_settings_t settings_for(int64_t target_ms, int64_t cap_bytes) {
    bb_settings_t s;
    memset(&s, 0, sizeof(s));
    s.enabled = 1;
    s.target_ms = target_ms;
    s.cap_bytes = cap_bytes;
    return s;
}

static void run_process(bb_state_t *st, bb_settings_t *cfg, tbuf_t *in,
                        uint64_t now_ms, uint8_t **out, size_t *out_len, int *changed) {
    int rc = bb_process_ump(st, cfg, in->data, in->len, now_ms, out, out_len, changed);
    CHECK_EQ(rc, 0);
}

/* --- tests ----------------------------------------------------------- */

static void test_ump_codec(void) {
    static const uint64_t values[] = {
        0, 1, 127, 128, 16383, 16384, 2097151, 2097152,
        268435455, 268435456, 4294967295ull
    };
    for (size_t i = 0; i < sizeof(values) / sizeof(values[0]); i++) {
        uint8_t buf[5];
        size_t n = bb_ump_write_int(values[i], buf);
        CHECK(n > 0);
        uint64_t back = 0;
        size_t m = bb_ump_read_int(buf, n, &back);
        CHECK_EQ(m, n);
        CHECK(back == values[i]);
    }
    /* Truncated input must fail, not over-read. */
    uint8_t buf[5];
    size_t n = bb_ump_write_int(70000, buf);
    uint64_t back = 0;
    CHECK_EQ(bb_ump_read_int(buf, n - 1, &back), 0u);
    (void)back;
}

static void test_floor_raise_grows_buffer(void) {
    bb_state_t st; bb_state_init(&st);
    bb_settings_t cfg = settings_for(300000, 0);
    tbuf_t pol = make_policy(15000, 15000, 1);
    tbuf_t media = {0};
    const char bytes[] = "media-bytes";
    tb_part(&media, 21, (const uint8_t *)bytes, sizeof(bytes));
    tbuf_t in = {0};
    tb_part(&in, 35, pol.data, pol.len);
    tb_put(&in, media.data, media.len);

    uint8_t *out = NULL; size_t out_len = 0; int changed = 0;
    run_process(&st, &cfg, &in, 1000, &out, &out_len, &changed);
    CHECK_EQ(changed, 1);
    CHECK(out_len > in.len); /* 15000 (2-byte varint) -> 300000 (3-byte) */
    const uint8_t *payload = NULL; size_t plen = 0;
    CHECK(find_part(out, out_len, 35, &payload, &plen));
    int64_t audio = 0, video = 0;
    read_policy(payload, plen, &audio, &video);
    CHECK_EQ(audio, 300000);
    CHECK_EQ(video, 300000);
    /* The media part survived byte-identical. */
    CHECK(find_part(out, out_len, 21, &payload, &plen));
    CHECK_EQ(plen, sizeof(bytes));
    CHECK(memcmp(payload, bytes, sizeof(bytes)) == 0);
    free(out); free(pol.data); free(media.data); free(in.data);
}

static void test_server_above_floor_untouched(void) {
    bb_state_t st; bb_state_init(&st);
    bb_settings_t cfg = settings_for(300000, 0);
    tbuf_t pol = make_policy(600000, 600000, 0);
    tbuf_t in = {0};
    tb_part(&in, 35, pol.data, pol.len);
    uint8_t *out = NULL; size_t out_len = 0; int changed = 0;
    run_process(&st, &cfg, &in, 1000, &out, &out_len, &changed);
    CHECK_EQ(changed, 0);
    CHECK_EQ(out_len, in.len);
    CHECK(memcmp(out, in.data, in.len) == 0);
    free(out); free(pol.data); free(in.data);
}

static void test_byte_cap_binds(void) {
    bb_state_t st; bb_state_init(&st);
    bb_settings_t cfg = settings_for(300000, 100L * 1024 * 1024);
    /* 8,000,000 bytes / 2000 ms = 4000 B/ms -> ceiling 25,000 ms. */
    tbuf_t hdr = make_media_header(137, 2000, 8000000);
    tbuf_t in = {0};
    tb_part(&in, 20, hdr.data, hdr.len);
    tbuf_t pol = make_policy(15000, 15000, 0);
    tb_part(&in, 35, pol.data, pol.len);
    uint8_t *out = NULL; size_t out_len = 0; int changed = 0;
    run_process(&st, &cfg, &in, 1000, &out, &out_len, &changed);
    const uint8_t *payload = NULL; size_t plen = 0;
    CHECK(find_part(out, out_len, 35, &payload, &plen));
    int64_t audio = 0, video = 0;
    read_policy(payload, plen, &audio, &video);
    CHECK_EQ(video, 26214); /* 100 MiB / 4000 B/ms; byte cap wins over the 300 s floor */
    CHECK_EQ(audio, 26214);
    /* Leave the server's targets intact when the budget cannot fit them. */
    free(out);
    tbuf_t pol2 = make_policy(600000, 60000, 0);
    tbuf_t in2 = {0};
    tb_part(&in2, 35, pol2.data, pol2.len);
    run_process(&st, &cfg, &in2, 2000, &out, &out_len, &changed);
    CHECK(find_part(out, out_len, 35, &payload, &plen));
    read_policy(payload, plen, &audio, &video);
    CHECK_EQ(audio, 600000);
    CHECK_EQ(video, 60000);
    CHECK_EQ(changed, 0);
    free(out); free(hdr.data); free(pol.data); free(pol2.data); free(in.data); free(in2.data);
}

static void test_unknown_bitrate_allows_floor(void) {
    bb_state_t st; bb_state_init(&st);
    bb_settings_t cfg = settings_for(300000, 0);
    tbuf_t pol = make_policy(15000, 15000, 0);
    tbuf_t in = {0};
    tb_part(&in, 35, pol.data, pol.len);
    uint8_t *out = NULL; size_t out_len = 0; int changed = 0;
    run_process(&st, &cfg, &in, 1000, &out, &out_len, &changed);
    const uint8_t *payload = NULL; size_t plen = 0;
    CHECK(find_part(out, out_len, 35, &payload, &plen));
    int64_t audio = 0, video = 0;
    read_policy(payload, plen, &audio, &video);
    CHECK_EQ(video, 300000);
    free(out); free(pol.data); free(in.data);
}

static void test_min_floor_and_expiration(void) {
    bb_state_t st; bb_state_init(&st);
    /* Tiny cap: ceiling clamps to the 10 s minimum. */
    bb_settings_t cfg = settings_for(30000, 4000);
    tbuf_t hdr = make_media_header(137, 2000, 8000000);
    tbuf_t in = {0};
    tb_part(&in, 20, hdr.data, hdr.len);
    tbuf_t pol = make_policy(5000, 5000, 0);
    tb_part(&in, 35, pol.data, pol.len);
    uint8_t *out = NULL; size_t out_len = 0; int changed = 0;
    run_process(&st, &cfg, &in, 1000, &out, &out_len, &changed);
    const uint8_t *payload = NULL; size_t plen = 0;
    CHECK(find_part(out, out_len, 35, &payload, &plen));
    int64_t audio = 0, video = 0;
    read_policy(payload, plen, &audio, &video);
    CHECK_EQ(video, 10000);

    /* After 31 s without the format, the bitrate expires and the floor
     * applies again (unknown-bitrate behavior). */
    free(out);
    bb_settings_t cfg2 = settings_for(300000, 0);
    tbuf_t pol2 = make_policy(15000, 15000, 0);
    tbuf_t in2 = {0};
    tb_part(&in2, 35, pol2.data, pol2.len);
    run_process(&st, &cfg2, &in2, 1000 + 31000, &out, &out_len, &changed);
    CHECK(find_part(out, out_len, 35, &payload, &plen));
    read_policy(payload, plen, &audio, &video);
    CHECK_EQ(video, 300000);
    free(out); free(hdr.data); free(pol.data); free(pol2.data); free(in.data); free(in2.data);
}

static void test_init_segment_ignored(void) {
    bb_state_t st; bb_state_init(&st);
    bb_settings_t cfg = settings_for(300000, 0);
    tbuf_t hdr = make_media_header(137, 0, 8000000); /* no duration */
    tbuf_t in = {0};
    tb_part(&in, 20, hdr.data, hdr.len);
    tbuf_t pol = make_policy(15000, 15000, 0);
    tb_part(&in, 35, pol.data, pol.len);
    uint8_t *out = NULL; size_t out_len = 0; int changed = 0;
    run_process(&st, &cfg, &in, 1000, &out, &out_len, &changed);
    const uint8_t *payload = NULL; size_t plen = 0;
    CHECK(find_part(out, out_len, 35, &payload, &plen));
    int64_t audio = 0, video = 0;
    read_policy(payload, plen, &audio, &video);
    CHECK_EQ(video, 300000); /* floor, not a cap computed from the init */
    free(out); free(hdr.data); free(pol.data); free(in.data);
}

static void test_malformed_fail_open(void) {
    bb_state_t st; bb_state_init(&st);
    bb_settings_t cfg = settings_for(300000, 0);
    /* Truncated policy part: declared size exceeds the buffer. */
    tbuf_t in = {0};
    tb_ump_int(&in, 35);
    tb_ump_int(&in, 100);
    tb_put(&in, (const uint8_t *)"\x08\x80\x01", 3);
    uint8_t *out = NULL; size_t out_len = 0; int changed = 0;
    run_process(&st, &cfg, &in, 1000, &out, &out_len, &changed);
    CHECK_EQ(changed, 0);
    CHECK_EQ(out_len, in.len);
    CHECK(memcmp(out, in.data, in.len) == 0);
    free(out); free(in.data);

    /* Policy with an unknown wire type (3 = start group): verbatim. */
    tbuf_t bad = {0};
    tb_varint(&bad, ((uint64_t)2 << 3) | 3);
    tbuf_t in2 = {0};
    tb_part(&in2, 35, bad.data, bad.len);
    run_process(&st, &cfg, &in2, 1000, &out, &out_len, &changed);
    CHECK_EQ(changed, 0);
    CHECK_EQ(out_len, in2.len);
    CHECK(memcmp(out, in2.data, in2.len) == 0);
    free(out); free(bad.data); free(in2.data);

    /* Pure garbage: no crash, unchanged. */
    static const uint8_t garbage[] = {0xFF, 0xFF, 0xFF, 0x00, 0x01, 0x02};
    bb_state_t st2; bb_state_init(&st2);
    int rc = bb_process_ump(&st2, &cfg, garbage, sizeof(garbage), 1000, &out, &out_len, &changed);
    CHECK_EQ(rc, 0);
    CHECK_EQ(out_len, sizeof(garbage));
    CHECK(memcmp(out, garbage, sizeof(garbage)) == 0);
    free(out);
}

static void test_multiple_policies_and_disabled(void) {
    bb_state_t st; bb_state_init(&st);
    bb_settings_t cfg = settings_for(300000, 0);
    tbuf_t pol = make_policy(15000, 15000, 0);
    tbuf_t in = {0};
    tb_part(&in, 35, pol.data, pol.len);
    tb_part(&in, 35, pol.data, pol.len);
    uint8_t *out = NULL; size_t out_len = 0; int changed = 0;
    run_process(&st, &cfg, &in, 1000, &out, &out_len, &changed);
    CHECK_EQ(changed, 1);
    /* Count policy parts and verify both were raised. */
    size_t pos = 0, count = 0;
    while (pos < out_len) {
        uint64_t t = 0, sz = 0;
        size_t n = bb_ump_read_int(out + pos, out_len - pos, &t);
        if (!n) break;
        pos += n;
        n = bb_ump_read_int(out + pos, out_len - pos, &sz);
        if (!n) break;
        pos += n;
        if (t == 35) {
            count++;
            int64_t a = 0, v = 0;
            read_policy(out + pos, (size_t)sz, &a, &v);
            CHECK_EQ(v, 300000);
        }
        pos += (size_t)sz;
    }
    CHECK_EQ(count, 2u);
    free(out);

    /* Disabled: everything passes through unchanged. */
    bb_settings_t off = settings_for(300000, 0);
    off.enabled = 0;
    run_process(&st, &off, &in, 1000, &out, &out_len, &changed);
    CHECK_EQ(changed, 0);
    CHECK_EQ(out_len, in.len);
    CHECK(memcmp(out, in.data, in.len) == 0);
    free(out); free(pol.data); free(in.data);
}

static void test_policy_without_targets(void) {
    bb_state_t st; bb_state_init(&st);
    bb_settings_t cfg = settings_for(300000, 0);
    tbuf_t msg = {0};
    tb_pb_bytes_field(&msg, 8, "dQw4w9WgXcQ");
    tbuf_t in = {0};
    tb_part(&in, 35, msg.data, msg.len);
    uint8_t *out = NULL; size_t out_len = 0; int changed = 0;
    run_process(&st, &cfg, &in, 1000, &out, &out_len, &changed);
    CHECK_EQ(changed, 0);
    CHECK_EQ(out_len, in.len);
    CHECK(memcmp(out, in.data, in.len) == 0);
    free(out); free(msg.data); free(in.data);
}

static void test_part_total_length(void) {
    /* One complete part: header + payload. */
    tbuf_t b = {0};
    uint8_t payload[5] = {1, 2, 3, 4, 5};
    tb_part(&b, 35, payload, sizeof(payload));
    CHECK_EQ(bb_ump_part_total_length(b.data, b.len), b.len);
    free(b.data);

    /* Two parts concatenated: only the first part's length. */
    tbuf_t two = {0};
    tb_part(&two, 35, payload, sizeof(payload));
    uint8_t more[3] = {9, 9, 9};
    tb_part(&two, 21, more, sizeof(more));
    CHECK_EQ(bb_ump_part_total_length(two.data, two.len), 2 + sizeof(payload));
    free(two.data);

    /* Truncated payload: header promises 10, only 3 present. */
    tbuf_t trunc = {0};
    tb_ump_int(&trunc, 35);
    tb_ump_int(&trunc, 10);
    tb_put(&trunc, payload, 3);
    CHECK_EQ(bb_ump_part_total_length(trunc.data, trunc.len), 0u);
    free(trunc.data);

    /* Truncated header: a 2-byte UMP int cut after its first byte. */
    uint8_t cut_header[1] = {0x80};
    CHECK_EQ(bb_ump_part_total_length(cut_header, 1), 0u);

    /* Empty buffer. */
    CHECK_EQ(bb_ump_part_total_length(NULL, 0), 0u);

    /* Zero-length part: total is just the header. */
    tbuf_t empty = {0};
    uint8_t dummy = 0;
    tb_part(&empty, 20, &dummy, 0);
    CHECK_EQ(bb_ump_part_total_length(empty.data, empty.len), 2u);
    free(empty.data);

    /* The observed on-device NextRequestPolicy chunk: type 35, 72-byte
     * payload, 74 bytes total. */
    tbuf_t obs = {0};
    uint8_t zeros[72] = {0};
    tb_part(&obs, 35, zeros, sizeof(zeros));
    CHECK_EQ(bb_ump_part_total_length(obs.data, obs.len), 74u);
    free(obs.data);
}

int main(void) {
    test_ump_codec();
    test_floor_raise_grows_buffer();
    test_server_above_floor_untouched();
    test_byte_cap_binds();
    test_unknown_bitrate_allows_floor();
    test_min_floor_and_expiration();
    test_init_segment_ignored();
    test_malformed_fail_open();
    test_multiple_policies_and_disabled();
    test_policy_without_targets();
    test_part_total_length();
    printf("%d checks, %d failures\n", checks, failures);
    return failures ? 1 : 0;
}
