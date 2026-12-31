/* The functions of <immintrin.h> against the same thing written in plain C, on the machine that runs
 * it. What the processor lacks is skipped and said.
 *
 *     sig cc -O2 test/cfront/x86_intrinsics.c -o x86_intrinsics && ./x86_intrinsics
 *     sig cc -O0 ..., sig cc -target x86-linux-musl ..., and with -mavx2
 *     sig c++ -x c++ -O2 ...
 *
 * It ends with 0 and "ok" if everything agrees. */
#include <immintrin.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static int wrong;
static void check(int line, const void *a, const void *b, size_t n) {
    if (memcmp(a, b, n) == 0) return;
    if (wrong++ < 40) {
        const unsigned char *p = (const unsigned char *)a, *q = (const unsigned char *)b;
        printf("line %d:", line);
        for (size_t i = 0; i < n; i++) printf(" %02x%s%02x", p[i], p[i] == q[i] ? "=" : "/", q[i]);
        printf("\n");
    }
}
#define SAME(a, b, n) check(__LINE__, a, b, n)
#define NUMBER(x, y) do { uint64_t p_ = (uint64_t)(x), q_ = (uint64_t)(y); check(__LINE__, &p_, &q_, 8); } while (0)

static uint64_t state = 0x123456789abcdef1u;
static uint64_t next(void) {
    state ^= state << 13;
    state ^= state >> 7;
    state ^= state << 17;
    return state;
}

typedef union {
    int8_t b[32]; uint8_t ub[32]; int16_t w[16]; uint16_t uw[16];
    int32_t d[8]; uint32_t ud[8]; int64_t q[4]; uint64_t uq[4];
    float s[8]; double f[4];
} Bytes;
static void fill(Bytes *x) {
    for (int i = 0; i < 4; i++) x->uq[i] = next();
    /* Some that are equal or at the end. */
    if ((next() & 3) == 0) x->ud[next() & 7] = 0;
    if ((next() & 3) == 0) x->ud[next() & 7] = 0xffffffffu;
    if ((next() & 3) == 0) x->ub[next() & 31] = 0x80;
}
static void numbers(Bytes *x, int wide) {
    for (int i = 0; i < 8; i++) if (!wide) x->s[i] = (float)((int)(next() % 20001) - 10000) / 8.0f;
    for (int i = 0; i < 4; i++) if (wide) x->f[i] = (double)((int)(next() % 200001) - 100000) / 64.0;
}
static int sat(int x, int lo, int hi) { return x < lo ? lo : x > hi ? hi : x; }

#define EACH(n, e) for (int i = 0; i < (n); i++) { e; }
/* A function of two vectors of 16 bytes, and what it does with element i. */
#define TWO(call, n, e) do { _mm_storeu_si128((__m128i *)&r, call); EACH(n, e) SAME(&r, &m, 16); } while (0)

