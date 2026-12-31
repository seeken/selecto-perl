#define PERL_NO_GET_CONTEXT
#include "EXTERN.h"
#include "perl.h"
#include "XSUB.h"

#include <errno.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>
#elif defined(__x86_64__) && (defined(__GNUC__) || defined(__clang__))
#include <emmintrin.h>
#endif

/* --------------------------------------------------------------------------
 * Analytics kernels (Selecto::Analytics::Pipeline)
 * -------------------------------------------------------------------------- */

enum {
    OP_PERCENT_OF_TOTAL           = 1,
    OP_PERCENT_CHANGE             = 2,
    OP_PERCENTAGE_POINT_CHANGE    = 3,
    OP_INDEX_TO_FIRST             = 4,
    OP_CUMULATIVE                 = 5,
    OP_MOVING_AVERAGE             = 6,
    OP_EXPONENTIAL_MOVING_AVERAGE = 7,
    OP_MIN_MAX                    = 8,
    OP_Z_SCORE                    = 9
};

static int parse_exact_number(const char *s, STRLEN len, double *out) {
    STRLEN i = 0;
    int has_digit = 0;
    char *end = NULL;
    double v;

    if (len == 0) return 0;
    if (s[i] == '-') i++;
    while (i < len && s[i] >= '0' && s[i] <= '9') {
        has_digit = 1;
        i++;
    }
    if (i < len && s[i] == '.') {
        i++;
        while (i < len && s[i] >= '0' && s[i] <= '9') {
            has_digit = 1;
            i++;
        }
    }
    if (i != len || !has_digit) return 0;
    v = strtod(s, &end);
    if (!isfinite(v)) return 0;
    *out = v;
    return 1;
}

static int extract_number_sv(pTHX_ SV *sv, double *out_val, uint8_t *out_valid) {
    if (!sv || sv == &PL_sv_undef) {
        *out_valid = 0;
        *out_val = 0.0;
        return 1;
    }
    if (SvMAGICAL(sv)) return 0;
    if (!SvOK(sv)) {
        *out_valid = 0;
        *out_val = 0.0;
        return 1;
    }
    if (SvROK(sv)) return 0;
    if (SvIOK(sv) && !SvPOK(sv)) {
        *out_val = SvIOK_UV(sv) ? (double)SvUVX(sv) : (double)SvIVX(sv);
        *out_valid = 1;
        return 1;
    }
    if (SvNOK(sv) && !SvPOK(sv)) {
        double v = SvNVX(sv);
        if (!isfinite(v)) return 0;
        *out_val = v;
        *out_valid = 1;
        return 1;
    }
    {
        STRLEN len = 0;
        const char *s = SvPV_const(sv, len);
        double v = 0.0;
        if (!parse_exact_number(s, len, &v)) return 0;
        *out_val = v;
        *out_valid = 1;
        return 1;
    }
}

static int apply_op(
    int op,
    double param,
    size_t n,
    double *cur,
    uint8_t *valid,
    double *scratch_val,
    uint8_t *scratch_valid
) {
    size_t i;

    switch (op) {
    case OP_PERCENT_OF_TOTAL: {
        double total = 0.0;
        for (i = 0; i < n; i++) {
            if (valid[i]) total += cur[i];
        }
        if (total == 0.0) {
            memset(valid, 0, n);
        } else {
            for (i = 0; i < n; i++) {
                if (valid[i]) cur[i] = (cur[i] / total) * 100.0;
            }
        }
        return 1;
    }
    case OP_PERCENT_CHANGE:
    case OP_PERCENTAGE_POINT_CHANGE: {
        int is_pct = (op == OP_PERCENT_CHANGE);
        if (n > 0) {
            scratch_valid[0] = 0;
            scratch_val[0] = 0.0;
        }
        for (i = 1; i < n; i++) {
            if (!valid[i] || !valid[i - 1] || (is_pct && cur[i - 1] == 0.0)) {
                scratch_valid[i] = 0;
                scratch_val[i] = 0.0;
            } else if (is_pct) {
                scratch_valid[i] = 1;
                scratch_val[i] = ((cur[i] - cur[i - 1]) / cur[i - 1]) * 100.0;
            } else {
                scratch_valid[i] = 1;
                scratch_val[i] = cur[i] - cur[i - 1];
            }
        }
        if (n > 0) {
            memcpy(cur, scratch_val, n * sizeof(double));
            memcpy(valid, scratch_valid, n);
        }
        return 1;
    }
    case OP_INDEX_TO_FIRST: {
        int found = 0;
        double baseline = 0.0;
        for (i = 0; i < n; i++) {
            if (valid[i] && cur[i] != 0.0) {
                baseline = cur[i];
                found = 1;
                break;
            }
        }
        if (!found) {
            memset(valid, 0, n);
        } else {
            for (i = 0; i < n; i++) {
                if (valid[i]) cur[i] = (cur[i] / baseline) * 100.0;
            }
        }
        return 1;
    }
    case OP_CUMULATIVE: {
        double running = 0.0;
        for (i = 0; i < n; i++) {
            if (valid[i]) {
                running += cur[i];
                cur[i] = running;
            }
        }
        return 1;
    }
    case OP_MOVING_AVERAGE: {
        /* Van Herk / Gil-Werman O(N) prefix/suffix blocks: zero subtraction cancellation. */
        size_t w;
        double *prefix_sum;
        double *suffix_sum;
        size_t *prefix_cnt;
        size_t *suffix_cnt;
        size_t b;

        if (!isfinite(param) || param < 2.0 || param > 1e15) return 0;
        w = (size_t)param;
        if (w < 2) return 0;
        if (n == 0) return 1;
        if (w > n) w = n;

        prefix_sum = (double *)malloc(n * sizeof(double));
        suffix_sum = (double *)malloc(n * sizeof(double));
        prefix_cnt = (size_t *)malloc(n * sizeof(size_t));
        suffix_cnt = (size_t *)malloc(n * sizeof(size_t));
        if (!prefix_sum || !suffix_sum || !prefix_cnt || !suffix_cnt) {
            free(prefix_sum);
            free(suffix_sum);
            free(prefix_cnt);
            free(suffix_cnt);
            return 0;
        }

        for (b = 0; b < n; b += w) {
            size_t end = b + w;
            double s = 0.0;
            size_t c = 0;
            size_t j;
            if (end > n) end = n;
            for (j = b; j < end; j++) {
                if (valid[j]) {
                    s += cur[j];
                    c++;
                }
                prefix_sum[j] = s;
                prefix_cnt[j] = c;
            }
            s = 0.0;
            c = 0;
            j = end;
            while (j > b) {
                j--;
                if (valid[j]) {
                    s += cur[j];
                    c++;
                }
                suffix_sum[j] = s;
                suffix_cnt[j] = c;
            }
        }

        for (i = 0; i < n; i++) {
            size_t start;
            double total;
            size_t cnt;
            if (!valid[i]) {
                scratch_valid[i] = 0;
                scratch_val[i] = 0.0;
                continue;
            }
            start = (i + 1 >= w) ? (i + 1 - w) : 0;
            if (start / w == i / w) {
                total = prefix_sum[i];
                cnt = prefix_cnt[i];
            } else {
                total = suffix_sum[start] + prefix_sum[i];
                cnt = suffix_cnt[start] + prefix_cnt[i];
            }
            if (cnt > 0) {
                scratch_valid[i] = 1;
                scratch_val[i] = total / (double)cnt;
            } else {
                scratch_valid[i] = 0;
                scratch_val[i] = 0.0;
            }
        }

        memcpy(cur, scratch_val, n * sizeof(double));
        memcpy(valid, scratch_valid, n);
        free(prefix_sum);
        free(suffix_sum);
        free(prefix_cnt);
        free(suffix_cnt);
        return 1;
    }
    case OP_EXPONENTIAL_MOVING_AVERAGE: {
        double alpha = param;
        double one_minus = 1.0 - alpha;
        int has_prev = 0;
        double prev = 0.0;
        if (!isfinite(alpha)) return 0;
        for (i = 0; i < n; i++) {
            if (!valid[i]) continue;
            if (has_prev) {
                prev = (alpha * cur[i]) + (one_minus * prev);
            } else {
                prev = cur[i];
                has_prev = 1;
            }
            cur[i] = prev;
        }
        return 1;
    }
    case OP_MIN_MAX: {
        int found = 0;
        double mn = 0.0, mx = 0.0;
        for (i = 0; i < n; i++) {
            if (!valid[i]) continue;
            if (!found) {
                mn = mx = cur[i];
                found = 1;
            } else {
                if (cur[i] < mn) mn = cur[i];
                if (cur[i] > mx) mx = cur[i];
            }
        }
        if (!found || mx == mn) {
            memset(valid, 0, n);
        } else {
            double span = mx - mn;
            for (i = 0; i < n; i++) {
                if (valid[i]) cur[i] = ((cur[i] - mn) / span) * 100.0;
            }
        }
        return 1;
    }
    case OP_Z_SCORE: {
        double sum = 0.0;
        size_t cnt = 0;
        double mean, var_sum = 0.0, dev;
        for (i = 0; i < n; i++) {
            if (valid[i]) {
                sum += cur[i];
                cnt++;
            }
        }
        if (cnt == 0) {
            memset(valid, 0, n);
            return 1;
        }
        mean = sum / (double)cnt;
        for (i = 0; i < n; i++) {
            if (valid[i]) {
                double d = cur[i] - mean;
                var_sum += d * d;
            }
        }
        dev = sqrt(var_sum / (double)cnt);
        if (dev == 0.0) {
            memset(valid, 0, n);
        } else {
            for (i = 0; i < n; i++) {
                if (valid[i]) cur[i] = (cur[i] - mean) / dev;
            }
        }
        return 1;
    }
    default:
        return 0;
    }
}

static SV *preserve_raw_number_sv(pTHX_ SV *src, double fallback_val) {
    if (src && SvIOK(src) && !SvPOK(src)) {
        return SvIOK_UV(src) ? newSVuv(SvUVX(src)) : newSViv(SvIVX(src));
    }
    if (src && SvPOK(src)) {
        STRLEN len = 0;
        const char *s = SvPV_const(src, len);
        size_t start = (len > 0 && s[0] == '-') ? 1 : 0;
        int all_digits = (len > start);
        size_t j;
        for (j = start; j < len; j++) {
            if (s[j] < '0' || s[j] > '9') {
                all_digits = 0;
                break;
            }
        }
        if (all_digits) {
            char *end = NULL;
            long long parsed;
            errno = 0;
            parsed = strtoll(s, &end, 10);
            if (errno != ERANGE && end == s + len) {
                return newSViv((IV)parsed);
            }
            return newSVpvn(s, len);
        }
        /* Preserve high-precision decimals (>15 significant digits) without double truncation. */
        {
            size_t sig = 0;
            for (j = start; j < len; j++) {
                if (s[j] >= '0' && s[j] <= '9') {
                    if (sig > 0 || s[j] != '0') sig++;
                }
            }
            if (sig > 15) return newSVpvn(s, len);
        }
    }
    return newSVnv(fallback_val);
}

static AV *build_raw_av_from_src(
    pTHX_
    AV *src_av,
    SSize_t col_index,
    const double *vals,
    const uint8_t *valid,
    size_t n
) {
    AV *av = newAV();
    size_t i;
    if (n > 0) av_extend(av, (SSize_t)(n - 1));
    if (col_index < 0) {
        SV **arr = AvARRAY(src_av);
        for (i = 0; i < n; i++) {
            SV *el = valid[i] ? preserve_raw_number_sv(aTHX_ arr[i], vals[i]) : newSV(0);
            av_store(av, (SSize_t)i, el);
        }
    } else {
        SV **rows = AvARRAY(src_av);
        for (i = 0; i < n; i++) {
            SV *el;
            if (!valid[i]) {
                el = newSV(0);
            } else {
                AV *row_av = (AV *)SvRV(rows[i]);
                SV *cell_sv = (col_index <= av_len(row_av)) ? AvARRAY(row_av)[col_index] : NULL;
                el = preserve_raw_number_sv(aTHX_ cell_sv, vals[i]);
            }
            av_store(av, (SSize_t)i, el);
        }
    }
    return av;
}

static AV *build_av_from_doubles(pTHX_ const double *vals, const uint8_t *valid, size_t n) {
    AV *av = newAV();
    size_t i;
    if (n > 0) av_extend(av, (SSize_t)(n - 1));
    for (i = 0; i < n; i++) {
        SV *el = valid[i] ? newSVnv(vals[i]) : newSV(0);
        av_store(av, (SSize_t)i, el);
    }
    return av;
}

