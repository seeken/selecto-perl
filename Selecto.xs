#define PERL_NO_GET_CONTEXT
#include "EXTERN.h"
#include "perl.h"
#include "XSUB.h"

#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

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
        size_t w = (size_t)param;
        double *prefix_sum;
        double *suffix_sum;
        size_t *prefix_cnt;
        size_t *suffix_cnt;
        size_t b;

        if (w < 2) return 0;
        if (n == 0) return 1;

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
    SSize_t n_signed = av_len(src_av) + 1;
    SSize_t n_ops = av_len(ops_av) + 1;
    size_t n = (size_t)n_signed;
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

    if (n_ops > 16) return &PL_sv_undef;
    for (oi = 0; oi < n_ops; oi++) {
        SV **entry = av_fetch(ops_av, oi, 0);
        AV *op_av;
        SV **c_sv;
        SV **p_sv;
        if (!entry || !SvROK(*entry) || SvTYPE(SvRV(*entry)) != SVt_PVAV)
            return &PL_sv_undef;
        op_av = (AV *)SvRV(*entry);
        c_sv = av_fetch(op_av, 0, 0);
        if (!c_sv || !SvOK(*c_sv)) return &PL_sv_undef;
        ops_code[oi] = (int)SvIV(*c_sv);
        p_sv = av_fetch(op_av, 1, 0);
        ops_param[oi] = (p_sv && SvOK(*p_sv)) ? SvNV(*p_sv) : 0.0;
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
            if (!row_sv || !SvROK(row_sv) || SvTYPE(SvRV(row_sv)) != SVt_PVAV || SvMAGICAL(row_sv))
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

    raw_out = build_av_from_doubles(aTHX_ raw_val, raw_valid, n);
    val_out = (n_ops == 0)
        ? build_av_from_doubles(aTHX_ raw_val, raw_valid, n)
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
} out_buf_t;

static int ob_ensure(out_buf_t *ob, size_t add) {
    size_t need = ob->len + add;
    size_t new_cap;
    char *next;
    if (need > ob->max_bytes) return 0;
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
    next = (char *)realloc(ob->buf, new_cap);
    if (!next) return 0;
    ob->buf = next;
    ob->cap = new_cap;
    return 1;
}

static inline int ob_putc(out_buf_t *ob, char c) {
    if (ob->len + 1 > ob->cap) {
        if (!ob_ensure(ob, 1)) return 0;
    } else if (ob->len + 1 > ob->max_bytes) {
        return 0;
    }
    ob->buf[ob->len++] = c;
    return 1;
}