static void sse2(void) {
    Bytes a, b, r, m;
    for (int k = 0; k < 200; k++) {
        fill(&a);
        fill(&b);
        if (k % 3 == 0) b.uq[0] = a.uq[0];
        __m128i x = _mm_loadu_si128((const __m128i *)&a), y = _mm_loadu_si128((const __m128i *)&b);
        TWO(_mm_add_epi8(x, y), 16, m.ub[i] = (uint8_t)(a.ub[i] + b.ub[i]));
        TWO(_mm_sub_epi16(x, y), 8, m.uw[i] = (uint16_t)(a.uw[i] - b.uw[i]));
        TWO(_mm_add_epi32(x, y), 4, m.ud[i] = a.ud[i] + b.ud[i]);
        TWO(_mm_sub_epi64(x, y), 2, m.uq[i] = a.uq[i] - b.uq[i]);
        TWO(_mm_adds_epi8(x, y), 16, m.b[i] = (int8_t)sat(a.b[i] + b.b[i], -128, 127));
        TWO(_mm_subs_epu8(x, y), 16, m.ub[i] = (uint8_t)sat(a.ub[i] - b.ub[i], 0, 255));
        TWO(_mm_adds_epu16(x, y), 8, m.uw[i] = (uint16_t)sat(a.uw[i] + b.uw[i], 0, 65535));
        TWO(_mm_subs_epi16(x, y), 8, m.w[i] = (int16_t)sat(a.w[i] - b.w[i], -32768, 32767));
        TWO(_mm_mullo_epi16(x, y), 8, m.uw[i] = (uint16_t)((uint32_t)a.uw[i] * b.uw[i]));
        TWO(_mm_mulhi_epi16(x, y), 8, m.w[i] = (int16_t)((a.w[i] * b.w[i]) >> 16));
        TWO(_mm_mulhi_epu16(x, y), 8, m.uw[i] = (uint16_t)(((uint32_t)a.uw[i] * b.uw[i]) >> 16));
        TWO(_mm_mul_epu32(x, y), 2, m.uq[i] = (uint64_t)a.ud[2 * i] * b.ud[2 * i]);
        TWO(_mm_madd_epi16(x, y), 4, m.ud[i] = (uint32_t)(a.w[2 * i] * b.w[2 * i]) + (uint32_t)(a.w[2 * i + 1] * b.w[2 * i + 1]));
        TWO(_mm_avg_epu8(x, y), 16, m.ub[i] = (uint8_t)((a.ub[i] + b.ub[i] + 1) >> 1));
        TWO(_mm_min_epu8(x, y), 16, m.ub[i] = a.ub[i] < b.ub[i] ? a.ub[i] : b.ub[i]);
        TWO(_mm_max_epi16(x, y), 8, m.w[i] = a.w[i] > b.w[i] ? a.w[i] : b.w[i]);
        TWO(_mm_and_si128(x, y), 2, m.uq[i] = a.uq[i] & b.uq[i]);
        TWO(_mm_andnot_si128(x, y), 2, m.uq[i] = ~a.uq[i] & b.uq[i]);
        TWO(_mm_or_si128(x, y), 2, m.uq[i] = a.uq[i] | b.uq[i]);
        TWO(_mm_xor_si128(x, y), 2, m.uq[i] = a.uq[i] ^ b.uq[i]);
        TWO(_mm_cmpeq_epi8(x, y), 16, m.ub[i] = a.ub[i] == b.ub[i] ? 255 : 0);
        TWO(_mm_cmpgt_epi16(x, y), 8, m.uw[i] = a.w[i] > b.w[i] ? 0xffff : 0);
        TWO(_mm_cmplt_epi32(x, y), 4, m.ud[i] = a.d[i] < b.d[i] ? ~0u : 0);
        TWO(_mm_slli_epi16(x, 3), 8, m.uw[i] = (uint16_t)(a.uw[i] << 3));
        TWO(_mm_srai_epi32(x, 7), 4, m.ud[i] = (uint32_t)(a.d[i] >> 7));
        TWO(_mm_srli_epi64(x, 13), 2, m.uq[i] = a.uq[i] >> 13);
        TWO(_mm_sll_epi32(x, _mm_cvtsi32_si128(k % 32)), 4, m.ud[i] = a.ud[i] << (k % 32));
        TWO(_mm_srli_epi16(x, 16), 8, m.uw[i] = 0);
        TWO(_mm_slli_si128(x, 5), 16, m.ub[i] = i < 5 ? 0 : a.ub[i - 5]);
        TWO(_mm_srli_si128(x, 11), 16, m.ub[i] = i + 11 > 15 ? 0 : a.ub[i + 11]);
        TWO(_mm_shuffle_epi32(x, _MM_SHUFFLE(0, 3, 1, 2)), 4, m.ud[i] = a.ud[(0x36 >> (2 * i)) & 3]);
        TWO(_mm_shufflelo_epi16(x, 0x1b), 8, m.uw[i] = a.uw[i < 4 ? 3 - i : i]);
        TWO(_mm_shufflehi_epi16(x, 0x1b), 8, m.uw[i] = a.uw[i < 4 ? i : 11 - i]);
        TWO(_mm_unpacklo_epi8(x, y), 16, m.ub[i] = i & 1 ? b.ub[i / 2] : a.ub[i / 2]);
        TWO(_mm_unpackhi_epi16(x, y), 8, m.uw[i] = i & 1 ? b.uw[4 + i / 2] : a.uw[4 + i / 2]);
        TWO(_mm_unpacklo_epi32(x, y), 4, m.ud[i] = i & 1 ? b.ud[i / 2] : a.ud[i / 2]);
        TWO(_mm_unpackhi_epi64(x, y), 2, m.uq[i] = i & 1 ? b.uq[1] : a.uq[1]);
        TWO(_mm_packs_epi16(x, y), 16, m.b[i] = (int8_t)sat(i < 8 ? a.w[i] : b.w[i - 8], -128, 127));
        TWO(_mm_packus_epi16(x, y), 16, m.ub[i] = (uint8_t)sat(i < 8 ? a.w[i] : b.w[i - 8], 0, 255));
        TWO(_mm_packs_epi32(x, y), 8, m.w[i] = (int16_t)sat(i < 4 ? a.d[i] : b.d[i - 4], -32768, 32767));
        TWO(_mm_insert_epi16(x, k * 77, 5), 8, m.uw[i] = i == 5 ? (uint16_t)(k * 77) : a.uw[i]);
        TWO(_mm_set_epi8(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, (char)k), 16, m.ub[i] = i ? 16 - i : (uint8_t)k);
        TWO(_mm_set1_epi8((char)k), 16, m.ub[i] = (uint8_t)k);
        TWO(_mm_set1_epi64x(a.q[0]), 2, m.uq[i] = a.uq[0]);
        TWO(_mm_setr_epi32(k, a.d[1], 0, -k), 4, m.d[i] = i == 0 ? k : i == 1 ? a.d[1] : i == 2 ? 0 : -k);
        TWO(_mm_loadl_epi64((const __m128i *)&a), 2, m.uq[i] = i ? 0 : a.uq[0]);
        NUMBER(_mm_extract_epi16(x, 3), a.uw[3]);
        NUMBER((uint32_t)_mm_cvtsi128_si32(x), a.ud[0]);
        unsigned mask = 0, sum[2] = {0, 0};
        EACH(16, mask |= (unsigned)(a.ub[i] >> 7) << i)
        NUMBER((unsigned)_mm_movemask_epi8(x), mask);
        EACH(16, sum[i / 8] += (unsigned)(a.ub[i] > b.ub[i] ? a.ub[i] - b.ub[i] : b.ub[i] - a.ub[i]))
        TWO(_mm_sad_epu8(x, y), 2, m.uq[i] = sum[i]);
        /* The operators of C on them. */
        TWO((__m128i)((__v8hi)x + (__v8hi)y), 8, m.uw[i] = (uint16_t)(a.uw[i] + b.uw[i]));
        TWO((__m128i)((__v4su)x * (__v4su)y), 4, m.ud[i] = a.ud[i] * b.ud[i]);
        TWO((__m128i)((__v2du)x * (__v2du)y), 2, m.uq[i] = a.uq[i] * b.uq[i]);
        TWO((__m128i)((__v16qu)x > (__v16qu)y), 16, m.ub[i] = a.ub[i] > b.ub[i] ? 255 : 0);
        TWO((__m128i)((__v2du)x == (__v2du)y), 2, m.uq[i] = a.uq[i] == b.uq[i] ? ~0ull : 0);
        TWO((__m128i)(~(__v4su)x >> 9), 4, m.ud[i] = ~a.ud[i] >> 9);
        TWO((__m128i)-(__v8hi)x, 8, m.uw[i] = (uint16_t)-a.uw[i]);
        __v4si one = (__v4si)x;
        one[2] = k;
        one[k & 3] += 5;
        TWO((__m128i)one, 4, m.ud[i] = (i == 2 ? (uint32_t)k : a.ud[i]) + (i == (k & 3) ? 5 : 0));

        numbers(&a, 0);
        numbers(&b, 0);
        if (k & 1) b.s[1] = a.s[1];
        __m128 s = _mm_loadu_ps(a.s), t = _mm_loadu_ps(b.s);
#define FLT(call, n, e) TWO(_mm_castps_si128(call), n, e)
        FLT(_mm_add_ps(s, t), 4, m.s[i] = a.s[i] + b.s[i]);
        FLT(_mm_div_ps(s, _mm_add_ps(t, _mm_set1_ps(10001.5f))), 4, m.s[i] = a.s[i] / (b.s[i] + 10001.5f));
        FLT(_mm_mul_ss(s, t), 4, m.s[i] = i ? a.s[i] : a.s[0] * b.s[0]);
        FLT(_mm_min_ps(s, t), 4, m.s[i] = a.s[i] < b.s[i] ? a.s[i] : b.s[i]);
        FLT(_mm_cmple_ps(s, t), 4, m.ud[i] = a.s[i] <= b.s[i] ? ~0u : 0);
        FLT(_mm_cmpneq_ps(s, t), 4, m.ud[i] = a.s[i] != b.s[i] ? ~0u : 0);
        FLT(_mm_shuffle_ps(s, t, _MM_SHUFFLE(3, 0, 2, 1)), 4, m.s[i] = i == 0 ? a.s[1] : i == 1 ? a.s[2] : i == 2 ? b.s[0] : b.s[3]);
        FLT(_mm_movehl_ps(s, t), 4, m.s[i] = i < 2 ? b.s[2 + i] : a.s[i]);
        FLT(_mm_sqrt_ps(_mm_mul_ps(s, s)), 4, m.s[i] = a.s[i] < 0 ? -a.s[i] : a.s[i]);
        FLT(_mm_cvtepi32_ps(_mm_setr_epi32(k, -k, 7, 0)), 4, m.s[i] = i == 0 ? (float)k : i == 1 ? (float)-k : i == 2 ? 7.0f : 0.0f);
        TWO(_mm_cvttps_epi32(s), 4, m.d[i] = (int32_t)a.s[i]);
        NUMBER(_mm_comilt_ss(s, t), a.s[0] < b.s[0]);
        NUMBER(_mm_movemask_ps(s), (a.ud[0] >> 31) | (a.ud[1] >> 31) << 1 | (a.ud[2] >> 31) << 2 | (a.ud[3] >> 31) << 3);
        numbers(&a, 1);
        numbers(&b, 1);
        __m128d f = _mm_loadu_pd(a.f), g = _mm_loadu_pd(b.f);
#define DBL(call, e) TWO(_mm_castpd_si128(call), 2, e)
        DBL(_mm_sub_pd(f, g), m.f[i] = a.f[i] - b.f[i]);
        DBL(_mm_mul_sd(f, g), m.f[i] = i ? a.f[1] : a.f[0] * b.f[0]);
        DBL(_mm_unpackhi_pd(f, g), m.f[i] = i ? b.f[1] : a.f[1]);
        DBL(_mm_cvtps_pd(_mm_cvtpd_ps(f)), m.f[i] = (double)(float)a.f[i]);
        DBL(_mm_max_pd(f, g), m.f[i] = a.f[i] > b.f[i] ? a.f[i] : b.f[i]);
        NUMBER(_mm_cvttsd_si32(g), (int)b.f[0]);
        int ints[4];
        __attribute__((aligned(16))) double mem[2];
        mem[0] = 1.5;
        mem[1] = a.f[0];
        _mm_store_pd(mem, _mm_loadr_pd(mem));
        m.f[0] = a.f[0];
        m.f[1] = 1.5;
        SAME(mem, &m, 16);
        _mm_stream_si32(ints, k);
        _mm_stream_pd(mem, f);
        _mm_sfence();
        NUMBER(ints[0], k);
        SAME(mem, a.f, 16);
    }
#ifdef __MMX__
    __m64 p = _mm_set_pi16(4, 3, 2, 1), q = _mm_set1_pi16(300);
    __m64 u = _mm_add_pi16(_mm_mullo_pi16(p, q), _mm_srli_si64(p, 16));
    static const uint16_t want[4] = {302, 603, 904, 1200};
    SAME(&u, want, 8);
    _mm_empty();
#endif
}