static SV *run_analytics_xs(
    pTHX_
    AV *src_av,
    SSize_t col_index,
    AV *ops_av
) {
    SSize_t n_signed;
    SSize_t n_ops;
    size_t n;
    double *raw_val = NULL;
    uint8_t *raw_valid = NULL;
    double *cur_val = NULL;
    uint8_t *cur_valid = NULL;
    double *scratch_val = NULL;
    uint8_t *scratch_valid = NULL;
    int ops_code[16];
    double ops_param[16];
    SSize_t oi;
    size_t i;
    AV *pair;
    AV *raw_out;
    AV *val_out;

    if (SvMAGICAL((SV *)src_av) || SvOBJECT((SV *)src_av) ||
        SvMAGICAL((SV *)ops_av) || SvOBJECT((SV *)ops_av))
        return &PL_sv_undef;
    n_signed = av_len(src_av) + 1;
    n_ops = av_len(ops_av) + 1;
    if (n_signed < 0 || n_ops < 0 || n_ops > 16) return &PL_sv_undef;
    n = (size_t)n_signed;
    for (oi = 0; oi < n_ops; oi++) {
        SV **entry = av_fetch(ops_av, oi, 0);
        AV *op_av;
        SV **c_sv;
        SV **p_sv;
        if (!entry || !*entry || SvMAGICAL(*entry) || !SvROK(*entry) ||
            SvOBJECT(SvRV(*entry)) || SvMAGICAL(SvRV(*entry)) || SvTYPE(SvRV(*entry)) != SVt_PVAV)
            return &PL_sv_undef;
        op_av = (AV *)SvRV(*entry);
        c_sv = av_fetch(op_av, 0, 0);
        if (!c_sv || !*c_sv || SvMAGICAL(*c_sv) || SvROK(*c_sv) || !SvOK(*c_sv)) return &PL_sv_undef;
        ops_code[oi] = (int)SvIV(*c_sv);
        p_sv = av_fetch(op_av, 1, 0);
        if (p_sv && *p_sv && (SvMAGICAL(*p_sv) || SvROK(*p_sv))) return &PL_sv_undef;
        ops_param[oi] = (p_sv && *p_sv && SvOK(*p_sv)) ? SvNV(*p_sv) : 0.0;
    }

    if (n > 0) {
        raw_val = (double *)malloc(n * sizeof(double));
        raw_valid = (uint8_t *)malloc(n);
        cur_val = (double *)malloc(n * sizeof(double));
        cur_valid = (uint8_t *)malloc(n);
        scratch_val = (double *)malloc(n * sizeof(double));
        scratch_valid = (uint8_t *)malloc(n);
        if (!raw_val || !raw_valid || !cur_val || !cur_valid || !scratch_val || !scratch_valid) {
            goto fail;
        }
    }

    if (col_index < 0) {
        SV **arr = AvARRAY(src_av);
        for (i = 0; i < n; i++) {
            if (!extract_number_sv(aTHX_ arr[i], &raw_val[i], &raw_valid[i]))
                goto fail;
        }
    } else {
        SV **rows = AvARRAY(src_av);
        for (i = 0; i < n; i++) {
            SV *row_sv = rows[i];
            AV *row_av;
            SV *cell_sv;
            if (!row_sv || !SvROK(row_sv) || SvMAGICAL(row_sv) ||
                SvOBJECT(SvRV(row_sv)) || SvMAGICAL(SvRV(row_sv)) || SvTYPE(SvRV(row_sv)) != SVt_PVAV)
                goto fail;
            row_av = (AV *)SvRV(row_sv);
            cell_sv = (col_index <= av_len(row_av)) ? AvARRAY(row_av)[col_index] : NULL;
            if (!extract_number_sv(aTHX_ cell_sv, &raw_val[i], &raw_valid[i]))
                goto fail;
        }
    }

    if (n > 0) {
        memcpy(cur_val, raw_val, n * sizeof(double));
        memcpy(cur_valid, raw_valid, n);
    }

    for (oi = 0; oi < n_ops; oi++) {
        if (!apply_op(ops_code[oi], ops_param[oi], n, cur_val, cur_valid, scratch_val, scratch_valid))
            goto fail;
    }

    raw_out = build_raw_av_from_src(aTHX_ src_av, col_index, raw_val, raw_valid, n);
    val_out = (n_ops == 0)
        ? build_raw_av_from_src(aTHX_ src_av, col_index, raw_val, raw_valid, n)
        : build_av_from_doubles(aTHX_ cur_val, cur_valid, n);

    free(raw_val);
    free(raw_valid);
    free(cur_val);
    free(cur_valid);
    free(scratch_val);
    free(scratch_valid);

    pair = newAV();
    av_extend(pair, 1);
    av_store(pair, 0, newRV_noinc((SV *)raw_out));
    av_store(pair, 1, newRV_noinc((SV *)val_out));
    return newRV_noinc((SV *)pair);

fail:
    free(raw_val);
    free(raw_valid);
    free(cur_val);
    free(cur_valid);
    free(scratch_val);
    free(scratch_valid);
    return &PL_sv_undef;
}

/* --------------------------------------------------------------------------
 * CSV / TSV fast encoder (Selecto::API::ResultFormatter)
 * -------------------------------------------------------------------------- */

typedef struct {
    char *buf;
    size_t len;
    size_t cap;
    size_t max_bytes;
    int borrowed;
} out_buf_t;

static const char DIGIT_PAIRS[200] = {
    '0','0','0','1','0','2','0','3','0','4','0','5','0','6','0','7','0','8','0','9',
    '1','0','1','1','1','2','1','3','1','4','1','5','1','6','1','7','1','8','1','9',
    '2','0','2','1','2','2','2','3','2','4','2','5','2','6','2','7','2','8','2','9',
    '3','0','3','1','3','2','3','3','3','4','3','5','3','6','3','7','3','8','3','9',
    '4','0','4','1','4','2','4','3','4','4','4','5','4','6','4','7','4','8','4','9',
    '5','0','5','1','5','2','5','3','5','4','5','5','5','6','5','7','5','8','5','9',
    '6','0','6','1','6','2','6','3','6','4','6','5','6','6','6','7','6','8','6','9',
    '7','0','7','1','7','2','7','3','7','4','7','5','7','6','7','7','7','8','7','9',
    '8','0','8','1','8','2','8','3','8','4','8','5','8','6','8','7','8','8','8','9',
    '9','0','9','1','9','2','9','3','9','4','9','5','9','6','9','7','9','8','9','9'
};

static int ob_ensure(out_buf_t *ob, size_t add) {
    size_t need;
    size_t new_cap;
    char *next;
    if (add > ob->max_bytes || ob->len > ob->max_bytes - add) return 0;
    need = ob->len + add;
    if (need <= ob->cap) return 1;
    new_cap = ob->cap ? ob->cap : 4096;
    while (new_cap < need) {
        if (new_cap > ob->max_bytes / 2) {
            new_cap = ob->max_bytes;
            break;
        }
        new_cap *= 2;
    }
    if (new_cap < need) new_cap = need;
    if (ob->borrowed) {
        next = (char *)malloc(new_cap);
        if (!next) return 0;
        if (ob->len > 0) memcpy(next, ob->buf, ob->len);
        ob->borrowed = 0;
    } else {
        next = (char *)realloc(ob->buf, new_cap);
        if (!next) return 0;
    }
    ob->buf = next;
    ob->cap = new_cap;
    return 1;
}

static inline int ob_putc(out_buf_t *ob, char c) {
    if (ob->len >= ob->max_bytes) return 0;
    if (ob->len + 1 > ob->cap) {
        if (!ob_ensure(ob, 1)) return 0;
    }
    ob->buf[ob->len++] = c;
    return 1;
}

static inline int ob_putmem(out_buf_t *ob, const char *p, size_t n) {
    if (n == 0) return 1;
    if (n > ob->max_bytes || ob->len > ob->max_bytes - n) return 0;
    if (ob->len + n > ob->cap) {
        if (!ob_ensure(ob, n)) return 0;
    }
    memcpy(ob->buf + ob->len, p, n);
    ob->len += n;
    return 1;
}

/* Match \A(?:[\t\r\n]|\p{White_Space}*[=+\-@]) on UTF-8 bytes */
static int is_formula_lead_utf8(const unsigned char *s, size_t len) {
    size_t i = 0;
    if (len == 0) return 0;
    if (s[0] == '\t' || s[0] == '\r' || s[0] == '\n') return 1;
    while (i < len) {
        unsigned char b = s[i];
        if (b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == 0x0B || b == 0x0C) {
            i++;
        } else if (b == 0xC2 && i + 1 < len && (s[i + 1] == 0x85 || s[i + 1] == 0xA0)) {
            i += 2;
        } else if (b == 0xE1 && i + 2 < len && s[i + 1] == 0x9A && s[i + 2] == 0x80) {
            i += 3;
        } else if (b == 0xE2 && i + 2 < len) {
            unsigned char b1 = s[i + 1], b2 = s[i + 2];
            if (b1 == 0x80 && ((b2 >= 0x80 && b2 <= 0x8A) || b2 == 0xA8 || b2 == 0xA9 || b2 == 0xAF)) {
                i += 3;
            } else if (b1 == 0x81 && b2 == 0x9F) {
                i += 3;
            } else {
                break;
            }
        } else if (b == 0xE3 && i + 2 < len && s[i + 1] == 0x80 && s[i + 2] == 0x80) {
            i += 3;
        } else {
            break;
        }
    }
    if (i < len && (s[i] == '=' || s[i] == '+' || s[i] == '-' || s[i] == '@')) {
        return 1;
    }
    return 0;
}

/* Match \A(?:[\t\r\n]|\p{White_Space}*[=+\-@]) on Latin-1 bytes */
static int is_formula_lead_latin1(const unsigned char *s, size_t len) {
    size_t i = 0;
    if (len == 0) return 0;
    if (s[0] == '\t' || s[0] == '\r' || s[0] == '\n') return 1;
    while (i < len) {
        unsigned char b = s[i];
        if (b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == 0x0B || b == 0x0C ||
            b == 0x85 || b == 0xA0) {
            i++;
        } else {
            break;
        }
    }
    if (i < len && (s[i] == '=' || s[i] == '+' || s[i] == '-' || s[i] == '@')) {
        return 1;
    }
    return 0;
}

static int emit_int_cell(out_buf_t *ob, int is_uv, IV iv, UV uv, size_t *tree_bytes, size_t max_bytes) {
    char tmp[32];
    char *p = tmp + sizeof(tmp);
    UV u;
    int neg = 0;
    size_t digits_len;

    if (is_uv) {
        u = uv;
    } else if (iv < 0) {
        neg = 1;
        u = (UV)(-(iv + 1)) + 1;
    } else {
        u = (UV)iv;
    }

    while (u >= 100) {
        unsigned idx = (unsigned)(u % 100) * 2;
        u /= 100;
        *--p = DIGIT_PAIRS[idx + 1];
        *--p = DIGIT_PAIRS[idx];
    }
    if (u >= 10) {
        unsigned idx = (unsigned)u * 2;
        *--p = DIGIT_PAIRS[idx + 1];
        *--p = DIGIT_PAIRS[idx];
    } else {
        *--p = (char)('0' + u);
    }
    if (neg) *--p = '-';

    digits_len = (size_t)((tmp + sizeof(tmp)) - p);
    if (digits_len > max_bytes || *tree_bytes > max_bytes - digits_len) return 0;
    *tree_bytes += digits_len;

    if (neg) {
        if (!ob_putc(ob, '\'')) return 0;
    }
    return ob_putmem(ob, p, digits_len);
}

/* Branchless character classification LUT for delimited cell scanning:
 * bit 0 (1): CSV special (',' '\t' '\r' '\n' '"' or >= 0x80)
 * bit 1 (2): TSV special ('\t' '\r' '\n' '"' or >= 0x80)
 * bit 2 (4): '"'
 * bit 3 (8): >= 0x80 (non-ASCII)
 */
static const uint8_t DELIM_LUT[256] = {
    0,0,0,0,0,0,0,0, 0,3,3,0,0,3,0,0, /* 0x00..0x0F: \t=9, \n=10, \r=13 */
    0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, /* 0x10..0x1F */
    0,0,7,0,0,0,0,0, 0,0,0,0,1,0,0,0, /* 0x20..0x2F: "=0x22(7), ,=0x2C(1) */
    0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, /* 0x30..0x3F */
    0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, /* 0x40..0x4F */
    0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, /* 0x50..0x5F */
    0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, /* 0x60..0x6F */
    0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, /* 0x70..0x7F */
    11,11,11,11,11,11,11,11, 11,11,11,11,11,11,11,11,
    11,11,11,11,11,11,11,11, 11,11,11,11,11,11,11,11,
    11,11,11,11,11,11,11,11, 11,11,11,11,11,11,11,11,
    11,11,11,11,11,11,11,11, 11,11,11,11,11,11,11,11,
    11,11,11,11,11,11,11,11, 11,11,11,11,11,11,11,11,
    11,11,11,11,11,11,11,11, 11,11,11,11,11,11,11,11,
    11,11,11,11,11,11,11,11, 11,11,11,11,11,11,11,11,
    11,11,11,11,11,11,11,11, 11,11,11,11,11,11,11,11
};