static inline int ob_putmem(out_buf_t *ob, const char *p, size_t n) {
    if (n == 0) return 1;
    if (ob->len + n > ob->cap || ob->len + n > ob->max_bytes) {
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

    do {
        *--p = (char)('0' + (u % 10));
        u /= 10;
    } while (u > 0);
    if (neg) *--p = '-';

    digits_len = (size_t)((tmp + sizeof(tmp)) - p);
    *tree_bytes += digits_len;
    if (*tree_bytes > max_bytes) return 0;

    if (neg) {
        if (!ob_putc(ob, '\'')) return 0;
    }
    return ob_putmem(ob, p, digits_len);
}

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
    size_t i;

    for (i = 0; i < len; i++) {
        unsigned char b = s[i];
        if (b == sep || b == '\t' || b == '\r' || b == '\n') {
            needs_quote = 1;
        } else if (b == '"') {
            needs_quote = 1;
            has_quote = 1;
        } else if (b >= 0x80) {
            needs_quote = 1;
            has_non_ascii = 1;
        }
    }

    formula = is_utf8 ? is_formula_lead_utf8(s, len) : is_formula_lead_latin1(s, len);

    if (!needs_quote) {
        if (formula && !ob_putc(ob, '\'')) return 0;
        return ob_putmem(ob, (const char *)s, len);
    }

    if (!ob_putc(ob, '"')) return 0;
    if (formula && !ob_putc(ob, '\'')) return 0;

    if (!has_quote && (is_utf8 || !has_non_ascii)) {
        if (!ob_putmem(ob, (const char *)s, len)) return 0;
    } else if (is_utf8 || !has_non_ascii) {
        size_t chunk_start = 0;
        for (i = 0; i < len; i++) {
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

static int is_json_pp_bool(pTHX_ SV *sv, int *out_val) {
    if (SvROK(sv) && SvOBJECT(SvRV(sv))) {
        HV *stash = SvSTASH(SvRV(sv));
        const char *name = stash ? HvNAME(stash) : NULL;
        if (name && strcmp(name, "JSON::PP::Boolean") == 0) {
            *out_val = SvTRUE(SvRV(sv)) ? 1 : 0;
            return 1;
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

typedef struct {
    size_t nodes;
    size_t max_nodes;
    size_t max_depth;
    size_t tree_bytes;
    size_t max_bytes;
    const void *active[68];
    size_t active_len;
} json_walk_t;

static int serialize_json_node(pTHX_ SV *sv, size_t depth, json_walk_t *w, out_buf_t *jb) {
    int bval = 0;

    if (depth > w->max_depth) return 0;
    if (!sv || sv == &PL_sv_undef) return ob_putmem(jb, "null", 4);
    if (SvMAGICAL(sv)) return 0;
    if (is_json_pp_bool(aTHX_ sv, &bval)) {
        w->tree_bytes += 1;
        if (w->tree_bytes > w->max_bytes) return 0;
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
            do {
                *--p = (char)('0' + (u % 10));
                u /= 10;
            } while (u > 0);
            if (neg) *--p = '-';
            dlen = (size_t)((tmp + sizeof(tmp)) - p);
            w->tree_bytes += dlen;
            if (w->tree_bytes > w->max_bytes) return 0;
            return ob_putmem(jb, p, dlen);
        }
        if (SvNOK(sv) && !SvPOK(sv)) {
            /* Fall back for bare floats inside JSON to preserve exact Cpanel::JSON::XS formatting */
            return 0;
        }
        {
            STRLEN len = 0;
            const char *p = SvPV_const(sv, len);
            w->tree_bytes += (size_t)len;
            if (w->tree_bytes > w->max_bytes) return 0;
            return ob_put_json_string(jb, (const unsigned char *)p, (size_t)len, SvUTF8(sv) ? 1 : 0);
        }
    }

    {
        SV *rv = SvRV(sv);
        size_t i;
        if (SvOBJECT(rv)) return 0;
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
            if (len > w->max_nodes - w->nodes) { w->active_len--; return 0; }
            w->nodes += len;
            if (!ob_putc(jb, '[')) { w->active_len--; return 0; }
            for (i = 0; i < len; i++) {
                if (i > 0 && !ob_putc(jb, ',')) { w->active_len--; return 0; }
                if (!serialize_json_node(aTHX_ arr[i], depth + 1, w, jb)) { w->active_len--; return 0; }
            }
            w->active_len--;
            return ob_putc(jb, ']');
        }
        if (SvTYPE(rv) == SVt_PVHV) {
            HV *hv = (HV *)rv;
            size_t nkeys = (size_t)HvKEYS(hv);
            hv_sort_entry_t stack_entries[16];
            hv_sort_entry_t *entries = stack_entries;
            size_t idx = 0;
            HE *he;
            int ok = 1;

            if (nkeys > w->max_nodes - w->nodes) { w->active_len--; return 0; }
            w->nodes += nkeys;
            if (nkeys > 16) {
                entries = (hv_sort_entry_t *)malloc(nkeys * sizeof(hv_sort_entry_t));
                if (!entries) { w->active_len--; return 0; }
            }

            hv_iterinit(hv);
            while ((he = hv_iternext(hv)) != NULL && idx < nkeys) {
                I32 klen_i = 0;
                const char *kptr = hv_iterkey(he, &klen_i);
                size_t klen = (size_t)klen_i;
                int kutf8 = HeUTF8(he) ? 1 : 0;
                w->tree_bytes += klen;
                if (w->tree_bytes > w->max_bytes) { ok = 0; break; }
                entries[idx].val = hv_iterval(hv, he);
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
                qsort(entries, idx, sizeof(hv_sort_entry_t), cmp_hv_entry);
            }
            if (ok && !ob_putc(jb, '{')) ok = 0;
            for (i = 0; ok && i < idx; i++) {
                if (i > 0 && !ob_putc(jb, ',')) { ok = 0; break; }
                if (!ob_put_json_string(jb, entries[i].utf8_key, entries[i].utf8_len, 1)) { ok = 0; break; }
                if (!ob_putc(jb, ':')) { ok = 0; break; }
                if (!serialize_json_node(aTHX_ entries[i].val, depth + 1, w, jb)) { ok = 0; break; }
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
    if (SvTYPE(SvRV(result_sv)) != SVt_PVHV || SvOBJECT(SvRV(result_sv))) return &PL_sv_undef;
    root = (HV *)SvRV(result_sv);
    if (HvKEYS(root) != 2) return &PL_sv_undef;

    cols_entry = hv_fetchs(root, "columns", 0);
    rows_entry = hv_fetchs(root, "rows", 0);
    if (!cols_entry || !rows_entry) return &PL_sv_undef;
    if (!SvROK(*cols_entry) || SvTYPE(SvRV(*cols_entry)) != SVt_PVAV || SvOBJECT(SvRV(*cols_entry)) || SvMAGICAL(*cols_entry))
        return &PL_sv_undef;
    if (!SvROK(*rows_entry) || SvTYPE(SvRV(*rows_entry)) != SVt_PVAV || SvOBJECT(SvRV(*rows_entry)) || SvMAGICAL(*rows_entry))
        return &PL_sv_undef;

    cols_av = (AV *)SvRV(*cols_entry);
    rows_av = (AV *)SvRV(*rows_entry);
    ncols_s = av_len(cols_av) + 1;
    nrows_s = av_len(rows_av) + 1;
    ncols = (size_t)ncols_s;
    nrows = (size_t)nrows_s;

    if (max_depth < 3) return &PL_sv_undef;
    if (ncols > 0 && nrows > (size_t)(max_nodes / ncols)) return &PL_sv_undef;
    total_nodes = 1 + 2 + ncols + nrows + (nrows * ncols);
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

    jb.buf = NULL;
    jb.len = 0;
    jb.cap = 0;
    jb.max_bytes = (size_t)max_bytes;

    /* Pre-size output buffer generously to avoid repeated reallocs */
    {
        size_t est = (nrows + 1) * (ncols * 16 + 4);
        if (est < 256) est = 256;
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
        walk.tree_bytes += (size_t)len;
        if (walk.tree_bytes > walk.max_bytes) goto fallback;
        if (!emit_pv_cell(&ob, (const unsigned char *)p, (size_t)len, SvUTF8(sv) ? 1 : 0, sep))
            goto fallback;
    }
    if (!ob_putmem(&ob, "\r\n", 2)) goto fallback;

    /* Data rows */
    rows_arr = AvARRAY(rows_av);
    for (r = 0; r < nrows; r++) {
        SV *row_sv = rows_arr[r];
        AV *row_av;
        SV **cells;
        if (!row_sv || !SvROK(row_sv) || SvMAGICAL(row_sv)) goto fallback;
        if (SvTYPE(SvRV(row_sv)) != SVt_PVAV || SvOBJECT(SvRV(row_sv))) goto fallback;
        row_av = (AV *)SvRV(row_sv);
        if (row_av == rows_av || row_av == cols_av) goto fallback;
        if ((size_t)(av_len(row_av) + 1) != ncols) goto fallback;
        walk.active[2] = (const void *)row_av;
        walk.active_len = 3;
        cells = AvARRAY(row_av);
        for (c = 0; c < ncols; c++) {
            SV *sv = cells[c];
            int bval = 0;
            if (c > 0 && !ob_putc(&ob, (char)sep)) goto fallback;
            if (!sv || sv == &PL_sv_undef) continue;
            if (SvMAGICAL(sv)) goto fallback;
            if (!SvROK(sv)) {
#ifdef SvIsBOOL
                if (SvIsBOOL(sv)) goto fallback;
#endif
                if (!SvOK(sv)) continue;
                if (SvIOK(sv) && !SvPOK(sv)) {
                    if (!emit_int_cell(&ob, SvIOK_UV(sv) ? 1 : 0, SvIVX(sv), SvUVX(sv), &walk.tree_bytes, walk.max_bytes))
                        goto fallback;
                } else {
                    STRLEN len = 0;
                    const char *p = SvPV_const(sv, len);
                    walk.tree_bytes += (size_t)len;
                    if (walk.tree_bytes > walk.max_bytes) goto fallback;
                    if (!emit_pv_cell(&ob, (const unsigned char *)p, (size_t)len, SvUTF8(sv) ? 1 : 0, sep))
                        goto fallback;
                }
                continue;
            }
            if (is_json_pp_bool(aTHX_ sv, &bval)) {
                walk.tree_bytes += 1;
                if (walk.tree_bytes > walk.max_bytes) goto fallback;
                if (bval) {
                    if (!ob_putmem(&ob, "true", 4)) goto fallback;
                } else {
                    if (!ob_putmem(&ob, "false", 5)) goto fallback;
                }
                continue;
            }
            jb.len = 0;
            if (!serialize_json_node(aTHX_ sv, 3, &walk, &jb)) goto fallback;
            if (!emit_pv_cell(&ob, (const unsigned char *)jb.buf, jb.len, 1, sep))
                goto fallback;
        }
        if (!ob_putmem(&ob, "\r\n", 2)) goto fallback;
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

MODULE = Selecto    PACKAGE = Selecto::XS

PROTOTYPES: DISABLE
VERSIONCHECK: DISABLE

SV *
analytics_series(values_ref, ops_ref)
    SV *values_ref
    SV *ops_ref
CODE:
    if (!SvROK(values_ref) || SvTYPE(SvRV(values_ref)) != SVt_PVAV ||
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
    if (col_index < 0 ||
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
    {
        STRLEN sep_len = 0;
        const char *sep_str = SvPV_const(separator, sep_len);
        RETVAL = encode_delimited_fast_xs(
            aTHX_ result_ref, sep_str, sep_len, max_nodes, max_depth, max_bytes
        );
    }
OUTPUT:
    RETVAL