__attribute__((target("sse4.2,popcnt,ssse3"))) static void sse42(void) {
    Bytes a, b, c, r, m;
    for (int k = 0; k < 200; k++) {
        fill(&a);
        fill(&b);
        fill(&c);
        __m128i x = _mm_loadu_si128((const __m128i *)&a), y = _mm_loadu_si128((const __m128i *)&b), z = _mm_loadu_si128((const __m128i *)&c);
        TWO(_mm_shuffle_epi8(x, y), 16, m.ub[i] = b.ub[i] & 128 ? 0 : a.ub[b.ub[i] & 15]);
        TWO(_mm_abs_epi16(x), 8, m.uw[i] = (uint16_t)(a.w[i] < 0 ? -a.w[i] : a.w[i]));
        TWO(_mm_alignr_epi8(x, y, 6), 16, m.ub[i] = i + 6 < 16 ? b.ub[i + 6] : a.ub[i - 10]);
        TWO(_mm_hadd_epi32(x, y), 4, m.ud[i] = i < 2 ? a.ud[2 * i] + a.ud[2 * i + 1] : b.ud[2 * i - 4] + b.ud[2 * i - 3]);
        TWO(_mm_maddubs_epi16(x, y), 8, m.w[i] = (int16_t)sat(a.ub[2 * i] * b.b[2 * i] + a.ub[2 * i + 1] * b.b[2 * i + 1], -32768, 32767));
        TWO(_mm_mulhrs_epi16(x, y), 8, m.w[i] = (int16_t)((((a.w[i] * b.w[i]) >> 14) + 1) >> 1));
        TWO(_mm_sign_epi8(x, y), 16, m.b[i] = (int8_t)(b.b[i] < 0 ? -a.b[i] : b.b[i] ? a.b[i] : 0));
        TWO(_mm_blendv_epi8(x, y, z), 16, m.ub[i] = c.ub[i] & 128 ? b.ub[i] : a.ub[i]);
        TWO(_mm_blend_epi16(x, y, 0x5a), 8, m.uw[i] = (0x5a >> i) & 1 ? b.uw[i] : a.uw[i]);
        TWO(_mm_mullo_epi32(x, y), 4, m.ud[i] = a.ud[i] * b.ud[i]);
        TWO(_mm_mul_epi32(x, y), 2, m.q[i] = (int64_t)a.d[2 * i] * b.d[2 * i]);
        TWO(_mm_min_epi8(x, y), 16, m.b[i] = a.b[i] < b.b[i] ? a.b[i] : b.b[i]);
        TWO(_mm_max_epu32(x, y), 4, m.ud[i] = a.ud[i] > b.ud[i] ? a.ud[i] : b.ud[i]);
        TWO(_mm_cvtepi8_epi32(x), 4, m.d[i] = a.b[i]);
        TWO(_mm_cvtepu16_epi64(x), 2, m.uq[i] = a.uw[i]);
        TWO(_mm_packus_epi32(x, y), 8, m.uw[i] = (uint16_t)sat(i < 4 ? a.d[i] : b.d[i - 4], 0, 65535));
        TWO(_mm_cmpgt_epi64(x, y), 2, m.uq[i] = a.q[i] > b.q[i] ? ~0ull : 0);
        TWO(_mm_cmpeq_epi64(x, y), 2, m.uq[i] = a.q[i] == b.q[i] ? ~0ull : 0);
        TWO(_mm_insert_epi8(x, k, 9), 16, m.ub[i] = i == 9 ? (uint8_t)k : a.ub[i]);
        TWO(_mm_insert_epi32(x, k, 3), 4, m.ud[i] = i == 3 ? (uint32_t)k : a.ud[i]);
        NUMBER(_mm_extract_epi8(x, 13), a.ub[13]);
        NUMBER((uint32_t)_mm_extract_epi32(x, 2), a.ud[2]);
        NUMBER(_mm_testz_si128(x, y), ((a.uq[0] & b.uq[0]) | (a.uq[1] & b.uq[1])) == 0);
        NUMBER(_mm_testc_si128(x, x), 1);
        NUMBER(_mm_popcnt_u32(a.ud[0]), __builtin_popcount(a.ud[0]));
        uint32_t crc = 0x1234, own = 0x1234;
        for (int i = 0; i < 4; i++) {
            crc = _mm_crc32_u8(crc, a.ub[i]);
            own ^= a.ub[i];
            for (int j = 0; j < 8; j++) own = own >> 1 ^ (own & 1 ? 0x82f63b78u : 0);
        }
        NUMBER(crc, own);
        NUMBER(_mm_crc32_u32(0x1234, a.ud[0]), own);
        numbers(&a, 0);
        FLT(_mm_floor_ps(_mm_loadu_ps(a.s)), 4, m.s[i] = __builtin_floorf(a.s[i]));
        FLT(_mm_insert_ps(_mm_loadu_ps(a.s), _mm_set1_ps(3.0f), 0x20), 4, m.s[i] = i == 2 ? 3.0f : a.s[i]);
        float dot = a.s[0] * a.s[0] + a.s[1] * a.s[1] + (a.s[2] * a.s[2] + a.s[3] * a.s[3]);
        FLT(_mm_dp_ps(_mm_loadu_ps(a.s), _mm_loadu_ps(a.s), 0xf1), 4, m.s[i] = i ? 0.0f : dot);
    }
    __m128i needle = _mm_setr_epi8('a', 'e', 'i', 'o', 'u', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    __m128i text = _mm_loadu_si128((const __m128i *)"rhythm and blues");
    NUMBER(_mm_cmpistri(needle, text, _SIDD_CMP_EQUAL_ANY), 7);
    NUMBER(_mm_cmpestri(needle, 5, text, 7, _SIDD_CMP_EQUAL_ANY), 16);
    NUMBER(_mm_cmpestrc(needle, 5, text, 9, _SIDD_CMP_EQUAL_ANY), 1);
}

#define WIDE(call, n, e) do { _mm256_storeu_si256((__m256i *)&r, call); EACH(n, e) SAME(&r, &m, 32); } while (0)
__attribute__((target("avx2,fma,bmi,bmi2,lzcnt,f16c"))) static void avx2(void) {
    Bytes a, b, c, r, m;
    for (int k = 0; k < 200; k++) {
        fill(&a);
        fill(&b);
        fill(&c);
        __m256i x = _mm256_loadu_si256((const __m256i *)&a), y = _mm256_loadu_si256((const __m256i *)&b), z = _mm256_loadu_si256((const __m256i *)&c);
        WIDE(_mm256_add_epi16(x, y), 16, m.uw[i] = (uint16_t)(a.uw[i] + b.uw[i]));
        WIDE(_mm256_sub_epi8(x, y), 32, m.ub[i] = (uint8_t)(a.ub[i] - b.ub[i]));
        WIDE(_mm256_mullo_epi32(x, y), 8, m.ud[i] = a.ud[i] * b.ud[i]);
        WIDE(_mm256_and_si256(x, _mm256_or_si256(y, z)), 4, m.uq[i] = a.uq[i] & (b.uq[i] | c.uq[i]));
        WIDE(_mm256_cmpgt_epi8(x, y), 32, m.ub[i] = a.b[i] > b.b[i] ? 255 : 0);
        WIDE(_mm256_shuffle_epi8(x, y), 32, m.ub[i] = b.ub[i] & 128 ? 0 : a.ub[(i & 16) + (b.ub[i] & 15)]);
        WIDE(_mm256_permute4x64_epi64(x, 0x4b), 4, m.uq[i] = a.uq[(0x4b >> (2 * i)) & 3]);
        WIDE(_mm256_permute2x128_si256(x, y, 0x21), 4, m.uq[i] = i < 2 ? a.uq[2 + i] : b.uq[i - 2]);
        WIDE(_mm256_permutevar8x32_epi32(x, y), 8, m.ud[i] = a.ud[b.ud[i] & 7]);
        WIDE(_mm256_unpacklo_epi8(x, y), 32, m.ub[i] = ((i & 1) ? b.ub : a.ub)[(i & 16) + (i & 15) / 2]);
        WIDE(_mm256_packus_epi16(x, y), 32, m.ub[i] = (uint8_t)sat(((i & 8) ? b.w : a.w)[(i & 16) / 2 + (i & 7)], 0, 255));
        WIDE(_mm256_alignr_epi8(x, y, 5), 32, m.ub[i] = (i & 15) + 5 < 16 ? b.ub[i + 5] : a.ub[i - 11]);
        WIDE(_mm256_blendv_epi8(x, y, z), 32, m.ub[i] = c.ub[i] & 128 ? b.ub[i] : a.ub[i]);
        WIDE(_mm256_blend_epi32(x, y, 0x96), 8, m.ud[i] = (0x96 >> i) & 1 ? b.ud[i] : a.ud[i]);
        WIDE(_mm256_sllv_epi32(x, _mm256_set1_epi32(k % 40)), 8, m.ud[i] = k % 40 > 31 ? 0 : a.ud[i] << (k % 40));
        WIDE(_mm256_srai_epi16(x, 4), 16, m.w[i] = (int16_t)(a.w[i] >> 4));
        WIDE(_mm256_cvtepu8_epi16(_mm256_castsi256_si128(x)), 16, m.uw[i] = a.ub[i]);
        WIDE(_mm256_cvtepi32_epi64(_mm256_extracti128_si256(x, 1)), 4, m.q[i] = a.d[4 + i]);
        WIDE(_mm256_inserti128_si256(x, _mm256_castsi256_si128(y), 1), 4, m.uq[i] = i < 2 ? a.uq[i] : b.uq[i - 2]);
        WIDE(_mm256_broadcastb_epi8(_mm256_castsi256_si128(x)), 32, m.ub[i] = a.ub[0]);
        WIDE(_mm256_set_epi32(7, 6, 5, k, 3, 2, 1, 0), 8, m.d[i] = i == 4 ? k : i);
        WIDE(_mm256_set1_epi16((short)k), 16, m.w[i] = (int16_t)k);
        WIDE(_mm256_sad_epu8(x, _mm256_setzero_si256()), 4, unsigned n = 0; for (int j = 0; j < 8; j++) n += a.ub[8 * i + j]; m.uq[i] = n);
        WIDE(_mm256_madd_epi16(x, y), 8, m.ud[i] = (uint32_t)(a.w[2 * i] * b.w[2 * i]) + (uint32_t)(a.w[2 * i + 1] * b.w[2 * i + 1]));
        unsigned mask = 0;
        EACH(32, mask |= (unsigned)(a.ub[i] >> 7) << i)
        NUMBER((unsigned)_mm256_movemask_epi8(x), mask);
        NUMBER(_mm256_testz_si256(x, x), 0);
        static const int table[8] = {10, 11, 12, 13, 14, 15, 16, 17};
        WIDE(_mm256_i32gather_epi32(table, _mm256_and_si256(x, _mm256_set1_epi32(7)), 4), 8, m.d[i] = 10 + (int)(a.ud[i] & 7));
        memset(&r, 0, 32);
        memset(&m, 0, 32);
        int out[8] = {0}, own[8] = {0};
        _mm256_maskstore_epi32(out, y, x);
        EACH(8, if (b.ud[i] >> 31) own[i] = a.d[i])
        SAME(out, own, 32);
        WIDE(_mm256_maskload_epi32(a.d, y), 8, m.ud[i] = b.ud[i] >> 31 ? a.ud[i] : 0);
        NUMBER(_blsr_u32(a.ud[0]), a.ud[0] & (a.ud[0] - 1));
        NUMBER(_andn_u32(a.ud[0], b.ud[0]), ~a.ud[0] & b.ud[0]);
        NUMBER(_tzcnt_u32(a.ud[0] | 1u << 31), __builtin_ctz(a.ud[0] | 1u << 31));
        NUMBER(_lzcnt_u32(a.ud[0]), a.ud[0] ? __builtin_clz(a.ud[0]) : 32);
        NUMBER(_bzhi_u32(a.ud[0], 9), a.ud[0] & 0x1ff);
        uint32_t ext = 0;
        for (int i = 0, j = 0; i < 32; i++) if (b.ud[0] >> i & 1) ext |= (a.ud[0] >> i & 1) << j++;
        NUMBER(_pext_u32(a.ud[0], b.ud[0]), ext);

        numbers(&a, 0);
        numbers(&b, 0);
        numbers(&c, 0);
        __m256 s = _mm256_loadu_ps(a.s), t = _mm256_loadu_ps(b.s), u = _mm256_loadu_ps(c.s);
#define FLT8(call, e) WIDE(_mm256_castps_si256(call), 8, e)
        FLT8(_mm256_fmadd_ps(s, t, u), m.s[i] = __builtin_fmaf(a.s[i], b.s[i], c.s[i]));
        FLT8(_mm256_fnmadd_ps(s, t, u), m.s[i] = __builtin_fmaf(-a.s[i], b.s[i], c.s[i]));
        FLT8(_mm256_fmsub_ps(s, t, u), m.s[i] = __builtin_fmaf(a.s[i], b.s[i], -c.s[i]));
        FLT8(_mm256_sub_ps(_mm256_mul_ps(s, t), u), float p = a.s[i] * b.s[i]; m.s[i] = p - c.s[i]);
        FLT8(_mm256_cmp_ps(s, t, _CMP_LT_OQ), m.ud[i] = a.s[i] < b.s[i] ? ~0u : 0);
        FLT8(_mm256_hadd_ps(s, t), const float *p = (i & 2) ? b.s : a.s; int j = (i & 4) + 2 * (i & 1); m.s[i] = p[j] + p[j + 1]);
        FLT8(_mm256_round_ps(s, _MM_FROUND_TO_ZERO | _MM_FROUND_NO_EXC), m.s[i] = __builtin_truncf(a.s[i]));
        FLT8(_mm256_cvtepi32_ps(_mm256_cvttps_epi32(s)), m.s[i] = (float)(int)a.s[i]);
        FLT8(_mm256_permute_ps(s, 0x1b), m.s[i] = a.s[(i & 4) + 3 - (i & 3)]);
        FLT8(_mm256_cvtph_ps(_mm256_cvtps_ph(_mm256_set1_ps((float)k / 4), 0)), m.s[i] = (float)k / 4);
        FLT8(_mm256_broadcast_ss(&a.s[3]), m.s[i] = a.s[3]);
        numbers(&a, 1);
        WIDE(_mm256_castpd_si256(_mm256_add_pd(_mm256_loadu_pd(a.f), _mm256_set1_pd(0.5))), 4, m.f[i] = a.f[i] + 0.5);
        float sum8 = 0;
        EACH(8, sum8 += b.s[i])
        __m128 h = _mm_add_ps(_mm256_castps256_ps128(t), _mm256_extractf128_ps(t, 1));
        h = _mm_hadd_ps(h, h);
        h = _mm_hadd_ps(h, h);
        NUMBER((int)_mm_cvtss_f32(h), (int)sum8);
    }
    _mm256_zeroupper();
}

/* FIPS 197, appendix B. */
__attribute__((target("aes,pclmul"))) static void aes(void) {
    static const uint8_t in[16] = {0x19, 0x3d, 0xe3, 0xbe, 0xa0, 0xf4, 0xe2, 0x2b, 0x9a, 0xc6, 0x8d, 0x2a, 0xe9, 0xf8, 0x48, 0x08};
    static const uint8_t key[16] = {0xa0, 0xfa, 0xfe, 0x17, 0x88, 0x54, 0x2c, 0xb1, 0x23, 0xa3, 0x39, 0x39, 0x2a, 0x6c, 0x76, 0x05};
    static const uint8_t out[16] = {0xa4, 0x9c, 0x7f, 0xf2, 0x68, 0x9f, 0x35, 0x2b, 0x6b, 0x5b, 0xea, 0x43, 0x02, 0x6a, 0x50, 0x49};
    __m128i r = _mm_aesenc_si128(_mm_loadu_si128((const __m128i *)in), _mm_loadu_si128((const __m128i *)key));
    SAME(&r, out, 16);
    /* 3 times 5 without carries. */
    r = _mm_clmulepi64_si128(_mm_set_epi64x(0, 3), _mm_set_epi64x(5, 0), 0x10);
    NUMBER((uint32_t)_mm_cvtsi128_si32(r), 15);
}

__attribute__((target("avx512f,avx512vl,avx512bw,avx512dq"))) static void avx512(void) {
    Bytes a, b, r, m;
    for (int k = 0; k < 100; k++) {
        fill(&a);
        fill(&b);
        __m256i x = _mm256_loadu_si256((const __m256i *)&a), y = _mm256_loadu_si256((const __m256i *)&b);
        uint8_t mask = (uint8_t)next();
        WIDE(_mm256_mask_add_epi32(x, mask, x, y), 8, m.ud[i] = mask >> i & 1 ? a.ud[i] + b.ud[i] : a.ud[i]);
        WIDE(_mm256_maskz_sub_epi32(mask, x, y), 8, m.ud[i] = mask >> i & 1 ? a.ud[i] - b.ud[i] : 0);
        WIDE(_mm256_ternarylogic_epi32(x, y, y, 0x3c), 8, m.ud[i] = a.ud[i] ^ b.ud[i]);
        uint8_t less = 0;
        EACH(8, less |= (uint8_t)(a.ud[i] < b.ud[i]) << i)
        NUMBER(_mm256_cmplt_epu32_mask(x, y), less);
    }
}

static void other(void) {
    uint64_t before = __rdtsc();
    _mm_pause();
    _mm_mfence();
    _mm_lfence();
    NUMBER(__rdtsc() >= before, 1);
    unsigned mode = _mm_getcsr();
    _mm_setcsr(mode | 0x8040);
    NUMBER(_mm_getcsr(), mode | 0x8040);
    _mm_setcsr(mode);
    unsigned sum;
    unsigned char c = _addcarry_u32(1, 0xffffffffu, 5, &sum);
    NUMBER(c, 1);
    NUMBER(sum, 5);
    c = _subborrow_u32(1, 3, 3, &sum);
    NUMBER(c, 1);
    NUMBER(sum, 0xffffffffu);
}

int main(void) {
    __builtin_cpu_init();
    sse2();
    other();
#define WHEN(x, f) if (x) f(); else printf("skipped: %s\n", #f)
    WHEN(__builtin_cpu_supports("sse4.2") && __builtin_cpu_supports("popcnt"), sse42);
    WHEN(__builtin_cpu_supports("aes") && __builtin_cpu_supports("pclmul"), aes);
    WHEN(__builtin_cpu_supports("avx2") && __builtin_cpu_supports("fma") && __builtin_cpu_supports("bmi2"), avx2);
    WHEN(__builtin_cpu_supports("avx512vl") && __builtin_cpu_supports("avx512bw") && __builtin_cpu_supports("avx512dq"), avx512);
    printf(wrong ? "%d wrong\n" : "ok\n", wrong);
    return wrong != 0;
}