static int emit_pv_cell(
    out_buf_t *ob,
    const unsigned char *s,
    size_t len,
    int is_utf8,
    unsigned char sep
) {
    int needs_quote = 0;
    int has_quote = 0;
    int has_non_ascii = 0;
    int formula;
    size_t first_quote = 0;
    size_t i = 0;

    if (len == 0) return 1;

    /* 1-byte formula-guard fast path: skip Unicode White_Space scan for >95% of cells */
    {
        unsigned char c0 = s[0];
        if (c0 == '=' || c0 == '+' || c0 == '-' || c0 == '@' || c0 == '\t' || c0 == '\r' || c0 == '\n') {
            formula = 1;
        } else if (c0 == ' ' || c0 == 0x0B || c0 == 0x0C ||
                   (is_utf8 ? (c0 == 0xC2 || c0 == 0xE1 || c0 == 0xE2 || c0 == 0xE3)
                            : (c0 == 0x85 || c0 == 0xA0))) {
            formula = is_utf8 ? is_formula_lead_utf8(s, len) : is_formula_lead_latin1(s, len);
        } else {
            formula = 0;
        }
    }

    if (len < 16 && (sep == ',' || sep == '\t')) {
        uint8_t mask = (sep == ',') ? 1 : 2;
        uint8_t acc = 0;
        for (i = 0; i < len; i++) {
            acc |= DELIM_LUT[s[i]];
        }
        needs_quote = (acc & mask) != 0;
        has_quote = (acc & 4) != 0;
        has_non_ascii = (acc & 8) != 0;
    } else {
#if defined(__aarch64__)
        if (len >= 16) {
            uint8x16_t v_sep  = vdupq_n_u8(sep);
            uint8x16_t v_tab  = vdupq_n_u8('\t');
            uint8x16_t v_cr   = vdupq_n_u8('\r');
            uint8x16_t v_lf   = vdupq_n_u8('\n');
            uint8x16_t v_quot = vdupq_n_u8('"');
            uint8x16_t v_hi   = vdupq_n_u8(0x80);
            for (; i + 16 <= len; i += 16) {
                uint8x16_t chunk = vld1q_u8(s + i);
                uint8x16_t m_special = vorrq_u8(
                    vorrq_u8(vceqq_u8(chunk, v_sep), vceqq_u8(chunk, v_tab)),
                    vorrq_u8(vceqq_u8(chunk, v_cr), vceqq_u8(chunk, v_lf))
                );
                uint8x16_t m_quote = vceqq_u8(chunk, v_quot);
                uint8x16_t m_hi = vcgeq_u8(chunk, v_hi);
                uint8x16_t m_any = vorrq_u8(vorrq_u8(m_special, m_quote), m_hi);
                if (vmaxvq_u8(m_any)) {
                    needs_quote = 1;
                    if (!has_quote && vmaxvq_u8(m_quote)) {
                        has_quote = 1;
                        first_quote = i;
                    }
                    if (vmaxvq_u8(m_hi)) has_non_ascii = 1;
                    if (has_quote && has_non_ascii) break;
                }
            }
        }
#elif defined(__x86_64__) && (defined(__GNUC__) || defined(__clang__))
        if (len >= 16) {
            __m128i x_sep  = _mm_set1_epi8((char)sep);
            __m128i x_tab  = _mm_set1_epi8('\t');
            __m128i x_cr   = _mm_set1_epi8('\r');
            __m128i x_lf   = _mm_set1_epi8('\n');
            __m128i x_quot = _mm_set1_epi8('"');
            __m128i x_zero = _mm_setzero_si128();
            for (; i + 16 <= len; i += 16) {
                __m128i chunk = _mm_loadu_si128((const __m128i *)(s + i));
                __m128i m_special = _mm_or_si128(
                    _mm_or_si128(_mm_cmpeq_epi8(chunk, x_sep), _mm_cmpeq_epi8(chunk, x_tab)),
                    _mm_or_si128(_mm_cmpeq_epi8(chunk, x_cr), _mm_cmpeq_epi8(chunk, x_lf))
                );
                __m128i m_quote = _mm_cmpeq_epi8(chunk, x_quot);
                __m128i m_hi_cmp = _mm_cmpgt_epi8(x_zero, chunk);
                __m128i m_any = _mm_or_si128(_mm_or_si128(m_special, m_quote), m_hi_cmp);
                if (_mm_movemask_epi8(m_any)) {
                    needs_quote = 1;
                    if (!has_quote && _mm_movemask_epi8(m_quote)) {
                        has_quote = 1;
                        first_quote = i;
                    }
                    if (_mm_movemask_epi8(m_hi_cmp)) has_non_ascii = 1;
                    if (has_quote && has_non_ascii) break;
                }
            }
        }
#else
        if (len >= 8) {
            for (; i + 8 <= len; i += 8) {
                uint64_t w;
                memcpy(&w, s + i, 8);
                if (w & UINT64_C(0x8080808080808080)) {
                    needs_quote = 1;
                    has_non_ascii = 1;
                }
            }
        }
#endif
        for (; i < len; i++) {
            unsigned char b = s[i];
            if (b == sep || b == '\t' || b == '\r' || b == '\n') {
                needs_quote = 1;
            } else if (b == '"') {
                needs_quote = 1;
                if (!has_quote) {
                    has_quote = 1;
                    first_quote = i;
                }
            } else if (b >= 0x80) {
                needs_quote = 1;
                has_non_ascii = 1;
            }
        }
    }

    if (!needs_quote) {
        size_t need = len + (size_t)formula;
        if (!ob_ensure(ob, need)) return 0;
        if (formula) ob->buf[ob->len++] = '\'';
        memcpy(ob->buf + ob->len, s, len);
        ob->len += len;
        return 1;
    }

    if (!has_quote && (is_utf8 || !has_non_ascii)) {
        size_t need = len + 2 + (size_t)formula;
        if (!ob_ensure(ob, need)) return 0;
        ob->buf[ob->len++] = '"';
        if (formula) ob->buf[ob->len++] = '\'';
        memcpy(ob->buf + ob->len, s, len);
        ob->len += len;
        ob->buf[ob->len++] = '"';
        return 1;
    }

    if (!ob_putc(ob, '"')) return 0;
    if (formula && !ob_putc(ob, '\'')) return 0;

    if (is_utf8 || !has_non_ascii) {
        size_t chunk_start = 0;
        for (i = first_quote; i < len; i++) {
            if (s[i] == '"') {
                if (i > chunk_start && !ob_putmem(ob, (const char *)(s + chunk_start), i - chunk_start))
                    return 0;
                if (!ob_putmem(ob, "\"\"", 2)) return 0;
                chunk_start = i + 1;
            }
        }
        if (len > chunk_start && !ob_putmem(ob, (const char *)(s + chunk_start), len - chunk_start))
            return 0;
    } else {
        /* Latin-1 -> UTF-8 conversion with quote doubling */
        for (i = 0; i < len; i++) {
            unsigned char b = s[i];
            if (b == '"') {
                if (!ob_putmem(ob, "\"\"", 2)) return 0;
            } else if (b < 0x80) {
                if (!ob_putc(ob, (char)b)) return 0;
            } else {
                char u8[2];
                u8[0] = (char)(0xC0 | (b >> 6));
                u8[1] = (char)(0x80 | (b & 0x3F));
                if (!ob_putmem(ob, u8, 2)) return 0;
            }
        }
    }

    return ob_putc(ob, '"');
}

static int is_strict_bool_scalar(SV *rv, int *out_val) {
    if (!rv || SvTYPE(rv) >= SVt_PVAV || SvROK(rv) || SvMAGICAL(rv) || !SvOK(rv)) return 0;
    if (SvPOK(rv)) {
        if (SvCUR(rv) == 1) {
            char c = SvPVX_const(rv)[0];
            if (c == '0' || c == '1') {
                if (out_val) *out_val = (c == '1') ? 1 : 0;
                return 1;
            }
        }
        return 0;
    }
    if (SvIOK(rv) && !SvNOK(rv)) {
        if (SvIsUV(rv)) {
            UV u = SvUVX(rv);
            if (u == 0 || u == 1) { if (out_val) *out_val = (int)u; return 1; }
            return 0;
        } else {
            IV v = SvIVX(rv);
            if (v == 0 || v == 1) { if (out_val) *out_val = (int)v; return 1; }
            return 0;
        }
    }
    return 0;
}

static int is_json_pp_bool(pTHX_ SV *sv, int *out_val) {
    if (SvROK(sv) && SvOBJECT(SvRV(sv))) {
        SV *rv = SvRV(sv);
        HV *stash = SvSTASH(rv);
        const char *name = stash ? HvNAME(stash) : NULL;
        if (name && strcmp(name, "JSON::PP::Boolean") == 0) {
            return is_strict_bool_scalar(rv, out_val);
        }
    }
#ifdef SvIsBOOL
    if (!SvROK(sv) && SvIsBOOL(sv)) {
        *out_val = SvTRUE(sv) ? 1 : 0;
        return 1;
    }
#endif
    return 0;
}

typedef struct {
    const unsigned char *utf8_key;
    size_t utf8_len;
    int owned;
    SV *val;
    size_t orig_len;
} hv_sort_entry_t;

static int cmp_hv_entry(const void *a, const void *b) {
    const hv_sort_entry_t *ea = (const hv_sort_entry_t *)a;
    const hv_sort_entry_t *eb = (const hv_sort_entry_t *)b;
    size_t min_len = ea->utf8_len < eb->utf8_len ? ea->utf8_len : eb->utf8_len;
    int c = min_len ? memcmp(ea->utf8_key, eb->utf8_key, min_len) : 0;
    if (c != 0) return c;
    return (ea->utf8_len < eb->utf8_len) ? -1 : (ea->utf8_len > eb->utf8_len ? 1 : 0);
}

static int ob_put_json_string(out_buf_t *ob, const unsigned char *s, size_t len, int is_utf8) {
    size_t i;
    static const char HEX[] = "0123456789abcdef";

    {
        int safe = 1;
        for (i = 0; i < len; i++) {
            unsigned char b = s[i];
            if (b < 0x20 || b == '"' || b == '\\' || (!is_utf8 && b >= 0x80)) { safe = 0; break; }
        }
        if (safe) {
            if (!ob_ensure(ob, len + 2)) return 0;
            ob->buf[ob->len++] = '"';
            if (len > 0) {
                memcpy(ob->buf + ob->len, s, len);
                ob->len += len;
            }
            ob->buf[ob->len++] = '"';
            return 1;
        }
    }

    if (!ob_putc(ob, '"')) return 0;
    for (i = 0; i < len; i++) {
        unsigned char b = s[i];
        if (b == '"') {
            if (!ob_putmem(ob, "\\\"", 2)) return 0;
        } else if (b == '\\') {
            if (!ob_putmem(ob, "\\\\", 2)) return 0;
        } else if (b == '\b') {
            if (!ob_putmem(ob, "\\b", 2)) return 0;
        } else if (b == '\f') {
            if (!ob_putmem(ob, "\\f", 2)) return 0;
        } else if (b == '\n') {
            if (!ob_putmem(ob, "\\n", 2)) return 0;
        } else if (b == '\r') {
            if (!ob_putmem(ob, "\\r", 2)) return 0;
        } else if (b == '\t') {
            if (!ob_putmem(ob, "\\t", 2)) return 0;
        } else if (b < 0x20) {
            char esc[6] = { '\\', 'u', '0', '0', HEX[b >> 4], HEX[b & 0x0F] };
            if (!ob_putmem(ob, esc, 6)) return 0;
        } else if (!is_utf8 && b >= 0x80) {
            char u8[2] = { (char)(0xC0 | (b >> 6)), (char)(0x80 | (b & 0x3F)) };
            if (!ob_putmem(ob, u8, 2)) return 0;
        } else {
            if (!ob_putc(ob, (char)b)) return 0;
        }
    }
    return ob_putc(ob, '"');
}

/* Direct single-pass CSV-quoted JSON string writer: doubles every '"' inline
 * so nested JSON cells stream straight into the chunk buffer with no scratch
 * buffer and no second scan/escape pass. */
static int ob_put_json_string_csv(out_buf_t *ob, const unsigned char *s, size_t len, int is_utf8) {
    size_t i;
    static const char HEX[] = "0123456789abcdef";

    {
        int safe = 1;
        for (i = 0; i < len; i++) {
            unsigned char b = s[i];
            if (b < 0x20 || b == '"' || b == '\\' || (!is_utf8 && b >= 0x80)) { safe = 0; break; }
        }
        if (safe) {
            if (!ob_ensure(ob, len + 4)) return 0;
            ob->buf[ob->len++] = '"';
            ob->buf[ob->len++] = '"';
            if (len > 0) {
                memcpy(ob->buf + ob->len, s, len);
                ob->len += len;
            }
            ob->buf[ob->len++] = '"';
            ob->buf[ob->len++] = '"';
            return 1;
        }
    }

    if (!ob_putmem(ob, "\"\"", 2)) return 0;
    for (i = 0; i < len; i++) {
        unsigned char b = s[i];
        if (b == '"') {
            if (!ob_putmem(ob, "\\\"\"", 3)) return 0;
        } else if (b == '\\') {
            if (!ob_putmem(ob, "\\\\", 2)) return 0;
        } else if (b == '\b') {
            if (!ob_putmem(ob, "\\b", 2)) return 0;
        } else if (b == '\f') {
            if (!ob_putmem(ob, "\\f", 2)) return 0;
        } else if (b == '\n') {
            if (!ob_putmem(ob, "\\n", 2)) return 0;
        } else if (b == '\r') {
            if (!ob_putmem(ob, "\\r", 2)) return 0;
        } else if (b == '\t') {
            if (!ob_putmem(ob, "\\t", 2)) return 0;
        } else if (b < 0x20) {
            char esc[6] = { '\\', 'u', '0', '0', HEX[b >> 4], HEX[b & 0x0F] };
            if (!ob_putmem(ob, esc, 6)) return 0;
        } else if (!is_utf8 && b >= 0x80) {
            char u8[2] = { (char)(0xC0 | (b >> 6)), (char)(0x80 | (b & 0x3F)) };
            if (!ob_putmem(ob, u8, 2)) return 0;
        } else {
            if (!ob_putc(ob, (char)b)) return 0;
        }
    }
    return ob_putmem(ob, "\"\"", 2);
}

static inline void sort_hv_entries(hv_sort_entry_t *entries, size_t n) {
    if (n <= 8) {
        size_t i, j;
        for (i = 1; i < n; i++) {
            hv_sort_entry_t key = entries[i];
            j = i;
            while (j > 0 && cmp_hv_entry(&entries[j - 1], &key) > 0) {
                entries[j] = entries[j - 1];
                j--;
            }
            entries[j] = key;
        }
    } else {
        qsort(entries, n, sizeof(hv_sort_entry_t), cmp_hv_entry);
    }
}

typedef struct {
    size_t nodes;
    size_t max_nodes;
    size_t max_depth;
    size_t tree_bytes;
    size_t max_bytes;
    const void *active[68];
    size_t active_len;
} json_walk_t;

static int serialize_json_node_ex(pTHX_ SV *sv, size_t depth, json_walk_t *w, out_buf_t *jb, int csv_quote) {
    int bval = 0;

    if (depth > w->max_depth) return 0;
    if (!sv || sv == &PL_sv_undef) return ob_putmem(jb, "null", 4);
    if (SvMAGICAL(sv)) return 0;
    if (is_json_pp_bool(aTHX_ sv, &bval)) {
        if (w->tree_bytes >= w->max_bytes) return 0;
        w->tree_bytes += 1;
        return bval ? ob_putmem(jb, "true", 4) : ob_putmem(jb, "false", 5);
    }
    if (!SvOK(sv)) return ob_putmem(jb, "null", 4);

    if (!SvROK(sv)) {
        if (SvIOK(sv) && !SvPOK(sv)) {
            char tmp[32];
            char *p = tmp + sizeof(tmp);
            UV u;
            int neg = 0;
            size_t dlen;
            if (SvIOK_UV(sv)) {
                u = SvUVX(sv);
            } else if (SvIVX(sv) < 0) {
                neg = 1;
                u = (UV)(-(SvIVX(sv) + 1)) + 1;
            } else {
                u = (UV)SvIVX(sv);
            }
            while (u >= 100) {
                unsigned idx = (unsigned)(u % 100) * 2;
                u /= 100;
                *--p = DIGIT_PAIRS[idx + 1];
                *--p = DIGIT_PAIRS[idx];
            }
            if (u >= 10) {
                unsigned idx = (unsigned)u * 2;
                *--p = DIGIT_PAIRS[idx + 1];
                *--p = DIGIT_PAIRS[idx];
            } else {
                *--p = (char)('0' + u);
            }
            if (neg) *--p = '-';
            dlen = (size_t)((tmp + sizeof(tmp)) - p);
            if (dlen > w->max_bytes || w->tree_bytes > w->max_bytes - dlen) return 0;
            w->tree_bytes += dlen;
            return ob_putmem(jb, p, dlen);
        }
        if (SvNOK(sv) && !SvPOK(sv)) {
            /* Fall back for bare floats inside JSON to preserve exact Cpanel::JSON::XS formatting */
            return 0;
        }
        {
            STRLEN len = 0;
            const char *p = SvPV_const(sv, len);
            if ((size_t)len > w->max_bytes || w->tree_bytes > w->max_bytes - (size_t)len) return 0;
            w->tree_bytes += (size_t)len;
            return csv_quote
                ? ob_put_json_string_csv(jb, (const unsigned char *)p, (size_t)len, SvUTF8(sv) ? 1 : 0)
                : ob_put_json_string(jb, (const unsigned char *)p, (size_t)len, SvUTF8(sv) ? 1 : 0);
        }
    }

    {
        SV *rv = SvRV(sv);
        size_t i;
        if (!rv || SvOBJECT(rv) || SvMAGICAL(rv)) return 0;
        if (w->active_len >= 64) return 0;
        for (i = 0; i < w->active_len; i++) {
            if (w->active[i] == (const void *)rv) return 0; /* cycle */
        }
        w->active[w->active_len++] = (const void *)rv;

        if (SvTYPE(rv) == SVt_PVAV) {
            AV *av = (AV *)rv;
            SSize_t len_s = av_len(av) + 1;
            size_t len = (size_t)len_s;
            SV **arr = AvARRAY(av);
            if (len_s < 0 || len > w->max_nodes - w->nodes) { w->active_len--; return 0; }
            w->nodes += len;
            if (!ob_putc(jb, '[')) { w->active_len--; return 0; }
            for (i = 0; i < len; i++) {
                if (i > 0 && !ob_putc(jb, ',')) { w->active_len--; return 0; }
                if (!serialize_json_node_ex(aTHX_ arr ? arr[i] : NULL, depth + 1, w, jb, csv_quote)) { w->active_len--; return 0; }
            }
            w->active_len--;
            return ob_putc(jb, ']');
        }
        if (SvTYPE(rv) == SVt_PVHV) {
            HV *hv = (HV *)rv;
            I32 nkeys_i = HvUSEDKEYS(hv);
            size_t nkeys;
            hv_sort_entry_t stack_entries[16];
            hv_sort_entry_t *entries = stack_entries;
            size_t idx = 0;
            HE *he;
            int ok = 1;

            if (nkeys_i < 0) { w->active_len--; return 0; }
            nkeys = (size_t)nkeys_i;
            if (nkeys > w->max_nodes - w->nodes) { w->active_len--; return 0; }
            w->nodes += nkeys;
            if (nkeys > 16) {
                entries = (hv_sort_entry_t *)malloc(nkeys * sizeof(hv_sort_entry_t));
                if (!entries) { w->active_len--; return 0; }
            }

            hv_iterinit(hv);
            while ((he = hv_iternext(hv)) != NULL && idx < nkeys) {
                I32 klen_i = HeKLEN(he);
                const char *kptr;
                size_t klen;
                int kutf8;
                if (klen_i == HEf_SVKEY || klen_i < 0) { ok = 0; break; }
                kptr = HeKEY(he);
                klen = (size_t)klen_i;
                kutf8 = HeKUTF8(he) ? 1 : 0;
                if (klen > w->max_bytes || w->tree_bytes > w->max_bytes - klen) { ok = 0; break; }
                w->tree_bytes += klen;
                entries[idx].val = HeVAL(he);
                entries[idx].orig_len = klen;
                if (kutf8) {
                    entries[idx].utf8_key = (const unsigned char *)kptr;
                    entries[idx].utf8_len = klen;
                    entries[idx].owned = 0;
                } else {
                    int has_hi = 0;
                    size_t j;
                    for (j = 0; j < klen; j++) {
                        if (((const unsigned char *)kptr)[j] >= 0x80) { has_hi = 1; break; }
                    }
                    if (!has_hi) {
                        entries[idx].utf8_key = (const unsigned char *)kptr;
                        entries[idx].utf8_len = klen;
                        entries[idx].owned = 0;
                    } else {
                        unsigned char *u = (unsigned char *)malloc(klen * 2 + 1);
                        size_t ulen = 0;
                        if (!u) { ok = 0; break; }
                        for (j = 0; j < klen; j++) {
                            unsigned char b = ((const unsigned char *)kptr)[j];
                            if (b < 0x80) {
                                u[ulen++] = b;
                            } else {
                                u[ulen++] = (unsigned char)(0xC0 | (b >> 6));
                                u[ulen++] = (unsigned char)(0x80 | (b & 0x3F));
                            }
                        }
                        entries[idx].utf8_key = u;
                        entries[idx].utf8_len = ulen;
                        entries[idx].owned = 1;
                    }
                }
                idx++;
            }

            if (ok && idx > 1) {
                sort_hv_entries(entries, idx);
            }
            if (ok && !ob_putc(jb, '{')) ok = 0;
            for (i = 0; ok && i < idx; i++) {
                if (i > 0 && !ob_putc(jb, ',')) { ok = 0; break; }
                if (csv_quote) {
                    if (!ob_put_json_string_csv(jb, entries[i].utf8_key, entries[i].utf8_len, 1)) { ok = 0; break; }
                } else {
                    if (!ob_put_json_string(jb, entries[i].utf8_key, entries[i].utf8_len, 1)) { ok = 0; break; }
                }
                if (!ob_putc(jb, ':')) { ok = 0; break; }
                if (!serialize_json_node_ex(aTHX_ entries[i].val, depth + 1, w, jb, csv_quote)) { ok = 0; break; }
            }
            if (ok && !ob_putc(jb, '}')) ok = 0;

            for (i = 0; i < idx; i++) {
                if (entries[i].owned) free((void *)entries[i].utf8_key);
            }
            if (entries != stack_entries) free(entries);
            w->active_len--;
            return ok;
        }
        w->active_len--;
        return 0;
    }
}

static inline int serialize_json_node(pTHX_ SV *sv, size_t depth, json_walk_t *w, out_buf_t *jb) {
    return serialize_json_node_ex(aTHX_ sv, depth, w, jb, 0);
}

/* One data row (an unblessed array of exactly ncols cells) as a CRLF-terminated
 * delimited line, appended to ob. The row's cells are charged to walk as
 * check_tree charges them (scalar bytes, booleans 1, nested containers through
 * serialize_json_node at depth 3); the row's own node and its ncols children are
 * charged by the caller. active_base is the number of walk->active slots the
 * caller holds (its containers); the row occupies the next slot. Returns 0 for
 * any shape or budget the caller must hand to the pure-Perl encoder. */
static int emit_row_av(
    pTHX_
    out_buf_t *ob,
    out_buf_t *jb,
    json_walk_t *walk,
    SV *row_sv,
    AV *rows_av,
    size_t ncols,
    unsigned char sep,
    size_t active_base
) {
    AV *row_av;
    SV **cells;
    size_t c;
    if (!row_sv || !SvROK(row_sv) || SvMAGICAL(row_sv)) return 0;
    if (SvTYPE(SvRV(row_sv)) != SVt_PVAV || SvOBJECT(SvRV(row_sv))) return 0;
    row_av = (AV *)SvRV(row_sv);
    if (row_av == rows_av || SvMAGICAL((SV *)row_av)) return 0;
    if ((size_t)(av_len(row_av) + 1) != ncols) return 0;
    walk->active[active_base] = (const void *)row_av;
    walk->active_len = active_base + 1;
    cells = AvARRAY(row_av);
    for (c = 0; c < ncols; c++) {
        SV *sv = cells[c];
        int bval = 0;
        if (c > 0 && !ob_putc(ob, (char)sep)) return 0;
        if (!sv || sv == &PL_sv_undef) continue;
        if (SvMAGICAL(sv)) return 0;
        if (!SvROK(sv)) {
#ifdef SvIsBOOL
            if (SvIsBOOL(sv)) return 0;
#endif
            if (!SvOK(sv)) continue;
            if (SvIOK(sv) && !SvPOK(sv)) {
                if (!emit_int_cell(ob, SvIOK_UV(sv) ? 1 : 0, SvIVX(sv), SvUVX(sv), &walk->tree_bytes, walk->max_bytes))
                    return 0;
            } else {
                STRLEN len = 0;
                const char *p = SvPV_const(sv, len);
                if ((size_t)len > walk->max_bytes || walk->tree_bytes > walk->max_bytes - (size_t)len) return 0;
                walk->tree_bytes += (size_t)len;
                if (!emit_pv_cell(ob, (const unsigned char *)p, (size_t)len, SvUTF8(sv) ? 1 : 0, sep))
                    return 0;
            }
            continue;
        }
        if (is_json_pp_bool(aTHX_ sv, &bval)) {
            if (walk->tree_bytes >= walk->max_bytes) return 0;
            walk->tree_bytes += 1;
            if (bval) {
                if (!ob_putmem(ob, "true", 4)) return 0;
            } else {
                if (!ob_putmem(ob, "false", 5)) return 0;
            }
            continue;
        }
        /* Direct single-pass CSV-JSON streaming into ob (no jb copy or second pass) */
        {
            SV *rv = SvRV(sv);
            if (rv && !SvOBJECT(rv) && !SvMAGICAL(rv)) {
                svtype rvt = SvTYPE(rv);
                if (rvt == SVt_PVHV) {
                    I32 nk = HvUSEDKEYS((HV *)rv);
                    if (nk == 0) {
                        if (3 > walk->max_depth) return 0;
                        if (!ob_putmem(ob, "{}", 2)) return 0;
                        continue;
                    }
                    if (nk > 0) {
                        /* Non-empty JSON object always contains '"' and starts with '{' (never formula) */
                        if (!ob_putc(ob, '"')) return 0;
                        if (!serialize_json_node_ex(aTHX_ sv, 3, walk, ob, 1)) return 0;
                        if (!ob_putc(ob, '"')) return 0;
                        continue;
                    }
                } else if (rvt == SVt_PVAV) {
                    SSize_t alen = av_len((AV *)rv) + 1;
                    if (alen == 0) {
                        if (3 > walk->max_depth) return 0;
                        if (!ob_putmem(ob, "[]", 2)) return 0;
                        continue;
                    }
                    if (alen > 0) {
                        int always_quoted = (sep == ',' && alen > 1);
                        if (!always_quoted && alen == 1) {
                            SV **arr = AvARRAY((AV *)rv);
                            SV *el = arr ? arr[0] : NULL;
                            if (el && !SvMAGICAL(el)) {
                                if (!SvROK(el) && SvPOK(el)) {
                                    always_quoted = 1;
                                } else if (SvROK(el) && !SvOBJECT(SvRV(el)) && !SvMAGICAL(SvRV(el)) &&
                                           SvTYPE(SvRV(el)) == SVt_PVHV && HvUSEDKEYS((HV *)SvRV(el)) > 0) {
                                    always_quoted = 1;
                                }
                            }
                        }
                        if (always_quoted) {
                            if (!ob_putc(ob, '"')) return 0;
                            if (!serialize_json_node_ex(aTHX_ sv, 3, walk, ob, 1)) return 0;
                            if (!ob_putc(ob, '"')) return 0;
                            continue;
                        }
                    }
                }
            }
        }
        jb->len = 0;
        if (!serialize_json_node(aTHX_ sv, 3, walk, jb)) return 0;
        if (!emit_pv_cell(ob, (const unsigned char *)jb->buf, jb->len, 1, sep))
            return 0;
    }
    return ob_putmem(ob, "\r\n", 2);
}

static SV *encode_delimited_fast_xs(
    pTHX_
    SV *result_sv,
    const char *sep_str,
    STRLEN sep_len,
    UV max_nodes,
    UV max_depth,
    UV max_bytes
) {
    HV *root;
    SV **cols_entry;
    SV **rows_entry;
    AV *cols_av;
    AV *rows_av;
    SSize_t ncols_s, nrows_s;
    size_t ncols, nrows, total_nodes;
    unsigned char sep;
    out_buf_t ob;
    out_buf_t jb;
    json_walk_t walk;
    SV **cols_arr;
    SV **rows_arr;
    size_t r, c;
    SV *ret;

    if (sep_len != 1) return &PL_sv_undef;
    sep = (unsigned char)sep_str[0];

    if (!result_sv || !SvROK(result_sv) || SvMAGICAL(result_sv)) return &PL_sv_undef;
    if (SvTYPE(SvRV(result_sv)) != SVt_PVHV || SvOBJECT(SvRV(result_sv)) || SvMAGICAL(SvRV(result_sv))) return &PL_sv_undef;
    root = (HV *)SvRV(result_sv);
    if (HvKEYS(root) != 2) return &PL_sv_undef;

    cols_entry = hv_fetchs(root, "columns", 0);
    rows_entry = hv_fetchs(root, "rows", 0);
    if (!cols_entry || !rows_entry || !*cols_entry || !*rows_entry) return &PL_sv_undef;
    if (!SvROK(*cols_entry) || SvTYPE(SvRV(*cols_entry)) != SVt_PVAV || SvOBJECT(SvRV(*cols_entry)) ||
        SvMAGICAL(*cols_entry) || SvMAGICAL(SvRV(*cols_entry)))
        return &PL_sv_undef;
    if (!SvROK(*rows_entry) || SvTYPE(SvRV(*rows_entry)) != SVt_PVAV || SvOBJECT(SvRV(*rows_entry)) ||
        SvMAGICAL(*rows_entry) || SvMAGICAL(SvRV(*rows_entry)))
        return &PL_sv_undef;

    cols_av = (AV *)SvRV(*cols_entry);
    rows_av = (AV *)SvRV(*rows_entry);
    ncols_s = av_len(cols_av) + 1;
    nrows_s = av_len(rows_av) + 1;
    if (ncols_s < 0 || nrows_s < 0) return &PL_sv_undef;
    ncols = (size_t)ncols_s;
    nrows = (size_t)nrows_s;

    if (max_depth < 3 || max_nodes < 3) return &PL_sv_undef;
    if (ncols > (size_t)max_nodes - 3) return &PL_sv_undef;
    if (nrows > (size_t)max_nodes - 3 - ncols) return &PL_sv_undef;
    if (ncols > 0 && nrows > ((size_t)max_nodes - 3 - ncols - nrows) / ncols) return &PL_sv_undef;
    total_nodes = 3 + ncols + nrows + (nrows * ncols);
    if (total_nodes > (size_t)max_nodes) return &PL_sv_undef;

    walk.nodes = total_nodes;
    walk.max_nodes = (size_t)max_nodes;
    walk.max_depth = (size_t)max_depth;
    walk.tree_bytes = 7 + 4; /* "columns" + "rows" */
    walk.max_bytes = (size_t)max_bytes;
    walk.active[0] = (const void *)root;
    walk.active[1] = (const void *)rows_av;
    walk.active_len = 2;

    if (walk.tree_bytes > walk.max_bytes) return &PL_sv_undef;

    ob.buf = NULL;
    ob.len = 0;
    ob.cap = 0;
    ob.max_bytes = (size_t)max_bytes;
    ob.borrowed = 0;

    jb.buf = NULL;
    jb.len = 0;
    jb.cap = 0;
    jb.max_bytes = (size_t)max_bytes;
    jb.borrowed = 0;

    /* Pre-size output buffer generously to avoid repeated reallocs, capped at 1 MiB */
    {
        size_t est = 65536;
        if (nrows <= 4096 && ncols <= 1024) {
            est = (nrows + 1) * (ncols * 16 + 4);
        }
        if (est < 256) est = 256;
        if (est > 1048576) est = 1048576;
        if (est > (size_t)max_bytes) est = (size_t)max_bytes;
        ob.buf = (char *)malloc(est);
        if (!ob.buf) return &PL_sv_undef;
        ob.cap = est;
    }

    /* Header row */
    cols_arr = AvARRAY(cols_av);
    for (c = 0; c < ncols; c++) {
        SV *sv = cols_arr[c];
        STRLEN len = 0;
        const char *p;
        if (!sv || SvMAGICAL(sv) || !SvOK(sv) || SvROK(sv)) goto fallback;
        if (c > 0 && !ob_putc(&ob, (char)sep)) goto fallback;
        p = SvPV_const(sv, len);
        if ((size_t)len > walk.max_bytes || walk.tree_bytes > walk.max_bytes - (size_t)len) goto fallback;
        walk.tree_bytes += (size_t)len;
        if (!emit_pv_cell(&ob, (const unsigned char *)p, (size_t)len, SvUTF8(sv) ? 1 : 0, sep))
            goto fallback;
    }
    if (!ob_putmem(&ob, "\r\n", 2)) goto fallback;

    /* Data rows */
    rows_arr = AvARRAY(rows_av);
    for (r = 0; r < nrows; r++) {
        SV *row_sv = rows_arr[r];
        if (!row_sv || !SvROK(row_sv) || SvMAGICAL(row_sv)) goto fallback;
        if ((AV *)SvRV(row_sv) == cols_av) goto fallback;
        if (!emit_row_av(aTHX_ &ob, &jb, &walk, row_sv, rows_av, ncols, sep, 2)) goto fallback;
    }

    ret = newSVpvn(ob.buf, ob.len);
    free(ob.buf);
    free(jb.buf);
    return ret;

fallback:
    free(ob.buf);
    free(jb.buf);
    return &PL_sv_undef;
}

/* Streaming chunk encoder (Selecto::API::ResultFormatter::DelimitedWriter).
 * Encodes rows [start, ...) of rows_ref, at least one row and then whole rows
 * until the chunk holds target_bytes, with the cell bytes of
 * encode_delimited_fast_xs. Charges each row as check_tree charges it inside
 * the rows array (the row node, its ncols children and their contents) against
 * the remaining max_nodes / max_bytes tree budget and max_out output bytes.
 * Returns [bytes, next_index, nodes_charged, tree_bytes_charged], or undef for
 * any shape or budget the pure-Perl encoder must decide. */
static SV *encode_delimited_rows_xs(
    pTHX_
    SV *rows_sv,
    IV start,
    UV ncols_uv,
    const char *sep_str,
    STRLEN sep_len,
    UV target_bytes,
    UV max_nodes,
    UV max_depth,
    UV max_bytes,
    UV max_out
) {
    AV *rows_av;
    SSize_t nrows_s;
    size_t nrows, r, ncols = (size_t)ncols_uv;
    unsigned char sep;
    out_buf_t ob;
    out_buf_t jb;
    json_walk_t walk;
    SV **rows_arr;
    AV *res;

    if (sep_len != 1) return &PL_sv_undef;
    sep = (unsigned char)sep_str[0];
    if (!rows_sv || !SvROK(rows_sv) || SvMAGICAL(rows_sv)) return &PL_sv_undef;
    if (SvTYPE(SvRV(rows_sv)) != SVt_PVAV || SvOBJECT(SvRV(rows_sv))) return &PL_sv_undef;
    rows_av = (AV *)SvRV(rows_sv);
    if (SvMAGICAL((SV *)rows_av)) return &PL_sv_undef;
    if (max_depth < 3) return &PL_sv_undef;
    nrows_s = av_len(rows_av) + 1;
    nrows = (size_t)nrows_s;
    if (start < 0 || (size_t)start >= nrows) return &PL_sv_undef;

    walk.nodes = 0;
    walk.max_nodes = (size_t)max_nodes;
    walk.max_depth = (size_t)max_depth;
    walk.tree_bytes = 0;
    walk.max_bytes = (size_t)max_bytes;
    walk.active[0] = (const void *)rows_av;
    walk.active_len = 1;

    ob.buf = NULL;
    ob.len = 0;
    ob.cap = 0;
    ob.max_bytes = (size_t)max_out;
    ob.borrowed = 0;
    jb.buf = NULL;
    jb.len = 0;
    jb.cap = 0;
    jb.max_bytes = (size_t)max_out;
    jb.borrowed = 0;

    /* Direct SV-backed output buffer: avoids malloc + memcpy + free per chunk */
    {
        size_t est = ((size_t)target_bytes > 1048576 - 4096) ? 1048576 : ((size_t)target_bytes + 4096);
        SV *out_sv;
        if (est < 256) est = 256;
        if (est > (size_t)max_out) est = (size_t)max_out;
        out_sv = newSV(est > 0 ? est : 1);
        SvPOK_only(out_sv);
        ob.buf = SvPVX(out_sv);
        ob.len = 0;
        ob.cap = SvLEN(out_sv) > 0 ? (size_t)(SvLEN(out_sv) - 1) : 0;
        ob.max_bytes = (size_t)max_out;
        ob.borrowed = 1;

        rows_arr = AvARRAY(rows_av);
        for (r = (size_t)start; r < nrows; r++) {
            if (r > (size_t)start && ob.len >= (size_t)target_bytes) break;
            if (ncols >= walk.max_nodes || ncols + 1 > walk.max_nodes - walk.nodes) {
                if (!ob.borrowed) free(ob.buf);
                SvREFCNT_dec(out_sv);
                goto fallback_no_ob;
            }
            walk.nodes += ncols + 1;
            if (!emit_row_av(aTHX_ &ob, &jb, &walk, rows_arr[r], rows_av, ncols, sep, 1)) {
                if (!ob.borrowed) free(ob.buf);
                SvREFCNT_dec(out_sv);
                goto fallback_no_ob;
            }
        }

        if (ob.borrowed) {
            SvCUR_set(out_sv, ob.len);
            ob.buf[ob.len] = '\0';
        } else {
            sv_setpvn(out_sv, ob.buf, ob.len);
            free(ob.buf);
        }

        res = newAV();
        av_extend(res, 3);
        av_push(res, out_sv);
        av_push(res, newSVuv((UV)r));
        av_push(res, newSVuv((UV)walk.nodes));
        av_push(res, newSVuv((UV)walk.tree_bytes));
        free(jb.buf);
        return newRV_noinc((SV *)res);
    }

fallback_no_ob:
    free(jb.buf);
    return &PL_sv_undef;
}

/* --------------------------------------------------------------------------
 * API response policy, tree budget, bounded scalar row admission &
 * remote query scalar row normalization kernels
 * -------------------------------------------------------------------------- */

static inline STRLEN iv_digit_len(IV v) {
    UV u;
    STRLEN n = 0;
    if (v < 0) {
        n = 1;
        u = (UV)(-(v + 1)) + 1;
    } else {
        u = (UV)v;
    }
    do {
        n++;
        u /= 10;
    } while (u > 0);
    return n;
}

static inline STRLEN uv_digit_len(UV u) {
    STRLEN n = 0;
    do {
        n++;
        u /= 10;
    } while (u > 0);
    return n;
}

static inline int uv_add_le(UV *acc, UV delta, UV limit) {
    if (delta > limit || *acc > limit - delta) return 0;
    *acc += delta;
    return 1;
}

static inline int is_json_pp_bool_sv(pTHX_ SV *sv) {
    SV *rv;
    if (!sv || !SvROK(sv)) return 0;
    rv = SvRV(sv);
    return SvOBJECT(rv) && is_strict_bool_scalar(rv, NULL)
        && sv_derived_from(sv, "JSON::PP::Boolean");
}

static inline int is_core_bool(pTHX_ SV *sv) {
#ifdef SvIsBOOL
    PERL_UNUSED_CONTEXT;
    return SvIsBOOL(sv) ? 1 : 0;
#else
    PERL_UNUSED_CONTEXT;
    (void)sv;
    return 0;
#endif
}

static inline void scan_json_str_extra(const U8 *p, STRLEN len, int is_utf8, UV *extra_out) {
    STRLEN i;
    UV extra = 0;
    if (is_utf8) {
        for (i = 0; i < len; i++) {
            U8 b = p[i];
            if (b < 0x20) {
                if (b == '\b' || b == '\t' || b == '\n' || b == '\f' || b == '\r')
                    extra += 1;
                else
                    extra += 5;
            } else if (b == '"' || b == '\\') {
                extra += 1;
            }
        }
    } else {
        for (i = 0; i < len; i++) {
            U8 b = p[i];
            if (b >= 0x80) {
                extra += 1;
            } else if (b < 0x20) {
                if (b == '\b' || b == '\t' || b == '\n' || b == '\f' || b == '\r')
                    extra += 1;
                else
                    extra += 5;
            } else if (b == '"' || b == '\\') {
                extra += 1;
            }
        }
    }
    *extra_out = extra;
}

typedef struct {
    UV nodes;
    UV tree_bytes;
    UV json_bytes;
    UV max_nodes;
    UV max_depth;
    UV max_bytes;
    const void *ancestors[66];
} rp_json_walk_t;

static int has_unsafe_container_magic(pTHX_ SV *rv) {
    MAGIC *mg;
    PERL_UNUSED_CONTEXT;
    if (!SvMAGICAL(rv)) return 0;
    if (SvGMAGICAL(rv)) return 1;
    for (mg = SvMAGIC(rv); mg != NULL; mg = mg->mg_moremagic) {
        if (mg->mg_type != PERL_MAGIC_ext && mg->mg_type != PERL_MAGIC_backref) {
            return 1;
        }
    }
    return 0;
}

static int walk_json_within(pTHX_ SV *node, UV depth, rp_json_walk_t *st) {
    SV *rv;
    svtype t;
    UV a;

    if (depth > st->max_depth || depth > 64) return 0;
    if (!node || !SvROK(node) || SvMAGICAL(node)) return 0;
    rv = SvRV(node);
    if (SvOBJECT(rv) || has_unsafe_container_magic(aTHX_ rv)) return 0;
    for (a = 0; a < depth; a++) {
        if (st->ancestors[a] == (const void *)rv) return 0;
    }
    st->ancestors[depth] = (const void *)rv;
    t = SvTYPE(rv);

    if (t == SVt_PVHV) {
        HV *hv = (HV *)rv;
        I32 count = HvUSEDKEYS(hv);
        HE *he;
        if (count < 0) return 0;
        if (count == 0) {
            return uv_add_le(&st->json_bytes, 2, st->max_bytes);
        }
        if (!uv_add_le(&st->nodes, (UV)count, st->max_nodes) || depth + 1 > st->max_depth) return 0;
        if (!uv_add_le(&st->json_bytes, (UV)count + 1, st->max_bytes)) return 0;

        hv_iterinit(hv);
        while ((he = hv_iternext(hv)) != NULL) {
            I32 klen = HeKLEN(he);
            const U8 *kptr;
            int kutf8;
            UV extra = 0;
            SV *val;

            if (klen == HEf_SVKEY || klen < 0) return 0;
            kptr = (const U8 *)HeKEY(he);
            kutf8 = HeKUTF8(he) ? 1 : 0;
            if (!uv_add_le(&st->tree_bytes, (UV)klen, st->max_bytes)) return 0;
            if (!uv_add_le(&st->json_bytes, (UV)klen, st->max_bytes)) return 0;
            if (!uv_add_le(&st->json_bytes, 3, st->max_bytes)) return 0;
            scan_json_str_extra(kptr, (STRLEN)klen, kutf8, &extra);
            if (!uv_add_le(&st->json_bytes, extra, st->max_bytes)) return 0;

            val = HeVAL(he);
            if (!val || !SvOK(val)) {
                if (!uv_add_le(&st->json_bytes, 4, st->max_bytes)) return 0;
            } else if (SvGMAGICAL(val)) {
                return 0;
            } else if (SvROK(val)) {
                SV *crv = SvRV(val);
                if (SvOBJECT(crv)) {
                    if (!is_json_pp_bool_sv(aTHX_ val)) return 0;
                    if (!uv_add_le(&st->tree_bytes, 1, st->max_bytes)) return 0;
                    if (!uv_add_le(&st->json_bytes, SvTRUE(crv) ? 4 : 5, st->max_bytes)) return 0;
                } else {
                    svtype ct = SvTYPE(crv);
                    if (ct != SVt_PVHV && ct != SVt_PVAV) return 0;
                    if (!walk_json_within(aTHX_ val, depth + 1, st)) return 0;
                }
            } else if (is_core_bool(aTHX_ val)) {
                if (!uv_add_le(&st->tree_bytes, 1, st->max_bytes)) return 0;
                if (!uv_add_le(&st->json_bytes, SvTRUE(val) ? 4 : 5, st->max_bytes)) return 0;
            } else if (SvIOK(val) && !SvPOK(val) && !SvNOK(val)) {
                STRLEN dlen = SvIsUV(val) ? uv_digit_len(SvUVX(val)) : iv_digit_len(SvIVX(val));
                if (!uv_add_le(&st->tree_bytes, dlen, st->max_bytes)) return 0;
                if (!uv_add_le(&st->json_bytes, dlen, st->max_bytes)) return 0;
            } else if (SvPOK(val) && !SvIOK(val) && !SvNOK(val)) {
                const U8 *p = (const U8 *)SvPVX_const(val);
                STRLEN len = SvCUR(val);
                UV vextra = 0;
                if (!uv_add_le(&st->tree_bytes, len, st->max_bytes)) return 0;
                if (!uv_add_le(&st->json_bytes, len, st->max_bytes)) return 0;
                if (!uv_add_le(&st->json_bytes, 2, st->max_bytes)) return 0;
                scan_json_str_extra(p, len, SvUTF8(val) ? 1 : 0, &vextra);
                if (!uv_add_le(&st->json_bytes, vextra, st->max_bytes)) return 0;
            } else {
                return 0;
            }
        }
        return 1;
    }

    if (t == SVt_PVAV) {
        AV *av = (AV *)rv;
        SSize_t top = av_len(av);
        SSize_t i;
        UV count;
        if (top < 0) {
            return uv_add_le(&st->json_bytes, 2, st->max_bytes);
        }
        count = (UV)(top + 1);
        if (!uv_add_le(&st->nodes, count, st->max_nodes) || depth + 1 > st->max_depth) return 0;
        if (!uv_add_le(&st->json_bytes, count, st->max_bytes)) return 0;
        if (!uv_add_le(&st->json_bytes, 1, st->max_bytes)) return 0;

        for (i = 0; i <= top; i++) {
            SV **svp = av_fetch(av, i, 0);
            SV *val = svp ? *svp : NULL;
            if (!val || !SvOK(val)) {
                if (!uv_add_le(&st->json_bytes, 4, st->max_bytes)) return 0;
            } else if (SvGMAGICAL(val)) {
                return 0;
            } else if (SvROK(val)) {
                SV *crv = SvRV(val);
                if (SvOBJECT(crv)) {
                    if (!is_json_pp_bool_sv(aTHX_ val)) return 0;
                    if (!uv_add_le(&st->tree_bytes, 1, st->max_bytes)) return 0;
                    if (!uv_add_le(&st->json_bytes, SvTRUE(crv) ? 4 : 5, st->max_bytes)) return 0;
                } else {
                    svtype ct = SvTYPE(crv);
                    if (ct != SVt_PVHV && ct != SVt_PVAV) return 0;
                    if (!walk_json_within(aTHX_ val, depth + 1, st)) return 0;
                }
            } else if (is_core_bool(aTHX_ val)) {
                if (!uv_add_le(&st->tree_bytes, 1, st->max_bytes)) return 0;
                if (!uv_add_le(&st->json_bytes, SvTRUE(val) ? 4 : 5, st->max_bytes)) return 0;
            } else if (SvIOK(val) && !SvPOK(val) && !SvNOK(val)) {
                STRLEN dlen = SvIsUV(val) ? uv_digit_len(SvUVX(val)) : iv_digit_len(SvIVX(val));
                if (!uv_add_le(&st->tree_bytes, dlen, st->max_bytes)) return 0;
                if (!uv_add_le(&st->json_bytes, dlen, st->max_bytes)) return 0;
            } else if (SvPOK(val) && !SvIOK(val) && !SvNOK(val)) {
                const U8 *p = (const U8 *)SvPVX_const(val);
                STRLEN len = SvCUR(val);
                UV vextra = 0;
                if (!uv_add_le(&st->tree_bytes, len, st->max_bytes)) return 0;
                if (!uv_add_le(&st->json_bytes, len, st->max_bytes)) return 0;
                if (!uv_add_le(&st->json_bytes, 2, st->max_bytes)) return 0;
                scan_json_str_extra(p, len, SvUTF8(val) ? 1 : 0, &vextra);
                if (!uv_add_le(&st->json_bytes, vextra, st->max_bytes)) return 0;
            } else {
                return 0;
            }
        }
        return 1;
    }

    return 0;
}

typedef struct {
    UV nodes;
    UV bytes;
    UV max_nodes;
    UV max_depth;
    UV max_bytes;
    IV max_scalar_bytes; /* < 0 means disabled */
    HV *allowed_classes;
    const void *ancestors[66];
} tree_walk_t;

static int scalar_byte_len(pTHX_ SV *sv, UV *len_out) {
    PERL_UNUSED_CONTEXT;
    if (!sv || !SvOK(sv)) {
        *len_out = 0;
        return 1;
    }
    if (SvGMAGICAL(sv)) return 0;
    if (is_core_bool(aTHX_ sv)) {
        *len_out = 1;
        return 1;
    }
    if (SvPOK(sv) && !SvIOK(sv) && !SvNOK(sv)) {
        *len_out = (UV)SvCUR(sv);
        return 1;
    }
    if (SvIOK(sv) && !SvPOK(sv) && !SvNOK(sv)) {
        *len_out = SvIsUV(sv) ? uv_digit_len(SvUVX(sv)) : iv_digit_len(SvIVX(sv));
        return 1;
    }
    return 0;
}

static int walk_tree_fast(pTHX_ SV *node, UV depth, tree_walk_t *st) {
    if (depth > st->max_depth || depth > 64) return 0;

    if (!node || !SvOK(node)) {
        return 1;
    }
    if (SvGMAGICAL(node)) return 0;

    if (!SvROK(node)) {
        UV sz = 0;
        if (!scalar_byte_len(aTHX_ node, &sz)) return 0;
        if (st->max_scalar_bytes >= 0 && sz > (UV)st->max_scalar_bytes) return 0;
        return uv_add_le(&st->bytes, sz, st->max_bytes);
    }

    {
        SV *rv = SvRV(node);
        svtype t;
        UV a;
        if (has_unsafe_container_magic(aTHX_ rv)) return 0;
        if (SvOBJECT(rv)) {
            if (is_json_pp_bool_sv(aTHX_ node)) {
                if (st->max_scalar_bytes >= 0 && 1 > (UV)st->max_scalar_bytes) return 0;
                return uv_add_le(&st->bytes, 1, st->max_bytes);
            }
            if (!st->allowed_classes) return 0;
            {
                HV *stash = SvSTASH(rv);
                const char *sname;
                if (!stash) return 0;
                sname = HvNAME(stash);
                if (!sname) return 0;
                if (!hv_exists(st->allowed_classes, sname, HvNAMELEN(stash))) return 0;
            }
        }
        t = SvTYPE(rv);
        if (t != SVt_PVAV && t != SVt_PVHV) return 0;

        for (a = 0; a < depth; a++) {
            if (st->ancestors[a] == (const void *)rv) return 0;
        }
        st->ancestors[depth] = (const void *)rv;

        if (t == SVt_PVAV) {
            AV *av = (AV *)rv;
            SSize_t top = av_len(av);
            SSize_t i;
            if (top >= 0) {
                if (!uv_add_le(&st->nodes, (UV)(top + 1), st->max_nodes)) return 0;
                for (i = 0; i <= top; i++) {
                    SV **svp = av_fetch(av, i, 0);
                    if (!walk_tree_fast(aTHX_ svp ? *svp : NULL, depth + 1, st)) return 0;
                }
            }
            return 1;
        } else {
            HV *hv = (HV *)rv;
            I32 count = HvUSEDKEYS(hv);
            HE *he;
            if (count < 0) return 0;
            if (count > 0) {
                if (!uv_add_le(&st->nodes, (UV)count, st->max_nodes)) return 0;
                hv_iterinit(hv);
                while ((he = hv_iternext(hv)) != NULL) {
                    I32 klen = HeKLEN(he);
                    if (klen == HEf_SVKEY || klen < 0) return 0;
                    if (!uv_add_le(&st->bytes, (UV)klen, st->max_bytes)) return 0;
                    if (!walk_tree_fast(aTHX_ HeVAL(he), depth + 1, st)) return 0;
                }
            }
            return 1;
        }
    }
}

static int has_duplicate_row_av(pTHX_ AV *rows_av, SSize_t top) {
    SSize_t r;
    int any_shared = 0;
    const void *seen_stack[32];
    const void **seen = seen_stack;
    size_t seen_len = 0, seen_cap = 32;
    for (r = 0; r <= top; r++) {
        SV **rsvp = av_fetch(rows_av, r, 0);
        SV *rv = (rsvp && *rsvp && SvROK(*rsvp)) ? SvRV(*rsvp) : NULL;
        if (!rv) continue;
        if (SvREFCNT(rv) > 1) {
            size_t j;
            any_shared = 1;
            for (j = 0; j < seen_len; j++) {
                if (seen[j] == (const void *)rv) {
                    if (seen != seen_stack) free(seen);
                    return 1;
                }
            }
            if (seen_len == seen_cap) {
                size_t next_cap = seen_cap * 2;
                const void **next = (seen == seen_stack)
                    ? (const void **)malloc(next_cap * sizeof(const void *))
                    : (const void **)realloc(seen, next_cap * sizeof(const void *));
                if (!next) {
                    if (seen != seen_stack) free(seen);
                    return 1; /* conservative fallback on OOM */
                }
                if (seen == seen_stack) memcpy(next, seen_stack, seen_len * sizeof(const void *));
                seen = next;
                seen_cap = next_cap;
            }
            seen[seen_len++] = (const void *)rv;
        }
    }
    if (any_shared && seen != seen_stack) free(seen);
    return 0;
}

static int admit_scalar_rows_xs(
    pTHX_
    AV *rows_av,
    UV col_count,
    UV max_rows,
    UV max_total_cells,
    UV max_cell_bytes,
    UV max_nodes,
    UV max_depth,
    UV max_response_bytes
) {
    SSize_t top = av_len(rows_av);
    UV row_count = (top < 0) ? 0 : (UV)(top + 1);
    UV total_cells = 0;
    UV total_nodes = 0;
    UV total_bytes = 0;
    SSize_t r;

    if (has_unsafe_container_magic(aTHX_ (SV *)rows_av)) return 0;
    if (row_count == 0) return 1;
    if (row_count > max_rows) return 0;
    if (max_depth < 1) return 0;
    if (col_count == UV_MAX || col_count > max_total_cells || col_count >= max_nodes) return 0;

    /* Pass 1: read-only validation of every row & cell. */
    for (r = 0; r <= top; r++) {
        SV **rsvp = av_fetch(rows_av, r, 0);
        SV *rsv = rsvp ? *rsvp : NULL;
        AV *row_av;
        SV **ov_svp;
        UV c;

        if (!rsv || !SvROK(rsv) || SvMAGICAL(rsv)) return 0;
        if (SvOBJECT(SvRV(rsv)) || has_unsafe_container_magic(aTHX_ SvRV(rsv)) || SvTYPE(SvRV(rsv)) != SVt_PVAV) return 0;
        row_av = (AV *)SvRV(rsv);
        if ((UV)(av_len(row_av) + 1) != col_count + 1) return 0;

        /* Check overflow flag (last element) is falsy and plain scalar */
        ov_svp = av_fetch(row_av, (SSize_t)col_count, 0);
        if (ov_svp && *ov_svp) {
            if (SvMAGICAL(*ov_svp) || SvROK(*ov_svp)) return 0;
            if (SvTRUE(*ov_svp)) return 0;
        }

        if (!uv_add_le(&total_cells, col_count, max_total_cells)) return 0;
        if (!uv_add_le(&total_nodes, 1 + col_count, max_nodes)) return 0;

        for (c = 0; c < col_count; c++) {
            SV **csvp = av_fetch(row_av, (SSize_t)c, 0);
            SV *csv = csvp ? *csvp : NULL;
            UV sz = 0;
            if (csv && SvROK(csv)) return 0;
            if (!scalar_byte_len(aTHX_ csv, &sz)) return 0;
            if (sz > max_cell_bytes) return 0;
            if (!uv_add_le(&total_bytes, sz, max_response_bytes)) return 0;
        }
    }

    if (row_count > 1 && has_duplicate_row_av(aTHX_ rows_av, top)) return 0;

    /* Pass 2: pop overflow column from every validated row. */
    for (r = 0; r <= top; r++) {
        SV **rsvp = av_fetch(rows_av, r, 0);
        AV *row_av = (AV *)SvRV(*rsvp);
        SV *popped = av_pop(row_av);
        SvREFCNT_dec(popped);
    }
    return 1;
}

enum {
    RCOL_INTEGER = 0,
    RCOL_DECIMAL = 1,
    RCOL_BOOLEAN = 2,
    RCOL_DATE    = 3,
    RCOL_STRING  = 4
};

typedef struct {
    int type;
    int nullable;
    int decimal_string;
    int needs_promote;
    HV *col_hv;
} remote_col_t;

static int parse_strict_int_str(const char *s, STRLEN len, int *exceeds_js_safe, IV *iv_out) {
    STRLEN i = 0;
    int neg = 0;
    const char *digits;
    STRLEN dlen;
    uint64_t acc = 0;
    STRLEN j;

    if (len == 0) return 0;
    if (s[0] == '-') {
        neg = 1;
        i = 1;
        if (i >= len) return 0;
    }
    digits = s + i;
    dlen = len - i;
    if (dlen == 1 && digits[0] == '0') {
        if (neg) return 0; /* wait: \A-?(?:0|[1-9][0-9]*)\z matches -0! Handle -0 as 0 */
    }
    if (digits[0] == '0') {
        if (dlen != 1) return 0;
        *exceeds_js_safe = 0;
        *iv_out = 0;
        return 1;
    }
    if (digits[0] < '1' || digits[0] > '9') return 0;
    for (j = 1; j < dlen; j++) {
        if (digits[j] < '0' || digits[j] > '9') return 0;
    }
    if (dlen < 16) {
        *exceeds_js_safe = 0;
    } else if (dlen > 16) {
        *exceeds_js_safe = 1;
        *iv_out = 0;
        return 1;
    } else {
        *exceeds_js_safe = (memcmp(digits, "9007199254740991", 16) > 0) ? 1 : 0;
        if (*exceeds_js_safe) {
            *iv_out = 0;
            return 1;
        }
    }
    for (j = 0; j < dlen; j++) {
        acc = acc * 10 + (uint64_t)(digits[j] - '0');
    }
    *iv_out = neg ? -(IV)acc : (IV)acc;
    return 1;
}

static int valid_decimal_str(const char *s, STRLEN len) {
    STRLEN i = 0;
    if (len == 0) return 0;
    if (s[0] == '-') {
        i = 1;
        if (i >= len) return 0;
    }
    if (s[i] == '0') {
        i++;
    } else if (s[i] >= '1' && s[i] <= '9') {
        i++;
        while (i < len && s[i] >= '0' && s[i] <= '9') i++;
    } else {
        return 0;
    }
    if (i == len) return 1;
    if (s[i] != '.') return 0;
    i++;
    if (i >= len) return 0;
    while (i < len) {
        if (s[i] < '0' || s[i] > '9') return 0;
        i++;
    }
    return 1;
}

static int valid_date_str(const char *s, STRLEN len) {
    static const int MDAYS[13] = {0, 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31};
    int y, m, d, maxd;
    if (len != 10 || s[4] != '-' || s[7] != '-') return 0;
    if (s[0] < '0' || s[0] > '9' || s[1] < '0' || s[1] > '9' ||
        s[2] < '0' || s[2] > '9' || s[3] < '0' || s[3] > '9' ||
        s[5] < '0' || s[5] > '9' || s[6] < '0' || s[6] > '9' ||
        s[8] < '0' || s[8] > '9' || s[9] < '0' || s[9] > '9')
        return 0;
    y = (s[0]-'0')*1000 + (s[1]-'0')*100 + (s[2]-'0')*10 + (s[3]-'0');
    m = (s[5]-'0')*10 + (s[6]-'0');
    d = (s[8]-'0')*10 + (s[9]-'0');
    if (m < 1 || m > 12 || d < 1) return 0;
    maxd = MDAYS[m];
    if (m == 2 && (y % 4 == 0 && (y % 100 != 0 || y % 400 == 0))) maxd = 29;
    return d <= maxd ? 1 : 0;
}

static int normalize_remote_rows_xs(pTHX_ AV *rows_av, AV *cols_av, SV *sv_true, SV *sv_false) {
    SSize_t col_top = av_len(cols_av);
    SSize_t row_top = av_len(rows_av);
    UV col_count = (col_top < 0) ? 0 : (UV)(col_top + 1);
    remote_col_t stack_cols[64];
    remote_col_t *cols = stack_cols;
    UV c;
    SSize_t r;

    if (has_unsafe_container_magic(aTHX_ (SV *)rows_av) || has_unsafe_container_magic(aTHX_ (SV *)cols_av)) return 0;
    if (!sv_true || !sv_false || SvMAGICAL(sv_true) || SvMAGICAL(sv_false)) return 0;
    if (col_count == 0) return 1;
    if (col_count > 64) {
        cols = (remote_col_t *)malloc(col_count * sizeof(remote_col_t));
        if (!cols) return 0;
    }

    /* Parse column descriptors */
    for (c = 0; c < col_count; c++) {
        SV **csvp = av_fetch(cols_av, (SSize_t)c, 0);
        HV *chv;
        SV **t_svp, **n_svp, **e_svp;
        const char *tstr;
        STRLEN tlen;

        if (!csvp || !*csvp || SvMAGICAL(*csvp) || !SvROK(*csvp) ||
            SvOBJECT(SvRV(*csvp)) || has_unsafe_container_magic(aTHX_ SvRV(*csvp)) ||
            SvTYPE(SvRV(*csvp)) != SVt_PVHV) goto fail;
        chv = (HV *)SvRV(*csvp);
        t_svp = hv_fetchs(chv, "type", 0);
        n_svp = hv_fetchs(chv, "nullable", 0);
        e_svp = hv_fetchs(chv, "encoding", 0);
        if (!t_svp || !*t_svp || SvMAGICAL(*t_svp) || SvROK(*t_svp) || !SvPOK(*t_svp)) goto fail;
        tstr = SvPVX_const(*t_svp);
        tlen = SvCUR(*t_svp);
        if (tlen == 7 && memcmp(tstr, "integer", 7) == 0) cols[c].type = RCOL_INTEGER;
        else if (tlen == 7 && memcmp(tstr, "decimal", 7) == 0) cols[c].type = RCOL_DECIMAL;
        else if (tlen == 7 && memcmp(tstr, "boolean", 7) == 0) cols[c].type = RCOL_BOOLEAN;
        else if (tlen == 4 && memcmp(tstr, "date", 4) == 0) cols[c].type = RCOL_DATE;
        else if (tlen == 6 && memcmp(tstr, "string", 6) == 0) cols[c].type = RCOL_STRING;
        else goto fail;

        if (n_svp && *n_svp) {
            int nb = 0;
            if (SvMAGICAL(*n_svp)) goto fail;
            if (SvROK(*n_svp)) {
                if (!is_json_pp_bool(aTHX_ *n_svp, &nb)) goto fail;
                cols[c].nullable = nb;
            } else {
                cols[c].nullable = SvTRUE(*n_svp) ? 1 : 0;
            }
        } else {
            cols[c].nullable = 0;
        }
        if (e_svp && *e_svp && SvMAGICAL(*e_svp)) goto fail;
        cols[c].decimal_string = (e_svp && *e_svp && !SvROK(*e_svp) && SvPOK(*e_svp) &&
            SvCUR(*e_svp) == 14 && memcmp(SvPVX_const(*e_svp), "decimal-string", 14) == 0) ? 1 : 0;
        cols[c].needs_promote = 0;
        cols[c].col_hv = chv;
    }

    if (row_top < 0) {
        if (cols != stack_cols) free(cols);
        return 1;
    }

    /* Phase 1: Validate every cell without mutating anything. */
    for (r = 0; r <= row_top; r++) {
        SV **rsvp = av_fetch(rows_av, r, 0);
        AV *row_av;
        if (!rsvp || !*rsvp || SvMAGICAL(*rsvp) || !SvROK(*rsvp) || SvOBJECT(SvRV(*rsvp)) || has_unsafe_container_magic(aTHX_ SvRV(*rsvp)) || SvTYPE(SvRV(*rsvp)) != SVt_PVAV)
            goto fail;
        row_av = (AV *)SvRV(*rsvp);
        if ((UV)(av_len(row_av) + 1) < col_count) goto fail;

        for (c = 0; c < col_count; c++) {
            SV **vsvp = av_fetch(row_av, (SSize_t)c, 0);
            SV *v = vsvp ? *vsvp : NULL;
            if (!v || !SvOK(v)) {
                if (!cols[c].nullable) goto fail;
                continue;
            }
            if (SvGMAGICAL(v)) goto fail;
            switch (cols[c].type) {
                case RCOL_INTEGER: {
                    if (SvROK(v) || is_core_bool(aTHX_ v)) goto fail;
                    if (SvIOK(v) && !SvPOK(v) && !SvNOK(v)) {
                        if (SvIsUV(v)) {
                            if (SvUVX(v) > 9007199254740991ULL) cols[c].needs_promote = 1;
                        } else {
                            IV iv = SvIVX(v);
                            if (iv > 9007199254740991LL || iv < -9007199254740991LL)
                                cols[c].needs_promote = 1;
                        }
                    } else if (SvPOK(v) && !SvNOK(v)) {
                        int exceeds = 0;
                        IV dummy = 0;
                        if (!parse_strict_int_str(SvPVX_const(v), SvCUR(v), &exceeds, &dummy))
                            goto fail;
                        if (exceeds) cols[c].needs_promote = 1;
                    } else {
                        goto fail;
                    }
                    break;
                }
                case RCOL_DECIMAL: {
                    if (SvROK(v) || is_core_bool(aTHX_ v)) goto fail;
                    if (SvIOK(v) && !SvPOK(v) && !SvNOK(v)) {
                        /* valid integer decimal */
                    } else if (SvPOK(v) && !SvNOK(v)) {
                        if (!valid_decimal_str(SvPVX_const(v), SvCUR(v))) goto fail;
                    } else {
                        goto fail;
                    }
                    break;
                }
                case RCOL_BOOLEAN: {
                    if (SvROK(v)) {
                        if (!is_json_pp_bool_sv(aTHX_ v)) goto fail;
                    } else if (is_core_bool(aTHX_ v)) {
                        /* ok */
                    } else if (SvIOK(v) && !SvPOK(v) && !SvNOK(v)) {
                        IV iv = SvIVX(v);
                        if (iv != 0 && iv != 1) goto fail;
                    } else if (SvPOK(v) && !SvNOK(v)) {
                        STRLEN l = SvCUR(v);
                        const char *p = SvPVX_const(v);
                        if (l != 1 || (p[0] != '0' && p[0] != '1')) goto fail;
                    } else {
                        goto fail;
                    }
                    break;
                }
                case RCOL_DATE: {
                    if (SvROK(v) || is_core_bool(aTHX_ v) || !SvPOK(v) || SvNOK(v)) goto fail;
                    if (!valid_date_str(SvPVX_const(v), SvCUR(v))) goto fail;
                    break;
                }
                case RCOL_STRING: {
                    if (SvROK(v) || is_core_bool(aTHX_ v)) goto fail;
                    if (!SvPOK(v) && !(SvIOK(v) && !SvNOK(v))) goto fail;
                    break;
                }
            }
        }
    }

    if (row_top > 0 && has_duplicate_row_av(aTHX_ rows_av, row_top)) goto fail;

    /* Phase 2: Apply promotions & in-place scalar normalization. */
    for (c = 0; c < col_count; c++) {
        if (cols[c].type == RCOL_INTEGER && cols[c].needs_promote && !cols[c].decimal_string) {
            cols[c].decimal_string = 1;
            (void)hv_stores(cols[c].col_hv, "encoding", newSVpvn("decimal-string", 14));
        }
    }

    for (r = 0; r <= row_top; r++) {
        SV **rsvp = av_fetch(rows_av, r, 0);
        AV *row_av = (AV *)SvRV(*rsvp);
        for (c = 0; c < col_count; c++) {
            SV **vsvp = av_fetch(row_av, (SSize_t)c, 0);
            SV *v = vsvp ? *vsvp : NULL;
            if (!v || !SvOK(v)) continue;
            switch (cols[c].type) {
                case RCOL_INTEGER: {
                    if (cols[c].decimal_string) {
                        if (!SvPOK(v) || SvIOK(v) || SvNOK(v)) {
                            STRLEN l;
                            const char *p = SvPV_const(v, l);
                            SV *nsv = newSVpvn(p, l);
                            av_store(row_av, (SSize_t)c, nsv);
                        }
                    } else {
                        if (!SvIOK(v) || SvPOK(v) || SvNOK(v)) {
                            int exceeds = 0;
                            IV iv = 0;
                            parse_strict_int_str(SvPVX_const(v), SvCUR(v), &exceeds, &iv);
                            av_store(row_av, (SSize_t)c, newSViv(iv));
                        }
                    }
                    break;
                }
                case RCOL_DECIMAL:
                case RCOL_DATE:
                case RCOL_STRING: {
                    if (!SvPOK(v) || SvIOK(v) || SvNOK(v)) {
                        STRLEN l;
                        const char *p = SvPV_const(v, l);
                        SV *nsv = newSVpvn(p, l);
                        if (SvUTF8(v)) SvUTF8_on(nsv);
                        av_store(row_av, (SSize_t)c, nsv);
                    }
                    break;
                }
                case RCOL_BOOLEAN: {
                    int bval;
                    if (SvROK(v)) bval = SvTRUE(SvRV(v)) ? 1 : 0;
                    else if (is_core_bool(aTHX_ v)) bval = SvTRUE(v) ? 1 : 0;
                    else if (SvIOK(v) && !SvPOK(v)) bval = SvIVX(v) ? 1 : 0;
                    else bval = (SvPVX_const(v)[0] == '1') ? 1 : 0;
                    av_store(row_av, (SSize_t)c, SvREFCNT_inc(bval ? sv_true : sv_false));
                    break;
                }
            }
        }
    }

    if (cols != stack_cols) free(cols);
    return 1;

fail:
    if (cols != stack_cols) free(cols);
    return 0;
}

/* Validate a Perl value tree is canonical JSON v1 (no floats, no exotic refs).
 * Returns: 1 = valid canonical, 0 = fallback to Perl (exotic shape),
 *         -1 = non-canonical float detected (caller should throw).
 * Walks HV/AV recursively. Rejects bare NV floats (SvNOK && !SvPOK && !SvIOK)
 * and numeric-looking non-integer strings that Cpanel::JSON::XS would encode
 * as bare JSON numbers. */
static int validate_canonical_tree(pTHX_ SV *value, int depth) {
    if (depth > 64) return 0;
    if (!value || !SvOK(value)) return 1;
    if (SvMAGICAL(value)) return 0;

    if (SvROK(value)) {
        SV *rv = SvRV(value);
        if (has_unsafe_container_magic(aTHX_ rv)) return 0;
        if (SvOBJECT(rv)) {
            int bval = 0;
            if (is_json_pp_bool(aTHX_ value, &bval)) return 1;
            return 0;
        }
        if (SvTYPE(rv) == SVt_PVHV) {
            HV *hv = (HV *)rv;
            HE *he;
            hv_iterinit(hv);
            while ((he = hv_iternext(hv)) != NULL) {
                int rc = validate_canonical_tree(aTHX_ HeVAL(he), depth + 1);
                if (rc != 1) return rc;
            }
            return 1;
        }
        if (SvTYPE(rv) == SVt_PVAV) {
            AV *av = (AV *)rv;
            SSize_t top = av_len(av), i;
            for (i = 0; i <= top; i++) {
                SV **svp = av_fetch(av, i, 0);
                int rc = validate_canonical_tree(aTHX_ svp ? *svp : NULL, depth + 1);
                if (rc != 1) return rc;
            }
            return 1;
        }
        return 0;
    }

#ifdef SvIsBOOL
    if (SvIsBOOL(value)) return 1;
#endif

    if (SvIOK(value) && !SvNOK(value)) return 1;
    if (SvPOK(value) && !SvNOK(value)) return 1;
    if (SvPOK(value) && SvNOK(value)) return 1;
    if (SvNOK(value) && !SvPOK(value) && !SvIOK(value)) return -1;
    return 1;
}

#include "xs_data_rules.h"

MODULE = Selecto    PACKAGE = Selecto::XS

PROTOTYPES: DISABLE
VERSIONCHECK: DISABLE

SV *
analytics_series(values_ref, ops_ref)
    SV *values_ref
    SV *ops_ref
CODE:
    if (!values_ref || !ops_ref || SvMAGICAL(values_ref) || SvMAGICAL(ops_ref) ||
        !SvROK(values_ref) || SvTYPE(SvRV(values_ref)) != SVt_PVAV ||
        !SvROK(ops_ref) || SvTYPE(SvRV(ops_ref)) != SVt_PVAV) {
        RETVAL = &PL_sv_undef;
    } else {
        RETVAL = run_analytics_xs(aTHX_ (AV *)SvRV(values_ref), -1, (AV *)SvRV(ops_ref));
    }
OUTPUT:
    RETVAL

SV *
analytics_column(rows_ref, col_index, ops_ref)
    SV *rows_ref
    IV col_index
    SV *ops_ref
CODE:
    if (col_index < 0 || !rows_ref || !ops_ref || SvMAGICAL(rows_ref) || SvMAGICAL(ops_ref) ||
        !SvROK(rows_ref) || SvTYPE(SvRV(rows_ref)) != SVt_PVAV ||
        !SvROK(ops_ref) || SvTYPE(SvRV(ops_ref)) != SVt_PVAV) {
        RETVAL = &PL_sv_undef;
    } else {
        RETVAL = run_analytics_xs(aTHX_ (AV *)SvRV(rows_ref), (SSize_t)col_index, (AV *)SvRV(ops_ref));
    }
OUTPUT:
    RETVAL

SV *
encode_delimited_fast(result_ref, separator, max_nodes, max_depth, max_bytes)
    SV *result_ref
    SV *separator
    UV max_nodes
    UV max_depth
    UV max_bytes
CODE:
    if (!separator || !SvOK(separator) || SvROK(separator) || SvMAGICAL(separator)) {
        RETVAL = &PL_sv_undef;
    } else {
        STRLEN sep_len = 0;
        const char *sep_str = SvPV_const(separator, sep_len);
        RETVAL = encode_delimited_fast_xs(
            aTHX_ result_ref, sep_str, sep_len, max_nodes, max_depth, max_bytes
        );
    }
OUTPUT:
    RETVAL

SV *
encode_delimited_rows(rows_ref, start, ncols, separator, target_bytes, max_nodes, max_depth, max_bytes, max_out)
    SV *rows_ref
    IV start
    UV ncols
    SV *separator
    UV target_bytes
    UV max_nodes
    UV max_depth
    UV max_bytes
    UV max_out
CODE:
    if (!separator || !SvOK(separator) || SvROK(separator) || SvMAGICAL(separator)) {
        RETVAL = &PL_sv_undef;
    } else {
        STRLEN sep_len = 0;
        const char *sep_str = SvPV_const(separator, sep_len);
        RETVAL = encode_delimited_rows_xs(
            aTHX_ rows_ref, start, ncols, sep_str, sep_len, target_bytes,
            max_nodes, max_depth, max_bytes, max_out
        );
    }
OUTPUT:
    RETVAL

SV *
check_json_within(value_ref, max_nodes, max_depth, max_bytes)
    SV *value_ref
    UV max_nodes
    UV max_depth
    UV max_bytes
CODE:
    {
        rp_json_walk_t st;
        st.nodes = 1;
        st.tree_bytes = 0;
        st.json_bytes = 0;
        st.max_nodes = max_nodes;
        st.max_depth = max_depth;
        st.max_bytes = max_bytes;
        if (walk_json_within(aTHX_ value_ref, 0, &st)) {
            RETVAL = newSVuv(st.json_bytes);
        } else {
            RETVAL = &PL_sv_undef;
        }
    }
OUTPUT:
    RETVAL

SV *
check_tree_fast(value_ref, max_nodes, max_depth, max_bytes, max_scalar_bytes, allowed_ref)
    SV *value_ref
    UV max_nodes
    UV max_depth
    UV max_bytes
    IV max_scalar_bytes
    SV *allowed_ref
CODE:
    {
        tree_walk_t st;
        st.nodes = 1;
        st.bytes = 0;
        st.max_nodes = max_nodes;
        st.max_depth = max_depth;
        st.max_bytes = max_bytes;
        st.max_scalar_bytes = max_scalar_bytes;
        st.allowed_classes = (allowed_ref && !SvMAGICAL(allowed_ref) && SvROK(allowed_ref) &&
                              !SvOBJECT(SvRV(allowed_ref)) &&
                              !has_unsafe_container_magic(aTHX_ SvRV(allowed_ref)) &&
                              SvTYPE(SvRV(allowed_ref)) == SVt_PVHV)
            ? (HV *)SvRV(allowed_ref)
            : NULL;
        if (allowed_ref && SvOK(allowed_ref) && !st.allowed_classes) {
            RETVAL = &PL_sv_undef;
        } else if (st.nodes <= st.max_nodes && walk_tree_fast(aTHX_ value_ref, 0, &st)) {
            AV *res = newAV();
            av_extend(res, 1);
            av_push(res, newSVuv(st.nodes));
            av_push(res, newSVuv(st.bytes));
            RETVAL = newRV_noinc((SV *)res);
        } else {
            RETVAL = &PL_sv_undef;
        }
    }
OUTPUT:
    RETVAL

SV *
admit_scalar_rows(rows_ref, col_count, max_rows, max_total_cells, max_cell_bytes, max_nodes, max_depth, max_response_bytes)
    SV *rows_ref
    UV col_count
    UV max_rows
    UV max_total_cells
    UV max_cell_bytes
    UV max_nodes
    UV max_depth
    UV max_response_bytes
CODE:
    if (!rows_ref || SvMAGICAL(rows_ref) || !SvROK(rows_ref) || SvOBJECT(SvRV(rows_ref)) || SvTYPE(SvRV(rows_ref)) != SVt_PVAV) {
        RETVAL = &PL_sv_undef;
    } else if (admit_scalar_rows_xs(
        aTHX_ (AV *)SvRV(rows_ref), col_count, max_rows, max_total_cells,
        max_cell_bytes, max_nodes, max_depth, max_response_bytes
    )) {
        RETVAL = newSViv(1);
    } else {
        RETVAL = &PL_sv_undef;
    }
OUTPUT:
    RETVAL

SV *
normalize_remote_rows(rows_ref, cols_ref, sv_true, sv_false)
    SV *rows_ref
    SV *cols_ref
    SV *sv_true
    SV *sv_false
CODE:
    if (!rows_ref || !cols_ref || SvMAGICAL(rows_ref) || SvMAGICAL(cols_ref) ||
        !SvROK(rows_ref) || SvOBJECT(SvRV(rows_ref)) || SvTYPE(SvRV(rows_ref)) != SVt_PVAV ||
        !SvROK(cols_ref) || SvOBJECT(SvRV(cols_ref)) || SvTYPE(SvRV(cols_ref)) != SVt_PVAV) {
        RETVAL = &PL_sv_undef;
    } else if (normalize_remote_rows_xs(aTHX_ (AV *)SvRV(rows_ref), (AV *)SvRV(cols_ref), sv_true, sv_false)) {
        RETVAL = newSViv(1);
    } else {
        RETVAL = &PL_sv_undef;
    }
OUTPUT:
    RETVAL

SV *
copy_plain_fast(value, max_nodes, max_depth, max_bytes)
    SV *value
    UV max_nodes
    UV max_depth
    UV max_bytes
CODE:
    {
        dr_copy_st_t st;
        SV *copy;
        st.nodes = 1;
        st.bytes = 0;
        st.max_nodes = max_nodes;
        st.max_depth = max_depth;
        st.max_bytes = max_bytes;
        st.max_digits = 0;
        st.bool_stash = NULL;
        st.track_top = 0;
        st.n_top = 0;
        if (st.nodes > st.max_nodes) {
            RETVAL = &PL_sv_undef;
        } else {
            copy = dr_copy_plain_sv(aTHX_ value, 0, &st);
            RETVAL = copy ? copy : &PL_sv_undef;
        }
    }
OUTPUT:
    RETVAL

SV *
compile_data_rules(self)
    SV *self
CODE:
    RETVAL = newSViv(dr_compile_pack_xs(aTHX_ self));
OUTPUT:
    RETVAL

IV
validate_canonical_value(value)
    SV *value
CODE:
    RETVAL = (IV)validate_canonical_tree(aTHX_ value, 0);
OUTPUT:
    RETVAL

SV *
eval_data_rules(self, stage, operation, action, auth_stage, subject, test_only, max_nodes, max_depth, max_bytes, max_digits, max_work)
    SV *self
    SV *stage
    SV *operation
    SV *action
    SV *auth_stage
    SV *subject
    IV test_only
    UV max_nodes
    UV max_depth
    UV max_bytes
    UV max_digits
    UV max_work
CODE:
    RETVAL = dr_eval_rules_xs(
        aTHX_ self, stage, operation, action, auth_stage, subject,
        (int)test_only, max_nodes, max_depth, max_bytes, max_digits, max_work
    );
OUTPUT:
    RETVAL

SV *
eval_data_rules_kv(self, ...)
    SV *self
CODE:
    {
        SV *stage = NULL, *operation = NULL, *action = NULL, *auth_stage = NULL, *subject = NULL;
        SV **lim_svp;
        HV *lim_hv;
        SV **mn, **md, **mb, **mdig, **mw;
        I32 i;
        RETVAL = &PL_sv_undef;
        if (((items - 1) & 1) == 0 && self && !SvMAGICAL(self) && SvROK(self) &&
            !has_unsafe_container_magic(aTHX_ SvRV(self)) && SvTYPE(SvRV(self)) == SVt_PVHV) {
            int ok = 1;
            for (i = 1; i < items; i += 2) {
                SV *ksv = ST(i);
                SV *vsv = ST(i + 1);
                STRLEN kl;
                const char *ks;
                if (!ksv || !SvPOK(ksv) || SvMAGICAL(ksv)) { ok = 0; break; }
                ks = SvPVX_const(ksv);
                kl = SvCUR(ksv);
                if (kl == 5 && memcmp(ks, "stage", 5) == 0) stage = vsv;
                else if (kl == 7 && memcmp(ks, "subject", 7) == 0) subject = vsv;
                else if (kl == 9 && memcmp(ks, "operation", 9) == 0) operation = vsv;
                else if (kl == 6 && memcmp(ks, "action", 6) == 0) action = vsv;
                else if (kl == 19 && memcmp(ks, "authoritative_stage", 19) == 0) auth_stage = vsv;
                else if (kl == 6 && memcmp(ks, "limits", 6) == 0) { if (vsv && SvOK(vsv)) { ok = 0; break; } }
                else if (kl == 14 && memcmp(ks, "written_fields", 14) == 0) { if (vsv && SvOK(vsv)) { ok = 0; break; } }
                else { ok = 0; break; }
            }
            if (ok && (lim_svp = hv_fetchs((HV *)SvRV(self), "limits", 0)) != NULL &&
                *lim_svp && SvROK(*lim_svp) && SvOBJECT(SvRV(*lim_svp)) &&
                SvTYPE(SvRV(*lim_svp)) == SVt_PVHV) {
                HV *stash = SvSTASH(SvRV(*lim_svp));
                const char *sname = stash ? HvNAME(stash) : NULL;
                if (sname && strcmp(sname, "Selecto::Limits") == 0) {
                    lim_hv = (HV *)SvRV(*lim_svp);
                    mn   = hv_fetchs(lim_hv, "max_expression_nodes", 0);
                    md   = hv_fetchs(lim_hv, "max_expression_depth", 0);
                    mb   = hv_fetchs(lim_hv, "max_state_bytes", 0);
                    mdig = hv_fetchs(lim_hv, "max_rule_numeric_digits", 0);
                    mw   = hv_fetchs(lim_hv, "max_rule_work", 0);
                    if (mn && *mn && md && *md && mb && *mb && mdig && *mdig && mw && *mw) {
                        RETVAL = dr_eval_rules_xs(
                            aTHX_ self, stage, operation, action, auth_stage, subject, 0,
                            SvUV(*mn), SvUV(*md), SvUV(*mb), SvUV(*mdig), SvUV(*mw)
                        );
                    }
                }
            }
        }
    }
OUTPUT:
    RETVAL
