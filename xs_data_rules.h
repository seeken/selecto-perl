#ifndef SELECTO_XS_DATA_RULES_H
#define SELECTO_XS_DATA_RULES_H

/* Compiled C DataRules engine for Selecto::XS (included from Selecto.xs).
 *
 * Pre-compiles DataRules bindings, ASTs, exact numeric bounds (__int128 up to
 * 34 digits), canonical JSON equality literals, path segments (with precomputed
 * Perl hash values), normalizer pipelines, and flat ASCII DFAs once per parsed
 * DataRules object, attached via PERL_MAGIC_ext with automatic svt_free cleanup.
 *
 * On ANY edge case outside the C fast path (evaluation_limit, cycles, magic,
 * core Perl Booleans, bare NV floats, >34-digit decimals, >64 NFA / >256 DFA
 * states, non-ASCII NFC, tight work budgets, etc.), returns undef so Perl's
 * exact pure-Perl evaluator handles it transparently with 100% parity.
 */

#define DR_MAX_NFA_STATES 64
#define DR_MAX_DFA_STATES 256
#define DR_MAX_VALUE_DEPTH 32
#define DR_MAX_AST_DEPTH 64
#define DR_MAX_REGEX_DEPTH 32
#define DR_MAX_CONTAINER 1000
#define DR_MAX_TEXT_BYTES 4096
#define DR_MIN_FAST_WORK 50000

enum {
    DR_STAGE_INPUT        = 0,
    DR_STAGE_ACTION_INPUT = 1,
    DR_STAGE_CANDIDATE    = 2,
    DR_STAGE_TRANSACTION  = 3,
    DR_STAGE_EVIDENCE     = 4
};

enum {
    DR_OPBIT_INSERT = 1,
    DR_OPBIT_UPDATE = 2,
    DR_OPBIT_DELETE = 4,
    DR_OPBIT_UPSERT = 8
};

enum {
    DR_OP_FALLBACK          = -1,
    DR_OP_ALL               = 0,
    DR_OP_ANY               = 1,
    DR_OP_NOT               = 2,
    DR_OP_PATH_TEST         = 3,
    DR_OP_PRESENCE_REQUIRED = 4,
    DR_OP_PRESENCE_NON_NULL = 5,
    DR_OP_PRESENCE_ABSENT   = 6,
    DR_OP_TYPE_IS           = 7,
    DR_OP_TEXT_NONBLANK     = 8,
    DR_OP_TEXT_LENGTH       = 9,
    DR_OP_TEXT_PATTERN      = 10,
    DR_OP_TEXT_PREFIX       = 11,
    DR_OP_TEXT_SUFFIX       = 12,
    DR_OP_TEXT_CONTAINS     = 13,
    DR_OP_NUM_GT            = 14,
    DR_OP_NUM_GTE           = 15,
    DR_OP_NUM_LT            = 16,
    DR_OP_NUM_LTE           = 17,
    DR_OP_NUM_RANGE         = 18,
    DR_OP_NUM_INTEGER       = 19,
    DR_OP_NUM_MULTIPLE_OF   = 20,
    DR_OP_VALUE_EQ          = 21,
    DR_OP_VALUE_NEQ         = 22,
    DR_OP_MEMBERSHIP_IN     = 23,
    DR_OP_MEMBERSHIP_NOT_IN = 24,
    DR_OP_COLL_COUNT        = 25,
    DR_OP_COLL_SUM          = 26,
    DR_OP_COLL_UNIQUE_BY    = 27,
    DR_OP_COMPARE_PATH      = 28
};

enum {
    DR_TYPE_BOOLEAN    = 0,
    DR_TYPE_INTEGER    = 1,
    DR_TYPE_DECIMAL    = 2,
    DR_TYPE_TEXT       = 3,
    DR_TYPE_COLLECTION = 4,
    DR_TYPE_OBJECT     = 5
};

enum {
    DR_CMP_EQ  = 0,
    DR_CMP_NEQ = 1,
    DR_CMP_GT  = 2,
    DR_CMP_GTE = 3,
    DR_CMP_LT  = 4,
    DR_CMP_LTE = 5
};

enum {
    DR_NORM_TRIM          = 0,
    DR_NORM_UPPER         = 1,
    DR_NORM_LOWER         = 2,
    DR_NORM_LINE_ENDINGS  = 3,
    DR_NORM_EMPTY_TO_NULL = 4,
    DR_NORM_NFC           = 5
};

/* ---- Exact Decimal (__int128, up to 34 digits) -------------------------- */

typedef struct {
    __int128 mantissa;
    int scale;
} dr_dec_t;

static const __int128 DR_POW10_128[35] = {
    (__int128)1,
    (__int128)10,
    (__int128)100,
    (__int128)1000,
    (__int128)10000,
    (__int128)100000,
    (__int128)1000000,
    (__int128)10000000,
    (__int128)100000000,
    (__int128)1000000000,
    (__int128)10000000000LL,
    (__int128)100000000000LL,
    (__int128)1000000000000LL,
    (__int128)10000000000000LL,
    (__int128)100000000000000LL,
    (__int128)1000000000000000LL,
    (__int128)10000000000000000LL,
    (__int128)100000000000000000LL,
    (__int128)1000000000000000000LL,
    (__int128)1000000000000000000LL * 10,
    (__int128)1000000000000000000LL * 100,
    (__int128)1000000000000000000LL * 1000,
    (__int128)1000000000000000000LL * 10000,
    (__int128)1000000000000000000LL * 100000,
    (__int128)1000000000000000000LL * 1000000,
    (__int128)1000000000000000000LL * 10000000,
    (__int128)1000000000000000000LL * 100000000,
    (__int128)1000000000000000000LL * 1000000000,
    (__int128)1000000000000000000LL * 10000000000LL,
    (__int128)1000000000000000000LL * 100000000000LL,
    (__int128)1000000000000000000LL * 1000000000000LL,
    (__int128)1000000000000000000LL * 10000000000000LL,
    (__int128)1000000000000000000LL * 100000000000000LL,
    (__int128)1000000000000000000LL * 1000000000000000LL,
    (__int128)1000000000000000000LL * 10000000000000000LL
};

/* Parse strict portable decimal string: -?(0|[1-9][0-9]*)(\.[0-9]+)?
 * Single-pass parser with uint64_t accumulation for <=18 digits.
 * Returns: 1 = parsed into *out, 0 = not valid decimal syntax,
 *         -1 = exceeds digit limit or >34 digits (fallback)
 */
static int dr_parse_dec_str(const char *s, size_t n, UV max_digits, dr_dec_t *out) {
    size_t i = 0, digits = 0;
    int neg = 0, scale = 0;
    uint64_t m64 = 0;
    __int128 m128 = 0;
    int use128 = 0;

    if (max_digits < (UV)(SIZE_MAX - 2) && n > (size_t)max_digits + 2) return -1;
    if (n == 0) return 0;

    if (s[i] == '-') {
        neg = 1;
        i++;
        if (i >= n) return 0;
    }
    if (s[i] == '0') {
        i++;
        digits = 1;
        if (i < n && s[i] != '.') return 0;
    } else if (s[i] >= '1' && s[i] <= '9') {
        while (i < n && s[i] >= '0' && s[i] <= '9') {
            unsigned d = (unsigned)(s[i] - '0');
            digits++;
            if (!use128) {
                if (digits <= 18) {
                    m64 = m64 * 10ULL + d;
                } else {
                    use128 = 1;
                    m128 = (__int128)m64 * 10 + d;
                }
            } else if (digits <= 34) {
                m128 = m128 * 10 + d;
            }
            i++;
        }
    } else {
        return 0;
    }
    if (i < n) {
        size_t frac_start;
        if (s[i] != '.') return 0;
        i++;
        frac_start = i;
        if (i >= n) return 0;
        while (i < n && s[i] >= '0' && s[i] <= '9') {
            unsigned d = (unsigned)(s[i] - '0');
            digits++;
            if (!use128) {
                if (digits <= 18) {
                    m64 = m64 * 10ULL + d;
                } else {
                    use128 = 1;
                    m128 = (__int128)m64 * 10 + d;
                }
            } else if (digits <= 34) {
                m128 = m128 * 10 + d;
            }
            i++;
        }
        if (i != n) return 0;
        scale = (int)(i - frac_start);
    }
    if (digits > (size_t)max_digits || digits > 34) return -1;
    {
        __int128 m = use128 ? m128 : (__int128)m64;
        if (neg) m = -m;
        out->mantissa = m;
        out->scale = scale;
    }
    return 1;
}

static inline int dr_align_dec(dr_dec_t a, dr_dec_t b, __int128 *la, __int128 *lb) {
    int diff;
    __int128 factor, max_safe;
    if (a.scale == b.scale) {
        *la = a.mantissa;
        *lb = b.mantissa;
        return 1;
    }
    diff = a.scale > b.scale ? (a.scale - b.scale) : (b.scale - a.scale);
    if (diff > 34) return -1;
    factor = DR_POW10_128[diff];
    max_safe = ((__int128)1 << 120) / factor;
    if (a.scale < b.scale) {
        __int128 am = a.mantissa < 0 ? -a.mantissa : a.mantissa;
        if (am > max_safe) return -1;
        *la = a.mantissa * factor;
        *lb = b.mantissa;
    } else {
        __int128 bm = b.mantissa < 0 ? -b.mantissa : b.mantissa;
        if (bm > max_safe) return -1;
        *la = a.mantissa;
        *lb = b.mantissa * factor;
    }
    return 1;
}

/* ---- Stack/heap byte buffer for canonical JSON & unique_by pool --------- */

typedef struct {
    char *data;
    size_t len;
    size_t cap;
    int heap;
} dr_strbuf_t;

static inline void dr_sb_init(dr_strbuf_t *b, char *stack_buf, size_t stack_cap) {
    b->data = stack_buf;
    b->len = 0;
    b->cap = stack_cap;
    b->heap = 0;
}

static inline void dr_sb_free(dr_strbuf_t *b) {
    if (b->heap && b->data) free(b->data);
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
    b->heap = 0;
}

static int dr_sb_grow(dr_strbuf_t *b, size_t need) {
    size_t new_cap = b->cap ? b->cap * 2 : 512;
    char *next;
    while (new_cap < need) {
        if (new_cap > (size_t)1 << 24) return 0;
        new_cap *= 2;
    }
    if (b->heap) {
        next = (char *)realloc(b->data, new_cap);
        if (!next) return 0;
    } else {
        next = (char *)malloc(new_cap);
        if (!next) return 0;
        if (b->len > 0) memcpy(next, b->data, b->len);
    }
    b->data = next;
    b->cap = new_cap;
    b->heap = 1;
    return 1;
}

static inline int dr_sb_putc(dr_strbuf_t *b, char c) {
    if (b->len >= ((size_t)1 << 24)) return 0;
    if (b->len + 1 > b->cap && !dr_sb_grow(b, b->len + 1)) return 0;
    b->data[b->len++] = c;
    return 1;
}

static inline int dr_sb_putmem(dr_strbuf_t *b, const char *p, size_t n) {
    if (n == 0) return 1;
    if (n > ((size_t)1 << 24) || b->len > ((size_t)1 << 24) - n) return 0;
    if (b->len + n > b->cap && !dr_sb_grow(b, b->len + n)) return 0;
    memcpy(b->data + b->len, p, n);
    b->len += n;
    return 1;
}

static inline uint64_t dr_fnv1a(const char *s, size_t n) {
    uint64_t h = 14695981039346656037ULL;
    size_t i;
    for (i = 0; i < n; i++) {
        h ^= (uint64_t)(unsigned char)s[i];
        h *= 1099511628211ULL;
    }
    return h ? h : 1ULL;
}

/* ---- Perl SV helpers ---------------------------------------------------- */

static inline int dr_is_bool_class_name(const char *name) {
    if (!name) return 0;
    return strcmp(name, "JSON::PP::Boolean") == 0
        || strcmp(name, "JSON::XS::Boolean") == 0
        || strcmp(name, "Types::Serialiser::Boolean") == 0;
}

/* Checks if sv is a valid blessed Boolean scalar ref (JSON::PP/XS/Types::Serialiser).
 * Returns: 1 = valid boolean (*out_val = 0|1), 0 = not a boolean class, -1 = invalid boolean object (fallback)
 */
static int dr_check_blessed_bool(pTHX_ SV *sv, int *out_val) {
    SV *rv;
    HV *stash;
    const char *name;
    if (!SvROK(sv)) return 0;
    rv = SvRV(sv);
    if (!SvOBJECT(rv)) return 0;
    stash = SvSTASH(rv);
    name = stash ? HvNAME(stash) : NULL;
    if (!dr_is_bool_class_name(name)) return 0;
    if (SvTYPE(rv) >= SVt_PVAV || SvROK(rv) || SvMAGICAL(rv) || !SvOK(rv)) return -1;
    if (SvPOK(rv)) {
        if (SvCUR(rv) == 1) {
            char c = SvPVX_const(rv)[0];
            if (c == '0' || c == '1') {
                *out_val = (c == '1') ? 1 : 0;
                return 1;
            }
        }
        return -1;
    }
    if (SvIOK(rv) && !SvNOK(rv)) {
        if (SvIsUV(rv)) {
            UV u = SvUVX(rv);
            if (u == 0 || u == 1) { *out_val = (int)u; return 1; }
            return -1;
        } else {
            IV v = SvIVX(rv);
            if (v == 0 || v == 1) { *out_val = (int)v; return 1; }
            return -1;
        }
    }
    return -1;
}

static int dr_has_utf8_surrogate(const unsigned char *s, size_t len) {
    size_t i;
    for (i = 0; i + 2 < len; i++) {
        if (s[i] == 0xED && (s[i + 1] >= 0xA0 && s[i + 1] <= 0xBF)) {
            return 1;
        }
    }
    return 0;
}

static inline int dr_has_non_ascii(const unsigned char *s, size_t len) {
    size_t i;
    for (i = 0; i < len; i++) {
        if (s[i] >= 0x80) return 1;
    }
    return 0;
}

/* Fast NFC quick-check for UTF-8 bytes: every code point in U+0000..U+02FF
 * (ASCII < 0x80 and 2-byte UTF-8 with lead byte 0xC2..0xCB) has NFC_QC=Yes
 * and CCC=0, so any string composed solely of those code points is guaranteed
 * to already be in NFC without invoking Unicode::Normalize::NFC. */
static inline int dr_is_nfc_quick_utf8(const unsigned char *s, size_t len) {
    size_t i = 0;
    while (i < len) {
        unsigned char b = s[i];
        if (b < 0x80) {
            i++;
        } else if (b >= 0xC2 && b <= 0xCB && i + 1 < len && (s[i + 1] & 0xC0) == 0x80) {
            i += 2;
        } else {
            return 0;
        }
    }
    return 1;
}

static size_t dr_utf8_char_len(const unsigned char *s, size_t len) {
    size_t i, chars = 0;
    for (i = 0; i < len; i++) {
        if ((s[i] & 0xC0) != 0x80) chars++;
    }
    return chars;
}

static int dr_sb_put_json_str(dr_strbuf_t *b, const unsigned char *s, size_t len, int is_utf8) {
    static const char HEX[] = "0123456789abcdef";
    size_t i;
    int safe = 1;
    for (i = 0; i < len; i++) {
        unsigned char c = s[i];
        if (c < 0x20 || c == '"' || c == '\\' || (!is_utf8 && c >= 0x80)) { safe = 0; break; }
    }
    if (safe) {
        if (len + 2 > ((size_t)1 << 24) || b->len > ((size_t)1 << 24) - (len + 2)) return 0;
        if (b->len + len + 2 > b->cap && !dr_sb_grow(b, b->len + len + 2)) return 0;
        b->data[b->len++] = '"';
        if (len > 0) {
            memcpy(b->data + b->len, s, len);
            b->len += len;
        }
        b->data[b->len++] = '"';
        return 1;
    }
    if (!dr_sb_putc(b, '"')) return 0;
    for (i = 0; i < len; i++) {
        unsigned char c = s[i];
        if (c == '"') { if (!dr_sb_putmem(b, "\\\"", 2)) return 0; }
        else if (c == '\\') { if (!dr_sb_putmem(b, "\\\\", 2)) return 0; }
        else if (c == '\b') { if (!dr_sb_putmem(b, "\\b", 2)) return 0; }
        else if (c == '\f') { if (!dr_sb_putmem(b, "\\f", 2)) return 0; }
        else if (c == '\n') { if (!dr_sb_putmem(b, "\\n", 2)) return 0; }
        else if (c == '\r') { if (!dr_sb_putmem(b, "\\r", 2)) return 0; }
        else if (c == '\t') { if (!dr_sb_putmem(b, "\\t", 2)) return 0; }
        else if (c < 0x20) {
            char esc[6] = { '\\', 'u', '0', '0', HEX[c >> 4], HEX[c & 0x0F] };
            if (!dr_sb_putmem(b, esc, 6)) return 0;
        } else if (!is_utf8 && c >= 0x80) {
            char u8[2] = { (char)(0xC0 | (c >> 6)), (char)(0x80 | (c & 0x3F)) };
            if (!dr_sb_putmem(b, u8, 2)) return 0;
        } else {
            if (!dr_sb_putc(b, (char)c)) return 0;
        }
    }
    return dr_sb_putc(b, '"');
}

/* Canonical JSON encoder for value.eq / membership.in / collection.unique_by.
 * Returns 1 on OK, 0 on fallback (bare NV float, magic, exotic object, >32 depth).
 */
static int dr_append_canon_json(pTHX_ dr_strbuf_t *b, SV *sv, int depth, UV max_digits) {
    int bval = 0;
    if (depth > DR_MAX_VALUE_DEPTH) return 0;
    if (!sv || !SvOK(sv)) return dr_sb_putmem(b, "null", 4);
    if (SvMAGICAL(sv)) return 0;
    if (SvROK(sv)) {
        SV *rv = SvRV(sv);
        int bc = dr_check_blessed_bool(aTHX_ sv, &bval);
        if (bc == 1) return bval ? dr_sb_putmem(b, "true", 4) : dr_sb_putmem(b, "false", 5);
        if (bc < 0 || SvOBJECT(rv) || has_unsafe_container_magic(aTHX_ rv)) return 0;
        if (SvTYPE(rv) == SVt_PVAV) {
            AV *av = (AV *)rv;
            SSize_t top = av_len(av);
            SSize_t i;
            if (!dr_sb_putc(b, '[')) return 0;
            for (i = 0; i <= top; i++) {
                SV **svp = av_fetch(av, i, 0);
                if (i > 0 && !dr_sb_putc(b, ',')) return 0;
                if (!dr_append_canon_json(aTHX_ b, svp ? *svp : NULL, depth + 1, max_digits)) return 0;
            }
            return dr_sb_putc(b, ']');
        }
        if (SvTYPE(rv) == SVt_PVHV) {
            HV *hv = (HV *)rv;
            size_t nkeys = (size_t)HvUSEDKEYS(hv);
            hv_sort_entry_t stack_entries[16];
            hv_sort_entry_t *entries = stack_entries;
            size_t idx = 0, i;
            HE *he;
            int ok = 1;
            if (nkeys > 16) {
                entries = (hv_sort_entry_t *)malloc(nkeys * sizeof(hv_sort_entry_t));
                if (!entries) return 0;
            }
            hv_iterinit(hv);
            while ((he = hv_iternext(hv)) != NULL && idx < nkeys) {
                I32 klen_i = HeKLEN(he);
                const char *kptr;
                size_t klen;
                int kutf8;
                if (klen_i == HEf_SVKEY) { ok = 0; break; }
                kptr = HeKEY(he);
                klen = (size_t)klen_i;
                kutf8 = HeKUTF8(he) ? 1 : 0;
                entries[idx].val = HeVAL(he);
                entries[idx].orig_len = klen;
                if (kutf8 || !dr_has_non_ascii((const unsigned char *)kptr, klen)) {
                    entries[idx].utf8_key = (const unsigned char *)kptr;
                    entries[idx].utf8_len = klen;
                    entries[idx].owned = 0;
                } else {
                    unsigned char *u = (unsigned char *)malloc(klen * 2 + 1);
                    size_t ulen = 0, j;
                    if (!u) { ok = 0; break; }
                    for (j = 0; j < klen; j++) {
                        unsigned char ch = ((const unsigned char *)kptr)[j];
                        if (ch < 0x80) u[ulen++] = ch;
                        else {
                            u[ulen++] = (unsigned char)(0xC0 | (ch >> 6));
                            u[ulen++] = (unsigned char)(0x80 | (ch & 0x3F));
                        }
                    }
                    entries[idx].utf8_key = u;
                    entries[idx].utf8_len = ulen;
                    entries[idx].owned = 1;
                }
                idx++;
            }
            if (ok && idx > 1) qsort(entries, idx, sizeof(hv_sort_entry_t), cmp_hv_entry);
            if (ok && !dr_sb_putc(b, '{')) ok = 0;
            for (i = 0; ok && i < idx; i++) {
                if (i > 0 && !dr_sb_putc(b, ',')) { ok = 0; break; }
                if (!dr_sb_put_json_str(b, entries[i].utf8_key, entries[i].utf8_len, 1)) { ok = 0; break; }
                if (!dr_sb_putc(b, ':')) { ok = 0; break; }
                if (!dr_append_canon_json(aTHX_ b, entries[i].val, depth + 1, max_digits)) { ok = 0; break; }
            }
            if (ok && !dr_sb_putc(b, '}')) ok = 0;
            for (i = 0; i < idx; i++) {
                if (entries[i].owned) free((void *)entries[i].utf8_key);
            }
            if (entries != stack_entries) free(entries);
            return ok;
        }
        return 0;
    }
    if (is_core_bool(aTHX_ sv)) return 0;
    if (SvPOK(sv)) {
        return dr_sb_put_json_str(b, (const unsigned char *)SvPVX_const(sv), (size_t)SvCUR(sv), SvUTF8(sv) ? 1 : 0);
    }
    if (SvIOK(sv)) {
        char tmp[32];
        char *p = tmp + sizeof(tmp);
        UV u;
        int neg = 0;
        size_t digits = 0;
        if (SvIsUV(sv)) {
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
            digits++;
        } while (u > 0);
        if ((UV)digits > max_digits) return 0;
        if (neg) *--p = '-';
        return dr_sb_putmem(b, p, (size_t)((tmp + sizeof(tmp)) - p));
    }
    return 0;
}

/* Convert copied SV to dr_dec_t.
 * Returns: 1 = OK, 0 = not an exact number (invalid_type), -1 = fallback (exceeds digits / >34 digits / NV)
 */
static int dr_sv_to_dec(pTHX_ SV *sv, UV max_digits, dr_dec_t *out) {
    if (!sv || !SvOK(sv)) return 0;
    if (SvMAGICAL(sv)) return -1;
    if (SvROK(sv)) return 0;
    if (is_core_bool(aTHX_ sv)) return 0;
    if (SvPOK(sv)) {
        return dr_parse_dec_str(SvPVX_const(sv), (size_t)SvCUR(sv), max_digits, out);
    }
    if (SvIOK(sv)) {
        if (SvIsUV(sv)) {
            UV u = SvUVX(sv);
            if ((UV)uv_digit_len(u) > max_digits) return -1;
            out->mantissa = (__int128)u;
            out->scale = 0;
            return 1;
        } else {
            IV v = SvIVX(sv);
            STRLEN d = iv_digit_len(v);
            if (v < 0) d--;
            if ((UV)d > max_digits) return -1;
            out->mantissa = (__int128)v;
            out->scale = 0;
            return 1;
        }
    }
    /* Bare NV float -> fallback */
    return -1;
}

/* ---- Flat ASCII DFA compiler (Thompson NFA -> subset DFA) --------------- */

typedef struct {
    int full;
    int n_nfa;
    int n_dfa;
    uint8_t *accept; /* [n_dfa] */
    int16_t *dfa;    /* [n_dfa * 129] */
} dr_pattern_t;

typedef struct {
    uint64_t eps[DR_MAX_NFA_STATES];
    uint64_t sym[DR_MAX_NFA_STATES][129];
    int n_states;
    const char *p;
    size_t pos;
    size_t len;
    int depth;
    int overflow;
} dr_nfa_builder_t;

typedef struct {
    int start;
    int end;
} dr_nfa_frag_t;

static int dr_nfa_new_state(dr_nfa_builder_t *b) {
    int id;
    if (b->n_states >= DR_MAX_NFA_STATES) {
        b->overflow = 1;
        return -1;
    }
    id = b->n_states++;
    b->eps[id] = 0ULL;
    memset(b->sym[id], 0, sizeof(b->sym[id]));
    return id;
}

static inline void dr_nfa_add_eps(dr_nfa_builder_t *b, int from, int to) {
    if (from >= 0 && to >= 0) b->eps[from] |= (1ULL << to);
}

static void dr_nfa_set_class_bits(uint8_t bits[129], char cls) {
    int c;
    for (c = 0; c < 129; c++) {
        int m = 0;
        if (cls == 'd') m = (c >= '0' && c <= '9');
        else if (cls == 'D') m = !(c >= '0' && c <= '9');
        else if (cls == 'w') m = (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_';
        else if (cls == 'W') m = !((c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_');
        else if (cls == 's') m = (c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == '\v');
        else if (cls == 'S') m = !(c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == '\v');
        if (m) bits[c] = 1;
    }
}

static dr_nfa_frag_t dr_nfa_parse_alt(dr_nfa_builder_t *b);

static dr_nfa_frag_t dr_nfa_parse_atom(dr_nfa_builder_t *b) {
    dr_nfa_frag_t bad = {-1, -1};
    char ch;
    if (b->overflow || b->pos >= b->len) return bad;
    ch = b->p[b->pos];
    if (ch == '(') {
        dr_nfa_frag_t inner;
        if (b->depth >= DR_MAX_REGEX_DEPTH) {
            b->overflow = 1;
            return bad;
        }
        b->depth++;
        b->pos++;
        inner = dr_nfa_parse_alt(b);
        b->depth--;
        if (b->overflow || b->pos >= b->len || b->p[b->pos] != ')') {
            b->overflow = 1;
            return bad;
        }
        b->pos++;
        return inner;
    }
    if (ch == '[') {
        uint8_t bits[129];
        int neg = 0, first = 1, s, e, c;
        memset(bits, 0, sizeof(bits));
        b->pos++;
        if (b->pos < b->len && b->p[b->pos] == '^') {
            neg = 1;
            b->pos++;
        }
        while (b->pos < b->len && (first || b->p[b->pos] != ']')) {
            int low = -1;
            first = 0;
            if (b->p[b->pos] == '\\' && b->pos + 1 < b->len) {
                char esc;
                b->pos++;
                esc = b->p[b->pos++];
                if (esc == 'd' || esc == 'D' || esc == 'w' || esc == 'W' || esc == 's' || esc == 'S') {
                    dr_nfa_set_class_bits(bits, esc);
                    continue;
                }
                if (esc == 't') low = '\t';
                else if (esc == 'r') low = '\r';
                else if (esc == 'n') low = '\n';
                else low = (unsigned char)esc;
            } else {
                low = (unsigned char)b->p[b->pos++];
            }
            if (b->pos + 1 < b->len && b->p[b->pos] == '-' && b->p[b->pos + 1] != ']') {
                int high;
                b->pos++;
                if (b->p[b->pos] == '\\' && b->pos + 1 < b->len) {
                    char esc;
                    b->pos++;
                    esc = b->p[b->pos++];
                    if (esc == 't') high = '\t';
                    else if (esc == 'r') high = '\r';
                    else if (esc == 'n') high = '\n';
                    else high = (unsigned char)esc;
                } else {
                    high = (unsigned char)b->p[b->pos++];
                }
                if (low < 0 || low >= 128 || high < 0 || high >= 128 || low > high) { b->overflow = 1; return bad; }
                for (c = low; c <= high; c++) bits[c] = 1;
            } else if (low >= 0 && low < 128) {
                bits[low] = 1;
            } else {
                b->overflow = 1;
                return bad;
            }
        }
        if (b->pos >= b->len || b->p[b->pos] != ']') { b->overflow = 1; return bad; }
        b->pos++;
        if (neg) {
            for (c = 0; c < 129; c++) bits[c] = bits[c] ? 0 : 1;
        }
        s = dr_nfa_new_state(b);
        e = dr_nfa_new_state(b);
        if (b->overflow) return bad;
        for (c = 0; c < 129; c++) {
            if (bits[c]) b->sym[s][c] |= (1ULL << e);
        }
        {
            dr_nfa_frag_t f = {s, e};
            return f;
        }
    }
    if (ch == '.') {
        int s, e, c;
        b->pos++;
        s = dr_nfa_new_state(b);
        e = dr_nfa_new_state(b);
        if (b->overflow) return bad;
        for (c = 0; c < 129; c++) {
            if (c != '\n') b->sym[s][c] |= (1ULL << e);
        }
        {
            dr_nfa_frag_t f = {s, e};
            return f;
        }
    }
    if (ch == '\\' && b->pos + 1 < b->len) {
        char esc;
        int s, e;
        b->pos++;
        esc = b->p[b->pos++];
        s = dr_nfa_new_state(b);
        e = dr_nfa_new_state(b);
        if (b->overflow) return bad;
        if (esc == 'd' || esc == 'D' || esc == 'w' || esc == 'W' || esc == 's' || esc == 'S') {
            uint8_t bits[129];
            int c;
            memset(bits, 0, sizeof(bits));
            dr_nfa_set_class_bits(bits, esc);
            for (c = 0; c < 129; c++) {
                if (bits[c]) b->sym[s][c] |= (1ULL << e);
            }
        } else {
            int lit = (esc == 't') ? '\t' : (esc == 'r') ? '\r' : (esc == 'n') ? '\n' : (unsigned char)esc;
            if (lit < 128) b->sym[s][lit] |= (1ULL << e);
        }
        {
            dr_nfa_frag_t f = {s, e};
            return f;
        }
    }
    b->pos++;
    {
        int s = dr_nfa_new_state(b);
        int e = dr_nfa_new_state(b);
        dr_nfa_frag_t f;
        if (b->overflow || (unsigned char)ch >= 128) { b->overflow = 1; return bad; }
        b->sym[s][(unsigned char)ch] |= (1ULL << e);
        f.start = s;
        f.end = e;
        return f;
    }
}

static dr_nfa_frag_t dr_nfa_parse_quant(dr_nfa_builder_t *b) {
    dr_nfa_frag_t bad = {-1, -1};
    size_t atom_start = b->pos;
    dr_nfa_frag_t f = dr_nfa_parse_atom(b);
    size_t atom_end = b->pos;
    if (b->overflow) return bad;

    if (b->pos < b->len) {
        char q = b->p[b->pos];
        if (q == '*' || q == '+' || q == '?') {
            int s, e;
            dr_nfa_frag_t res;
            b->pos++;
            s = dr_nfa_new_state(b);
            e = dr_nfa_new_state(b);
            if (b->overflow) return bad;
            dr_nfa_add_eps(b, s, f.start);
            dr_nfa_add_eps(b, f.end, e);
            if (q == '*' || q == '?') dr_nfa_add_eps(b, s, e);
            if (q == '*' || q == '+') dr_nfa_add_eps(b, f.end, f.start);
            res.start = s;
            res.end = e;
            return res;
        }
        if (q == '{') {
            size_t cur = b->pos + 1;
            size_t min_rep = 0, max_rep = 0, after_quant, built = 0;
            int has_max = 1;
            dr_nfa_frag_t acc;
            while (cur < b->len && b->p[cur] >= '0' && b->p[cur] <= '9') {
                min_rep = min_rep * 10 + (size_t)(b->p[cur++] - '0');
                if (min_rep > 64) { b->overflow = 1; return bad; }
            }
            if (cur < b->len && b->p[cur] == ',') {
                cur++;
                if (cur < b->len && b->p[cur] == '}') {
                    has_max = 0;
                } else {
                    while (cur < b->len && b->p[cur] >= '0' && b->p[cur] <= '9') {
                        max_rep = max_rep * 10 + (size_t)(b->p[cur++] - '0');
                        if (max_rep > 64) { b->overflow = 1; return bad; }
                    }
                }
            } else {
                max_rep = min_rep;
            }
            if (cur >= b->len || b->p[cur] != '}') { b->overflow = 1; return bad; }
            after_quant = cur + 1;
            if (has_max && max_rep < min_rep) { b->overflow = 1; return bad; }
            if (min_rep == 0 && has_max && max_rep == 0) {
                int s;
                b->pos = after_quant;
                s = dr_nfa_new_state(b);
                if (b->overflow) return bad;
                acc.start = s;
                acc.end = s;
                return acc;
            }
            if (min_rep == 0) {
                int s = dr_nfa_new_state(b);
                int e = dr_nfa_new_state(b);
                if (b->overflow) return bad;
                acc.start = s;
                dr_nfa_add_eps(b, s, f.start);
                dr_nfa_add_eps(b, s, e);
                dr_nfa_add_eps(b, f.end, e);
                if (!has_max) {
                    dr_nfa_add_eps(b, f.end, f.start);
                    acc.end = e;
                    b->pos = after_quant;
                    return acc;
                }
                acc.end = e;
                built = 1;
            } else {
                acc = f;
                built = 1;
                while (built < min_rep) {
                    dr_nfa_frag_t nxt;
                    b->pos = atom_start;
                    nxt = dr_nfa_parse_atom(b);
                    if (b->overflow || b->pos != atom_end) { b->overflow = 1; return bad; }
                    dr_nfa_add_eps(b, acc.end, nxt.start);
                    acc.end = nxt.end;
                    built++;
                }
                if (!has_max) {
                    dr_nfa_frag_t tail;
                    int e;
                    b->pos = atom_start;
                    tail = dr_nfa_parse_atom(b);
                    e = dr_nfa_new_state(b);
                    if (b->overflow || b->pos != atom_end) { b->overflow = 1; return bad; }
                    dr_nfa_add_eps(b, acc.end, tail.start);
                    dr_nfa_add_eps(b, acc.end, e);
                    dr_nfa_add_eps(b, tail.end, tail.start);
                    dr_nfa_add_eps(b, tail.end, e);
                    acc.end = e;
                    b->pos = after_quant;
                    return acc;
                }
            }
            while (built < max_rep) {
                dr_nfa_frag_t opt;
                int e;
                b->pos = atom_start;
                opt = dr_nfa_parse_atom(b);
                e = dr_nfa_new_state(b);
                if (b->overflow || b->pos != atom_end) { b->overflow = 1; return bad; }
                dr_nfa_add_eps(b, acc.end, opt.start);
                dr_nfa_add_eps(b, acc.end, e);
                dr_nfa_add_eps(b, opt.end, e);
                acc.end = e;
                built++;
            }
            b->pos = after_quant;
            return acc;
        }
    }
    return f;
}

static dr_nfa_frag_t dr_nfa_parse_seq(dr_nfa_builder_t *b) {
    dr_nfa_frag_t bad = {-1, -1};
    dr_nfa_frag_t acc = {-1, -1};
    int has = 0;
    while (!b->overflow && b->pos < b->len && b->p[b->pos] != '|' && b->p[b->pos] != ')') {
        dr_nfa_frag_t part = dr_nfa_parse_quant(b);
        if (b->overflow) return bad;
        if (!has) {
            acc = part;
            has = 1;
        } else {
            dr_nfa_add_eps(b, acc.end, part.start);
            acc.end = part.end;
        }
    }
    if (!has) {
        int s = dr_nfa_new_state(b);
        if (b->overflow) return bad;
        acc.start = s;
        acc.end = s;
    }
    return acc;
}

static dr_nfa_frag_t dr_nfa_parse_alt(dr_nfa_builder_t *b) {
    dr_nfa_frag_t bad = {-1, -1};
    dr_nfa_frag_t first = dr_nfa_parse_seq(b);
    int s, e;
    dr_nfa_frag_t res;
    if (b->overflow) return bad;
    if (b->pos >= b->len || b->p[b->pos] != '|') return first;
    s = dr_nfa_new_state(b);
    e = dr_nfa_new_state(b);
    if (b->overflow) return bad;
    dr_nfa_add_eps(b, s, first.start);
    dr_nfa_add_eps(b, first.end, e);
    while (!b->overflow && b->pos < b->len && b->p[b->pos] == '|') {
        dr_nfa_frag_t branch;
        b->pos++;
        branch = dr_nfa_parse_seq(b);
        if (b->overflow) return bad;
        dr_nfa_add_eps(b, s, branch.start);
        dr_nfa_add_eps(b, branch.end, e);
    }
    res.start = s;
    res.end = e;
    return res;
}

static uint64_t dr_nfa_eps_closure(const dr_nfa_builder_t *b, uint64_t mask) {
    uint64_t closure = mask;
    uint64_t frontier = mask;
    while (frontier) {
        int bit = __builtin_ctzll(frontier);
        uint64_t nxt;
        frontier &= frontier - 1ULL;
        nxt = b->eps[bit] & ~closure;
        closure |= nxt;
        frontier |= nxt;
    }
    return closure;
}

static int dr_pattern_compile(dr_pattern_t *out, const char *pattern, size_t len, int full) {
    dr_nfa_builder_t b;
    dr_nfa_frag_t frag;
    uint64_t nfa_trans[DR_MAX_NFA_STATES][129];
    uint64_t eps_closures[DR_MAX_NFA_STATES];
    uint64_t start_mask, finish_bit;
    uint64_t masks[DR_MAX_DFA_STATES];
    uint8_t accept_tmp[DR_MAX_DFA_STATES];
    int16_t dfa_tmp[DR_MAX_DFA_STATES][129];
    int n_dfa = 1, s, sym, st;

    memset(out, 0, sizeof(*out));
    out->full = full;
    memset(&b, 0, sizeof(b));
    b.p = pattern;
    b.pos = 0;
    b.len = len;

    frag = dr_nfa_parse_alt(&b);
    if (b.overflow || b.pos != b.len || frag.start < 0 || frag.end < 0) return 0;

    for (s = 0; s < b.n_states; s++) {
        eps_closures[s] = dr_nfa_eps_closure(&b, 1ULL << s);
    }
    for (s = 0; s < b.n_states; s++) {
        for (sym = 0; sym < 129; sym++) {
            uint64_t raw = b.sym[s][sym];
            uint64_t closed = 0ULL;
            while (raw) {
                int bit = __builtin_ctzll(raw);
                raw &= raw - 1ULL;
                closed |= eps_closures[bit];
            }
            nfa_trans[s][sym] = closed;
        }
    }
    start_mask = eps_closures[frag.start];
    finish_bit = 1ULL << frag.end;
    masks[0] = start_mask;
    accept_tmp[0] = (start_mask & finish_bit) ? 1 : 0;

    for (st = 0; st < n_dfa; st++) {
        uint64_t cur = masks[st];
        for (sym = 0; sym < 129; sym++) {
            uint64_t nxt = 0ULL;
            uint64_t rem = cur;
            while (rem) {
                int bit = __builtin_ctzll(rem);
                rem &= rem - 1ULL;
                nxt |= nfa_trans[bit][sym];
            }
            if (!full) nxt |= start_mask;
            if (nxt == 0ULL) {
                dfa_tmp[st][sym] = -1;
            } else {
                int found = -1, k;
                for (k = 0; k < n_dfa; k++) {
                    if (masks[k] == nxt) { found = k; break; }
                }
                if (found < 0) {
                    if (n_dfa >= DR_MAX_DFA_STATES) return 0;
                    found = n_dfa++;
                    masks[found] = nxt;
                    accept_tmp[found] = (nxt & finish_bit) ? 1 : 0;
                }
                dfa_tmp[st][sym] = (int16_t)found;
            }
        }
    }

    out->accept = (uint8_t *)malloc((size_t)n_dfa * sizeof(uint8_t));
    out->dfa = (int16_t *)malloc((size_t)n_dfa * 129U * sizeof(int16_t));
    if (!out->accept || !out->dfa) {
        free(out->accept);
        free(out->dfa);
        out->accept = NULL;
        out->dfa = NULL;
        return 0;
    }
    memcpy(out->accept, accept_tmp, (size_t)n_dfa * sizeof(uint8_t));
    memcpy(out->dfa, dfa_tmp, (size_t)n_dfa * 129U * sizeof(int16_t));
    out->n_nfa = b.n_states;
    out->n_dfa = n_dfa;
    return 1;
}

static inline int dr_pattern_match(const dr_pattern_t *p, const unsigned char *s, size_t len, int is_utf8) {
    int st = 0;
    const int16_t *dfa = p->dfa;
    const uint8_t *accept = p->accept;
    size_t i = 0;
    if (!p->full && accept[0]) return 1;
    while (i < len) {
        unsigned char b = s[i];
        int sym;
        if (b < 0x80) {
            sym = (int)b;
            i++;
        } else {
            sym = 128;
            i++;
            if (is_utf8) {
                while (i < len && (s[i] & 0xC0) == 0x80) i++;
            }
        }
        st = dfa[(size_t)st * 129U + (size_t)sym];
        if (st < 0) return 0;
        if (!p->full && accept[st]) return 1;
    }
    return p->full ? (accept[st] != 0) : 0;
}

/* ---- Compiled AST & RulePack structs (pure C memory, zero SV* refs) ----- */

typedef struct {
    char *str;
    size_t len;
    U32 hash;
    int is_utf8;
} dr_str_t;

typedef struct {
    char *key;
    size_t len;
    I32 klen_arg; /* -(I32)len if UTF-8 non-ASCII, else (I32)len */
    U32 hash;
    int is_utf8;
} dr_seg_t;

typedef struct {
    dr_seg_t *segs;
    size_t len;
} dr_path_t;

typedef struct {
    char *data;
    size_t len;
    uint64_t hash;
} dr_canon_t;

typedef struct dr_node_s dr_node_t;
struct dr_node_s {
    int op;
    dr_node_t *children;
    size_t n_children;
    dr_path_t path;
    int subop;
    /* Integer count bounds (text.length / collection.count) */
    int has_exact, has_min, has_max;
    int64_t exact_i, min_i, max_i;
    /* Decimal bounds (number.* / collection.sum) */
    dr_dec_t dec_a;
    dr_dec_t dec_b;
    dr_dec_t dec_exact;
    int inc_min, inc_max;
    /* Text operand (prefix / suffix / contains, stored as UTF-8) */
    dr_str_t text;
    int text_has_non_ascii;
    /* Canonical JSON literal(s) (value.eq/neq, membership.in/not_in) */
    dr_canon_t canon;
    dr_canon_t *members;
    size_t n_members;
    /* Pattern */
    dr_pattern_t *pattern;
    /* Unique-by paths */
    dr_path_t *unique_paths;
    size_t n_unique_paths;
};

typedef struct {
    int scope_id;
    int op_mask;
    dr_str_t action;
    dr_path_t path;
    int loc_id;
    int required;
    int needs_post_norm;
    int has_fallback;
    int *norm_steps;
    size_t n_norm_steps;
    dr_node_t *cond_node;
    dr_node_t *rule_node;
    /* Outcome / obligation metadata */
    dr_str_t binding_id;
    dr_str_t rule_id;
    int rule_ver_is_iv;
    IV rule_ver_iv;
    dr_str_t rule_ver_str;
    int has_msg_default;
    dr_str_t msg_default;
    int has_msg_key;
    dr_str_t msg_key;
} dr_binding_t;

typedef struct {
    size_t *binding_idxs;
    size_t n_bindings;
    size_t *norm_idxs;     /* pre-deduplicated by loc_id, only bindings with n_norm_steps > 0 */
    size_t n_norms;
    int any_normalizer;
} dr_bucket_t;

typedef struct {
    dr_str_t action;
    dr_bucket_t op_buckets[5]; /* 0=none, 1=insert, 2=update, 3=delete, 4=upsert */
} dr_action_bucket_t;

typedef struct {
    dr_binding_t *bindings;
    size_t n_bindings;
    int max_loc_id;
    /* Pre-bucketed by [scope_id][op_idx] for non-action stages */
    dr_bucket_t buckets[5][5];
    /* Pre-bucketed per action name for DR_STAGE_ACTION_INPUT */
    dr_action_bucket_t *action_buckets;
    size_t n_action_buckets;
} dr_pack_t;

static void dr_free_str(dr_str_t *s) {
    free(s->str);
    s->str = NULL;
    s->len = 0;
}

static void dr_free_path(dr_path_t *p) {
    if (p->segs) {
        size_t i;
        for (i = 0; i < p->len; i++) free(p->segs[i].key);
        free(p->segs);
        p->segs = NULL;
        p->len = 0;
    }
}

static void dr_free_node(dr_node_t *n) {
    size_t i;
    if (!n) return;
    if (n->children) {
        for (i = 0; i < n->n_children; i++) dr_free_node(&n->children[i]);
        free(n->children);
    }
    dr_free_path(&n->path);
    dr_free_str(&n->text);
    free(n->canon.data);
    if (n->members) {
        for (i = 0; i < n->n_members; i++) free(n->members[i].data);
        free(n->members);
    }
    if (n->pattern) {
        free(n->pattern->accept);
        free(n->pattern->dfa);
        free(n->pattern);
    }
    if (n->unique_paths) {
        for (i = 0; i < n->n_unique_paths; i++) dr_free_path(&n->unique_paths[i]);
        free(n->unique_paths);
    }
}

static void dr_free_bucket(dr_bucket_t *bk) {
    free(bk->binding_idxs);
    free(bk->norm_idxs);
    bk->binding_idxs = NULL;
    bk->norm_idxs = NULL;
    bk->n_bindings = 0;
    bk->n_norms = 0;
    bk->any_normalizer = 0;
}

static void dr_free_pack(dr_pack_t *pack) {
    size_t i, s, o;
    if (!pack) return;
    for (s = 0; s < 5; s++) {
        for (o = 0; o < 5; o++) {
            dr_free_bucket(&pack->buckets[s][o]);
        }
    }
    if (pack->action_buckets) {
        for (i = 0; i < pack->n_action_buckets; i++) {
            dr_free_str(&pack->action_buckets[i].action);
            for (o = 0; o < 5; o++) {
                dr_free_bucket(&pack->action_buckets[i].op_buckets[o]);
            }
        }
        free(pack->action_buckets);
    }
    for (i = 0; i < pack->n_bindings; i++) {
        dr_binding_t *b = &pack->bindings[i];
        dr_free_str(&b->action);
        dr_free_path(&b->path);
        free(b->norm_steps);
        if (b->cond_node) { dr_free_node(b->cond_node); free(b->cond_node); }
        if (b->rule_node) { dr_free_node(b->rule_node); free(b->rule_node); }
        dr_free_str(&b->binding_id);
        dr_free_str(&b->rule_id);
        dr_free_str(&b->rule_ver_str);
        dr_free_str(&b->msg_default);
        dr_free_str(&b->msg_key);
    }
    free(pack->bindings);
    free(pack);
}

static int dr_mg_free(pTHX_ SV *sv, MAGIC *mg) {
    PERL_UNUSED_CONTEXT;
    (void)sv;
    if (mg->mg_ptr) {
        dr_free_pack((dr_pack_t *)mg->mg_ptr);
        mg->mg_ptr = NULL;
    }
    return 0;
}

static MGVTBL dr_pack_vtbl = {
    NULL, NULL, NULL, NULL, dr_mg_free, NULL, NULL, NULL
};

/* ---- Compilation helpers (from Perl HV/AV directly into C structs) ------ */

/* Text of a scalar without caching a string slot (SVp_POK) on the caller's
 * own SV: a native integer or float stringified in place would afterwards
 * read as text to JSON encoders and the portable scalar-kind classifier. */
static SV *dr_text_view(pTHX_ SV *sv) {
    return SvPOK(sv) ? sv : sv_2mortal(newSVsv(sv));
}

static int dr_copy_sv_str(pTHX_ SV *sv, dr_str_t *out) {
    STRLEN len = 0;
    const char *p;
    if (!sv || !SvOK(sv) || SvROK(sv) || SvMAGICAL(sv)) return 0;
    sv = dr_text_view(aTHX_ sv);
    p = SvPV_const(sv, len);
    out->str = (char *)malloc((size_t)len + 1);
    if (!out->str) return 0;
    if (len > 0) memcpy(out->str, p, (size_t)len);
    out->str[len] = '\0';
    out->len = (size_t)len;
    out->is_utf8 = SvUTF8(sv) ? 1 : 0;
    PERL_HASH(out->hash, out->str, out->len);
    return 1;
}

static int dr_copy_sv_utf8(pTHX_ SV *sv, dr_str_t *out, int *has_non_ascii_out) {
    STRLEN len = 0;
    const unsigned char *p;
    int is_u8, non_asc;
    if (!sv || !SvOK(sv) || SvROK(sv) || SvMAGICAL(sv)) return 0;
    sv = dr_text_view(aTHX_ sv);
    p = (const unsigned char *)SvPV_const(sv, len);
    if ((size_t)len > ((size_t)1 << 20)) return 0;
    is_u8 = SvUTF8(sv) ? 1 : 0;
    non_asc = dr_has_non_ascii(p, (size_t)len);
    if (has_non_ascii_out) *has_non_ascii_out = non_asc;
    if (is_u8 || !non_asc) {
        out->str = (char *)malloc((size_t)len + 1);
        if (!out->str) return 0;
        if (len > 0) memcpy(out->str, p, (size_t)len);
        out->str[len] = '\0';
        out->len = (size_t)len;
        out->is_utf8 = non_asc ? 1 : 0;
        return 1;
    } else {
        /* Upgrade Latin-1 bytes to UTF-8 */
        size_t i, ulen = 0;
        out->str = (char *)malloc((size_t)len * 2 + 1);
        if (!out->str) return 0;
        for (i = 0; i < (size_t)len; i++) {
            unsigned char b = p[i];
            if (b < 0x80) out->str[ulen++] = (char)b;
            else {
                out->str[ulen++] = (char)(0xC0 | (b >> 6));
                out->str[ulen++] = (char)(0x80 | (b & 0x3F));
            }
        }
        out->str[ulen] = '\0';
        out->len = ulen;
        out->is_utf8 = 1;
        return 1;
    }
}

static int dr_compile_path(pTHX_ SV *path_sv, dr_path_t *out) {
    AV *av;
    SSize_t top, i;
    memset(out, 0, sizeof(*out));
    if (!path_sv || SvMAGICAL(path_sv) || !SvROK(path_sv) ||
        SvOBJECT(SvRV(path_sv)) || has_unsafe_container_magic(aTHX_ SvRV(path_sv)) ||
        SvTYPE(SvRV(path_sv)) != SVt_PVAV) return 0;
    av = (AV *)SvRV(path_sv);
    top = av_len(av);
    if (top < 0 || top >= DR_MAX_VALUE_DEPTH) return 0;
    out->segs = (dr_seg_t *)calloc((size_t)(top + 1), sizeof(dr_seg_t));
    if (!out->segs) return 0;
    out->len = (size_t)(top + 1);
    for (i = 0; i <= top; i++) {
        SV **svp = av_fetch(av, i, 0);
        dr_str_t tmp = {NULL, 0, 0, 0};
        int non_asc = 0;
        if (!svp || !*svp || !dr_copy_sv_utf8(aTHX_ *svp, &tmp, &non_asc) || tmp.len > DR_MAX_TEXT_BYTES) {
            dr_free_str(&tmp);
            dr_free_path(out);
            return 0;
        }
        out->segs[i].key = tmp.str;
        out->segs[i].len = tmp.len;
        out->segs[i].is_utf8 = tmp.is_utf8;
        out->segs[i].klen_arg = non_asc ? -(I32)tmp.len : (I32)tmp.len;
        if (non_asc) {
            out->segs[i].hash = 0;
        } else {
            PERL_HASH(out->segs[i].hash, tmp.str, tmp.len);
        }
    }
    return 1;
}

static int dr_parse_count_sv(pTHX_ SV *sv, int64_t *out) {
    dr_dec_t d;
    if (dr_sv_to_dec(aTHX_ sv, 18, &d) != 1) return 0;
    if (d.scale != 0 || d.mantissa < 0 || d.mantissa > INT64_MAX) return 0;
    *out = (int64_t)d.mantissa;
    return 1;
}

static int dr_compile_canon(pTHX_ SV *sv, dr_canon_t *out) {
    char stack_buf[512];
    dr_strbuf_t sb;
    dr_sb_init(&sb, stack_buf, sizeof(stack_buf));
    if (!dr_append_canon_json(aTHX_ &sb, sv, 0, 1024)) {
        dr_sb_free(&sb);
        return 0;
    }
    out->data = (char *)malloc(sb.len + 1);
    if (!out->data) {
        dr_sb_free(&sb);
        return 0;
    }
    if (sb.len > 0) memcpy(out->data, sb.data, sb.len);
    out->data[sb.len] = '\0';
    out->len = sb.len;
    out->hash = dr_fnv1a(out->data, out->len);
    dr_sb_free(&sb);
    return 1;
}

static int dr_compile_node(pTHX_ SV *test_sv, dr_node_t *out, int depth) {
    HV *hv;
    SV **op_svp;
    const char *op;
    STRLEN op_len;

    memset(out, 0, sizeof(*out));
    if (depth > DR_MAX_AST_DEPTH) return 0;
    if (!test_sv || SvMAGICAL(test_sv) || !SvROK(test_sv) ||
        SvOBJECT(SvRV(test_sv)) || has_unsafe_container_magic(aTHX_ SvRV(test_sv)) ||
        SvTYPE(SvRV(test_sv)) != SVt_PVHV) return 0;
    hv = (HV *)SvRV(test_sv);
    op_svp = hv_fetchs(hv, "op", 0);
    if (!op_svp || !*op_svp || SvMAGICAL(*op_svp) || SvROK(*op_svp) || !SvPOK(*op_svp)) return 0;
    op = SvPVX_const(*op_svp);
    op_len = SvCUR(*op_svp);

    if (op_len == 3 && memcmp(op, "all", 3) == 0) {
        SV **rules_svp = hv_fetchs(hv, "rules", 0);
        AV *av;
        SSize_t top, i;
        if (!rules_svp || !*rules_svp || SvMAGICAL(*rules_svp) || !SvROK(*rules_svp) ||
            SvOBJECT(SvRV(*rules_svp)) || has_unsafe_container_magic(aTHX_ SvRV(*rules_svp)) ||
            SvTYPE(SvRV(*rules_svp)) != SVt_PVAV) return 0;
        av = (AV *)SvRV(*rules_svp);
        top = av_len(av);
        if (top < 0 || top >= DR_MAX_CONTAINER) return 0;
        out->op = DR_OP_ALL;
        out->children = (dr_node_t *)calloc((size_t)(top + 1), sizeof(dr_node_t));
        if (!out->children) return 0;
        out->n_children = (size_t)(top + 1);
        for (i = 0; i <= top; i++) {
            SV **c = av_fetch(av, i, 0);
            if (!c || !dr_compile_node(aTHX_ *c, &out->children[i], depth + 1)) return 0;
        }
        return 1;
    }
    if (op_len == 3 && memcmp(op, "any", 3) == 0) {
        SV **rules_svp = hv_fetchs(hv, "rules", 0);
        AV *av;
        SSize_t top, i;
        if (!rules_svp || !*rules_svp || SvMAGICAL(*rules_svp) || !SvROK(*rules_svp) ||
            SvOBJECT(SvRV(*rules_svp)) || has_unsafe_container_magic(aTHX_ SvRV(*rules_svp)) ||
            SvTYPE(SvRV(*rules_svp)) != SVt_PVAV) return 0;
        av = (AV *)SvRV(*rules_svp);
        top = av_len(av);
        if (top < 0 || top >= DR_MAX_CONTAINER) return 0;
        out->op = DR_OP_ANY;
        out->children = (dr_node_t *)calloc((size_t)(top + 1), sizeof(dr_node_t));
        if (!out->children) return 0;
        out->n_children = (size_t)(top + 1);
        for (i = 0; i <= top; i++) {
            SV **c = av_fetch(av, i, 0);
            if (!c || !dr_compile_node(aTHX_ *c, &out->children[i], depth + 1)) return 0;
        }
        return 1;
    }
    if (op_len == 3 && memcmp(op, "not", 3) == 0) {
        SV **rule_svp = hv_fetchs(hv, "rule", 0);
        if (!rule_svp) return 0;
        out->op = DR_OP_NOT;
        out->children = (dr_node_t *)calloc(1, sizeof(dr_node_t));
        if (!out->children) return 0;
        out->n_children = 1;
        return dr_compile_node(aTHX_ *rule_svp, &out->children[0], depth + 1);
    }
    if (op_len == 9 && memcmp(op, "path.test", 9) == 0) {
        SV **path_svp = hv_fetchs(hv, "path", 0);
        SV **sub_svp = hv_fetchs(hv, "test", 0);
        if (!path_svp || !sub_svp) return 0;
        out->op = DR_OP_PATH_TEST;
        if (!dr_compile_path(aTHX_ *path_svp, &out->path)) return 0;
        out->children = (dr_node_t *)calloc(1, sizeof(dr_node_t));
        if (!out->children) return 0;
        out->n_children = 1;
        return dr_compile_node(aTHX_ *sub_svp, &out->children[0], depth + 1);
    }
    if (op_len == 17 && memcmp(op, "presence.required", 17) == 0) {
        out->op = DR_OP_PRESENCE_REQUIRED;
        return 1;
    }
    if (op_len == 17 && memcmp(op, "presence.non_null", 17) == 0) {
        out->op = DR_OP_PRESENCE_NON_NULL;
        return 1;
    }
    if (op_len == 15 && memcmp(op, "presence.absent", 15) == 0) {
        out->op = DR_OP_PRESENCE_ABSENT;
        return 1;
    }
    if (op_len == 7 && memcmp(op, "type.is", 7) == 0) {
        SV **t_svp = hv_fetchs(hv, "type", 0);
        const char *ts;
        STRLEN tl;
        if (!t_svp || !*t_svp || !SvPOK(*t_svp)) return 0;
        ts = SvPVX_const(*t_svp);
        tl = SvCUR(*t_svp);
        out->op = DR_OP_TYPE_IS;
        if (tl == 7 && memcmp(ts, "boolean", 7) == 0) out->subop = DR_TYPE_BOOLEAN;
        else if (tl == 7 && memcmp(ts, "integer", 7) == 0) out->subop = DR_TYPE_INTEGER;
        else if (tl == 7 && memcmp(ts, "decimal", 7) == 0) out->subop = DR_TYPE_DECIMAL;
        else if ((tl == 4 && memcmp(ts, "text", 4) == 0) || (tl == 6 && memcmp(ts, "string", 6) == 0)) out->subop = DR_TYPE_TEXT;
        else if (tl == 10 && memcmp(ts, "collection", 10) == 0) out->subop = DR_TYPE_COLLECTION;
        else if (tl == 6 && memcmp(ts, "object", 6) == 0) out->subop = DR_TYPE_OBJECT;
        else return 0;
        return 1;
    }
    if (op_len == 13 && memcmp(op, "text.nonblank", 13) == 0) {
        out->op = DR_OP_TEXT_NONBLANK;
        return 1;
    }
    if ((op_len == 11 && memcmp(op, "text.length", 11) == 0) ||
        (op_len == 16 && memcmp(op, "collection.count", 16) == 0)) {
        SV **s;
        out->op = (op_len == 11) ? DR_OP_TEXT_LENGTH : DR_OP_COLL_COUNT;
        if ((s = hv_fetchs(hv, "exact", 0)) != NULL) {
            if (!dr_parse_count_sv(aTHX_ *s, &out->exact_i)) { out->op = DR_OP_FALLBACK; return 1; }
            out->has_exact = 1;
        }
        if ((s = hv_fetchs(hv, "min", 0)) != NULL) {
            if (!dr_parse_count_sv(aTHX_ *s, &out->min_i)) { out->op = DR_OP_FALLBACK; return 1; }
            out->has_min = 1;
        }
        if ((s = hv_fetchs(hv, "max", 0)) != NULL) {
            if (!dr_parse_count_sv(aTHX_ *s, &out->max_i)) { out->op = DR_OP_FALLBACK; return 1; }
            out->has_max = 1;
        }
        return 1;
    }
    if (op_len == 12 && memcmp(op, "text.pattern", 12) == 0) {
        SV **p_svp = hv_fetchs(hv, "pattern", 0);
        SV **m_svp = hv_fetchs(hv, "match", 0);
        int full;
        if (!p_svp || !*p_svp || SvMAGICAL(*p_svp) || SvROK(*p_svp) || !SvPOK(*p_svp) ||
            !m_svp || !*m_svp || SvMAGICAL(*m_svp) || SvROK(*m_svp) || !SvPOK(*m_svp)) return 0;
        full = (SvCUR(*m_svp) == 4 && memcmp(SvPVX_const(*m_svp), "full", 4) == 0) ? 1 : 0;
        out->pattern = (dr_pattern_t *)malloc(sizeof(dr_pattern_t));
        if (!out->pattern) return 0;
        if (!dr_pattern_compile(out->pattern, SvPVX_const(*p_svp), (size_t)SvCUR(*p_svp), full)) {
            free(out->pattern);
            out->pattern = NULL;
            out->op = DR_OP_FALLBACK;
            return 1;
        }
        out->op = DR_OP_TEXT_PATTERN;
        return 1;
    }
    if ((op_len == 11 && memcmp(op, "text.prefix", 11) == 0) ||
        (op_len == 11 && memcmp(op, "text.suffix", 11) == 0) ||
        (op_len == 13 && memcmp(op, "text.contains", 13) == 0)) {
        SV **t_svp = hv_fetchs(hv, "text", 0);
        if (!t_svp || !*t_svp) return 0;
        if (op_len == 13) out->op = DR_OP_TEXT_CONTAINS;
        else if (op[5] == 'p') out->op = DR_OP_TEXT_PREFIX;
        else out->op = DR_OP_TEXT_SUFFIX;
        return dr_copy_sv_utf8(aTHX_ *t_svp, &out->text, &out->text_has_non_ascii);
    }
    if ((op_len == 9 && memcmp(op, "number.gt", 9) == 0) ||
        (op_len == 10 && memcmp(op, "number.gte", 10) == 0) ||
        (op_len == 9 && memcmp(op, "number.lt", 9) == 0) ||
        (op_len == 10 && memcmp(op, "number.lte", 10) == 0)) {
        SV **b_svp = hv_fetchs(hv, "bound", 0);
        if (!b_svp) return 0;
        if (dr_sv_to_dec(aTHX_ *b_svp, 34, &out->dec_a) != 1) {
            out->op = DR_OP_FALLBACK;
            return 1;
        }
        if (op[7] == 'g') out->op = (op_len == 9) ? DR_OP_NUM_GT : DR_OP_NUM_GTE;
        else out->op = (op_len == 9) ? DR_OP_NUM_LT : DR_OP_NUM_LTE;
        return 1;
    }
    if (op_len == 12 && memcmp(op, "number.range", 12) == 0) {
        SV **min_svp = hv_fetchs(hv, "min", 0);
        SV **max_svp = hv_fetchs(hv, "max", 0);
        SV **imin_svp = hv_fetchs(hv, "include_min", 0);
        SV **imax_svp = hv_fetchs(hv, "include_max", 0);
        int bv = 1;
        if (!min_svp || !max_svp) return 0;
        if (dr_sv_to_dec(aTHX_ *min_svp, 34, &out->dec_a) != 1 ||
            dr_sv_to_dec(aTHX_ *max_svp, 34, &out->dec_b) != 1) {
            out->op = DR_OP_FALLBACK;
            return 1;
        }
        out->inc_min = 1;
        if (imin_svp && *imin_svp) {
            if (dr_check_blessed_bool(aTHX_ *imin_svp, &bv) == 1) out->inc_min = bv;
            else out->inc_min = SvTRUE(*imin_svp) ? 1 : 0;
        }
        out->inc_max = 1;
        if (imax_svp && *imax_svp) {
            if (dr_check_blessed_bool(aTHX_ *imax_svp, &bv) == 1) out->inc_max = bv;
            else out->inc_max = SvTRUE(*imax_svp) ? 1 : 0;
        }
        out->op = DR_OP_NUM_RANGE;
        return 1;
    }
    if (op_len == 14 && memcmp(op, "number.integer", 14) == 0) {
        out->op = DR_OP_NUM_INTEGER;
        return 1;
    }
    if (op_len == 18 && memcmp(op, "number.multiple_of", 18) == 0) {
        SV **f_svp = hv_fetchs(hv, "factor", 0);
        if (!f_svp) return 0;
        if (dr_sv_to_dec(aTHX_ *f_svp, 34, &out->dec_a) != 1) {
            out->op = DR_OP_FALLBACK;
            return 1;
        }
        out->op = DR_OP_NUM_MULTIPLE_OF;
        return 1;
    }
    if ((op_len == 8 && memcmp(op, "value.eq", 8) == 0) ||
        (op_len == 9 && memcmp(op, "value.neq", 9) == 0)) {
        SV **v_svp = hv_fetchs(hv, "value", 0);
        if (!v_svp) return 0;
        if (!dr_compile_canon(aTHX_ *v_svp, &out->canon)) {
            out->op = DR_OP_FALLBACK;
            return 1;
        }
        out->op = (op_len == 8) ? DR_OP_VALUE_EQ : DR_OP_VALUE_NEQ;
        return 1;
    }
    if ((op_len == 13 && memcmp(op, "membership.in", 13) == 0) ||
        (op_len == 17 && memcmp(op, "membership.not_in", 17) == 0)) {
        SV **vals_svp = hv_fetchs(hv, "values", 0);
        AV *av;
        SSize_t top, i;
        if (!vals_svp || !*vals_svp || SvMAGICAL(*vals_svp) || !SvROK(*vals_svp) ||
            SvOBJECT(SvRV(*vals_svp)) || has_unsafe_container_magic(aTHX_ SvRV(*vals_svp)) ||
            SvTYPE(SvRV(*vals_svp)) != SVt_PVAV) return 0;
        av = (AV *)SvRV(*vals_svp);
        top = av_len(av);
        if (top < 0 || top >= DR_MAX_CONTAINER) return 0;
        out->members = (dr_canon_t *)calloc((size_t)(top + 1), sizeof(dr_canon_t));
        if (!out->members) return 0;
        out->n_members = (size_t)(top + 1);
        for (i = 0; i <= top; i++) {
            SV **c = av_fetch(av, i, 0);
            if (!c || !dr_compile_canon(aTHX_ *c, &out->members[i])) {
                out->op = DR_OP_FALLBACK;
                return 1;
            }
        }
        out->op = (op_len == 13) ? DR_OP_MEMBERSHIP_IN : DR_OP_MEMBERSHIP_NOT_IN;
        return 1;
    }
    if (op_len == 14 && memcmp(op, "collection.sum", 14) == 0) {
        SV **p_svp = hv_fetchs(hv, "path", 0);
        SV **s;
        if (!p_svp || !dr_compile_path(aTHX_ *p_svp, &out->path)) return 0;
        out->op = DR_OP_COLL_SUM;
        if ((s = hv_fetchs(hv, "exact", 0)) != NULL) {
            if (dr_sv_to_dec(aTHX_ *s, 34, &out->dec_exact) != 1) { out->op = DR_OP_FALLBACK; return 1; }
            out->has_exact = 1;
        }
        if ((s = hv_fetchs(hv, "min", 0)) != NULL) {
            if (dr_sv_to_dec(aTHX_ *s, 34, &out->dec_a) != 1) { out->op = DR_OP_FALLBACK; return 1; }
            out->has_min = 1;
        }
        if ((s = hv_fetchs(hv, "max", 0)) != NULL) {
            if (dr_sv_to_dec(aTHX_ *s, 34, &out->dec_b) != 1) { out->op = DR_OP_FALLBACK; return 1; }
            out->has_max = 1;
        }
        return 1;
    }
    if (op_len == 20 && memcmp(op, "collection.unique_by", 20) == 0) {
        SV **ps_svp = hv_fetchs(hv, "paths", 0);
        AV *av;
        SSize_t top, i;
        if (!ps_svp || !*ps_svp || SvMAGICAL(*ps_svp) || !SvROK(*ps_svp) ||
            SvOBJECT(SvRV(*ps_svp)) || has_unsafe_container_magic(aTHX_ SvRV(*ps_svp)) ||
            SvTYPE(SvRV(*ps_svp)) != SVt_PVAV) return 0;
        av = (AV *)SvRV(*ps_svp);
        top = av_len(av);
        if (top < 0 || top >= DR_MAX_CONTAINER) return 0;
        out->unique_paths = (dr_path_t *)calloc((size_t)(top + 1), sizeof(dr_path_t));
        if (!out->unique_paths) return 0;
        out->n_unique_paths = (size_t)(top + 1);
        for (i = 0; i <= top; i++) {
            SV **c = av_fetch(av, i, 0);
            if (!c || !dr_compile_path(aTHX_ *c, &out->unique_paths[i])) return 0;
        }
        out->op = DR_OP_COLL_UNIQUE_BY;
        return 1;
    }
    if (op_len == 18 && memcmp(op, "value.compare_path", 18) == 0) {
        SV **p_svp = hv_fetchs(hv, "path", 0);
        SV **c_svp = hv_fetchs(hv, "comparison", 0);
        const char *cs;
        STRLEN cl;
        if (!p_svp || !c_svp || !*c_svp || !SvPOK(*c_svp)) return 0;
        if (!dr_compile_path(aTHX_ *p_svp, &out->path)) return 0;
        cs = SvPVX_const(*c_svp);
        cl = SvCUR(*c_svp);
        if (cl == 2 && memcmp(cs, "eq", 2) == 0) out->subop = DR_CMP_EQ;
        else if (cl == 3 && memcmp(cs, "neq", 3) == 0) out->subop = DR_CMP_NEQ;
        else if (cl == 2 && memcmp(cs, "gt", 2) == 0) out->subop = DR_CMP_GT;
        else if (cl == 3 && memcmp(cs, "gte", 3) == 0) out->subop = DR_CMP_GTE;
        else if (cl == 2 && memcmp(cs, "lt", 2) == 0) out->subop = DR_CMP_LT;
        else if (cl == 3 && memcmp(cs, "lte", 3) == 0) out->subop = DR_CMP_LTE;
        else return 0;
        out->op = DR_OP_COMPARE_PATH;
        return 1;
    }

    out->op = DR_OP_FALLBACK;
    return 1;
}

static int dr_parse_stage_str(const char *s, STRLEN len) {
    if (len == 5 && memcmp(s, "input", 5) == 0) return DR_STAGE_INPUT;
    if (len == 12 && memcmp(s, "action_input", 12) == 0) return DR_STAGE_ACTION_INPUT;
    if (len == 9 && memcmp(s, "candidate", 9) == 0) return DR_STAGE_CANDIDATE;
    if (len == 11 && memcmp(s, "transaction", 11) == 0) return DR_STAGE_TRANSACTION;
    if (len == 8 && memcmp(s, "evidence", 8) == 0) return DR_STAGE_EVIDENCE;
    return -1;
}

static int dr_parse_opbit_str(const char *s, STRLEN len) {
    if (len == 6 && memcmp(s, "insert", 6) == 0) return DR_OPBIT_INSERT;
    if (len == 6 && memcmp(s, "update", 6) == 0) return DR_OPBIT_UPDATE;
    if (len == 6 && memcmp(s, "delete", 6) == 0) return DR_OPBIT_DELETE;
    if (len == 6 && memcmp(s, "upsert", 6) == 0) return DR_OPBIT_UPSERT;
    return -1;
}

static inline int dr_opbit_to_idx(int op_bit) {
    switch (op_bit) {
        case 0:               return 0;
        case DR_OPBIT_INSERT: return 1;
        case DR_OPBIT_UPDATE: return 2;
        case DR_OPBIT_DELETE: return 3;
        case DR_OPBIT_UPSERT: return 4;
        default:              return 0;
    }
}

static int dr_fill_bucket(
    const dr_pack_t *pack,
    dr_bucket_t *bk,
    int scope_id,
    int op_bit,
    const char *act_s,
    size_t act_len
) {
    size_t i, nb = 0, nn = 0;
    int eff_op = op_bit;
    size_t n_locs = (size_t)pack->max_loc_id + 1;
    uint8_t *seen_loc = NULL;

    if (scope_id != DR_STAGE_ACTION_INPUT && op_bit == DR_OPBIT_UPSERT) {
        eff_op |= DR_OPBIT_INSERT | DR_OPBIT_UPDATE;
    }
    for (i = 0; i < pack->n_bindings; i++) {
        const dr_binding_t *b = &pack->bindings[i];
        if (b->scope_id != scope_id) continue;
        if (scope_id == DR_STAGE_ACTION_INPUT) {
            if (b->action.len != act_len || (act_len > 0 && memcmp(b->action.str, act_s, act_len) != 0))
                continue;
        }
        if (b->op_mask != 0 && (b->op_mask & eff_op) == 0) continue;
        nb++;
    }
    if (nb == 0) return 1;
    bk->binding_idxs = (size_t *)malloc(nb * sizeof(size_t));
    if (!bk->binding_idxs) return 0;
    seen_loc = (uint8_t *)calloc(n_locs > 0 ? n_locs : 1, 1);
    if (!seen_loc) return 0;
    nb = 0;
    for (i = 0; i < pack->n_bindings; i++) {
        const dr_binding_t *b = &pack->bindings[i];
        if (b->scope_id != scope_id) continue;
        if (scope_id == DR_STAGE_ACTION_INPUT) {
            if (b->action.len != act_len || (act_len > 0 && memcmp(b->action.str, act_s, act_len) != 0))
                continue;
        }
        if (b->op_mask != 0 && (b->op_mask & eff_op) == 0) continue;
        bk->binding_idxs[nb++] = i;
        if (b->n_norm_steps > 0 && !seen_loc[b->loc_id]) {
            seen_loc[b->loc_id] = 1;
            nn++;
        }
    }
    bk->n_bindings = nb;
    if (nn > 0) {
        bk->norm_idxs = (size_t *)malloc(nn * sizeof(size_t));
        if (!bk->norm_idxs) { free(seen_loc); return 0; }
        memset(seen_loc, 0, n_locs > 0 ? n_locs : 1);
        nn = 0;
        for (i = 0; i < nb; i++) {
            const dr_binding_t *b = &pack->bindings[bk->binding_idxs[i]];
            if (b->n_norm_steps > 0 && !seen_loc[b->loc_id]) {
                seen_loc[b->loc_id] = 1;
                bk->norm_idxs[nn++] = bk->binding_idxs[i];
            }
        }
        bk->n_norms = nn;
        bk->any_normalizer = 1;
    }
    free(seen_loc);
    return 1;
}

static int dr_node_has_fallback(const dr_node_t *n) {
    size_t i;
    if (!n) return 0;
    if (n->op == DR_OP_FALLBACK || n->op == DR_OP_TEXT_NONBLANK ||
        n->op == DR_OP_COMPARE_PATH || n->op == DR_OP_VALUE_EQ || n->op == DR_OP_VALUE_NEQ ||
        n->op == DR_OP_MEMBERSHIP_IN || n->op == DR_OP_MEMBERSHIP_NOT_IN)
        return 1;
    for (i = 0; i < n->n_children; i++) {
        if (dr_node_has_fallback(&n->children[i])) return 1;
    }
    return 0;
}

static int dr_compile_pack_xs(pTHX_ SV *self_sv) {
    HV *self_hv;
    SV **ids_svp, **binds_svp, **defs_svp, **norms_svp;
    AV *ids_av;
    HV *binds_hv, *defs_hv, *norms_hv;
    SSize_t n_binds, i;
    dr_pack_t *pack = NULL;
    HV *loc_map = NULL;
    int next_loc = 0;

    if (!self_sv || SvMAGICAL(self_sv) || !SvROK(self_sv) ||
        has_unsafe_container_magic(aTHX_ SvRV(self_sv)) || SvTYPE(SvRV(self_sv)) != SVt_PVHV) return 0;
    self_hv = (HV *)SvRV(self_sv);

    ids_svp = hv_fetchs(self_hv, "sorted_binding_ids", 0);
    binds_svp = hv_fetchs(self_hv, "bindings", 0);
    defs_svp = hv_fetchs(self_hv, "definitions", 0);
    norms_svp = hv_fetchs(self_hv, "normalizers", 0);
    if (!ids_svp || !binds_svp || !defs_svp || !norms_svp) return 0;
    if (!*ids_svp || SvMAGICAL(*ids_svp) || !SvROK(*ids_svp) || has_unsafe_container_magic(aTHX_ SvRV(*ids_svp)) || SvTYPE(SvRV(*ids_svp)) != SVt_PVAV) return 0;
    if (!*binds_svp || SvMAGICAL(*binds_svp) || !SvROK(*binds_svp) || has_unsafe_container_magic(aTHX_ SvRV(*binds_svp)) || SvTYPE(SvRV(*binds_svp)) != SVt_PVHV) return 0;
    if (!*defs_svp || SvMAGICAL(*defs_svp) || !SvROK(*defs_svp) || has_unsafe_container_magic(aTHX_ SvRV(*defs_svp)) || SvTYPE(SvRV(*defs_svp)) != SVt_PVHV) return 0;
    if (!*norms_svp || SvMAGICAL(*norms_svp) || !SvROK(*norms_svp) || has_unsafe_container_magic(aTHX_ SvRV(*norms_svp)) || SvTYPE(SvRV(*norms_svp)) != SVt_PVHV) return 0;

    ids_av = (AV *)SvRV(*ids_svp);
    binds_hv = (HV *)SvRV(*binds_svp);
    defs_hv = (HV *)SvRV(*defs_svp);
    norms_hv = (HV *)SvRV(*norms_svp);

    n_binds = av_len(ids_av) + 1;
    pack = (dr_pack_t *)calloc(1, sizeof(dr_pack_t));
    if (!pack) return 0;
    if (n_binds > 0) {
        pack->bindings = (dr_binding_t *)calloc((size_t)n_binds, sizeof(dr_binding_t));
        if (!pack->bindings) { free(pack); return 0; }
    }
    pack->n_bindings = (size_t)n_binds;
    pack->max_loc_id = 0;

    loc_map = newHV();

    for (i = 0; i < n_binds; i++) {
        dr_binding_t *b = &pack->bindings[i];
        SV **id_svp = av_fetch(ids_av, i, 0);
        HE *b_he;
        HV *bhv, *subj_hv, *rule_hv, *def_hv;
        SV **subj_svp, **scope_svp, **path_svp, **act_svp, **ops_svp, **enf_svp;
        SV **skey_svp, **npn_svp, **rule_svp, **rid_svp, **rver_svp;
        SV **norm_svp, **cond_svp, **test_svp, **msg_svp;
        HE *d_he;

        if (!id_svp || !*id_svp || !dr_copy_sv_str(aTHX_ *id_svp, &b->binding_id)) goto fail;
        b_he = hv_fetch_ent(binds_hv, *id_svp, 0, 0);
        if (!b_he || !HeVAL(b_he) || !SvROK(HeVAL(b_he)) || SvTYPE(SvRV(HeVAL(b_he))) != SVt_PVHV) goto fail;
        bhv = (HV *)SvRV(HeVAL(b_he));

        subj_svp = hv_fetchs(bhv, "subject", 0);
        if (!subj_svp || !*subj_svp || !SvROK(*subj_svp) || SvTYPE(SvRV(*subj_svp)) != SVt_PVHV) goto fail;
        subj_hv = (HV *)SvRV(*subj_svp);

        scope_svp = hv_fetchs(subj_hv, "scope", 0);
        if (!scope_svp || !*scope_svp || !SvPOK(*scope_svp)) goto fail;
        b->scope_id = dr_parse_stage_str(SvPVX_const(*scope_svp), SvCUR(*scope_svp));
        if (b->scope_id < 0) goto fail;

        path_svp = hv_fetchs(subj_hv, "path", 0);
        if (!path_svp || !dr_compile_path(aTHX_ *path_svp, &b->path)) goto fail;

        if (b->scope_id == DR_STAGE_ACTION_INPUT) {
            act_svp = hv_fetchs(subj_hv, "action", 0);
            if (!act_svp || !*act_svp || !dr_copy_sv_utf8(aTHX_ *act_svp, &b->action, NULL)) goto fail;
        }

        ops_svp = hv_fetchs(bhv, "operations", 0);
        b->op_mask = 0;
        if (ops_svp && *ops_svp && SvROK(*ops_svp) && SvTYPE(SvRV(*ops_svp)) == SVt_PVAV) {
            AV *oav = (AV *)SvRV(*ops_svp);
            SSize_t otop = av_len(oav), oi;
            for (oi = 0; oi <= otop; oi++) {
                SV **os = av_fetch(oav, oi, 0);
                int bit;
                if (!os || !*os || !SvPOK(*os)) goto fail;
                bit = dr_parse_opbit_str(SvPVX_const(*os), SvCUR(*os));
                if (bit < 0) goto fail;
                b->op_mask |= bit;
            }
        }

        enf_svp = hv_fetchs(bhv, "enforcement", 0);
        b->required = (!enf_svp || !*enf_svp || !SvPOK(*enf_svp) ||
                       (SvCUR(*enf_svp) == 8 && memcmp(SvPVX_const(*enf_svp), "required", 8) == 0)) ? 1 : 0;

        npn_svp = hv_fetchs(bhv, "needs_post_norm_preflight", 0);
        b->needs_post_norm = (npn_svp && *npn_svp && SvTRUE(*npn_svp)) ? 1 : 0;

        /* Location id keyed by subject_key */
        skey_svp = hv_fetchs(bhv, "subject_key", 0);
        if (!skey_svp || !*skey_svp || !SvPOK(*skey_svp)) goto fail;
        {
            HE *lhe = hv_fetch_ent(loc_map, *skey_svp, 0, 0);
            if (lhe && HeVAL(lhe)) {
                b->loc_id = (int)SvIV(HeVAL(lhe));
            } else {
                b->loc_id = next_loc++;
                (void)hv_store_ent(loc_map, *skey_svp, newSViv(b->loc_id), 0);
            }
            if (b->loc_id > pack->max_loc_id) pack->max_loc_id = b->loc_id;
        }

        /* Rule reference & definition */
        rule_svp = hv_fetchs(bhv, "rule", 0);
        if (!rule_svp || !*rule_svp || !SvROK(*rule_svp) || SvTYPE(SvRV(*rule_svp)) != SVt_PVHV) goto fail;
        rule_hv = (HV *)SvRV(*rule_svp);
        rid_svp = hv_fetchs(rule_hv, "id", 0);
        rver_svp = hv_fetchs(rule_hv, "version", 0);
        if (!rid_svp || !*rid_svp || !rver_svp || !*rver_svp) goto fail;
        if (!dr_copy_sv_str(aTHX_ *rid_svp, &b->rule_id)) goto fail;
        if (SvIOK(*rver_svp) && !SvPOK(*rver_svp) && !SvIsUV(*rver_svp)) {
            b->rule_ver_is_iv = 1;
            b->rule_ver_iv = SvIVX(*rver_svp);
        } else {
            b->rule_ver_is_iv = 0;
            if (!dr_copy_sv_str(aTHX_ *rver_svp, &b->rule_ver_str)) goto fail;
        }

        d_he = hv_fetch_ent(defs_hv, *rid_svp, 0, 0);
        if (!d_he || !HeVAL(d_he) || !SvROK(HeVAL(d_he)) || SvTYPE(SvRV(HeVAL(d_he))) != SVt_PVHV) goto fail;
        def_hv = (HV *)SvRV(HeVAL(d_he));

        msg_svp = hv_fetchs(def_hv, "message", 0);
        if (msg_svp && *msg_svp && SvROK(*msg_svp) && SvTYPE(SvRV(*msg_svp)) == SVt_PVHV) {
            HV *mhv = (HV *)SvRV(*msg_svp);
            SV **md = hv_fetchs(mhv, "default", 0);
            SV **mk = hv_fetchs(mhv, "key", 0);
            if (md && *md && SvOK(*md)) {
                if (!dr_copy_sv_str(aTHX_ *md, &b->msg_default)) goto fail;
                b->has_msg_default = 1;
            }
            if (mk && *mk && SvOK(*mk)) {
                if (!dr_copy_sv_str(aTHX_ *mk, &b->msg_key)) goto fail;
                b->has_msg_key = 1;
            }
        }

        test_svp = hv_fetchs(def_hv, "test", 0);
        if (!test_svp) goto fail;
        b->rule_node = (dr_node_t *)calloc(1, sizeof(dr_node_t));
        if (!b->rule_node || !dr_compile_node(aTHX_ *test_svp, b->rule_node, 0)) goto fail;

        cond_svp = hv_fetchs(bhv, "condition", 0);
        if (cond_svp && *cond_svp && SvOK(*cond_svp)) {
            b->cond_node = (dr_node_t *)calloc(1, sizeof(dr_node_t));
            if (!b->cond_node || !dr_compile_node(aTHX_ *cond_svp, b->cond_node, 0)) goto fail;
        }
        b->has_fallback = dr_node_has_fallback(b->rule_node) || dr_node_has_fallback(b->cond_node);

        /* Normalizer pipeline */
        norm_svp = hv_fetchs(bhv, "normalizer", 0);
        if (norm_svp && *norm_svp && SvROK(*norm_svp) && SvTYPE(SvRV(*norm_svp)) == SVt_PVHV) {
            HV *nhv = (HV *)SvRV(*norm_svp);
            SV **nid_svp = hv_fetchs(nhv, "id", 0);
            HE *n_he;
            HV *ndef_hv;
            SV **steps_svp;
            AV *sav;
            SSize_t stop, si;
            if (!nid_svp || !*nid_svp) goto fail;
            n_he = hv_fetch_ent(norms_hv, *nid_svp, 0, 0);
            if (!n_he || !HeVAL(n_he) || !SvROK(HeVAL(n_he)) || SvTYPE(SvRV(HeVAL(n_he))) != SVt_PVHV) goto fail;
            ndef_hv = (HV *)SvRV(HeVAL(n_he));
            steps_svp = hv_fetchs(ndef_hv, "steps", 0);
            if (!steps_svp || !*steps_svp || !SvROK(*steps_svp) || SvTYPE(SvRV(*steps_svp)) != SVt_PVAV) goto fail;
            sav = (AV *)SvRV(*steps_svp);
            stop = av_len(sav);
            if (stop >= 0) {
                b->norm_steps = (int *)malloc((size_t)(stop + 1) * sizeof(int));
                if (!b->norm_steps) goto fail;
                b->n_norm_steps = (size_t)(stop + 1);
                for (si = 0; si <= stop; si++) {
                    SV **st_svp = av_fetch(sav, si, 0);
                    HV *shv;
                    SV **sop_svp;
                    const char *sop;
                    STRLEN sopl;
                    if (!st_svp || !*st_svp || !SvROK(*st_svp) || SvTYPE(SvRV(*st_svp)) != SVt_PVHV) goto fail;
                    shv = (HV *)SvRV(*st_svp);
                    sop_svp = hv_fetchs(shv, "op", 0);
                    if (!sop_svp || !*sop_svp || !SvPOK(*sop_svp)) goto fail;
                    sop = SvPVX_const(*sop_svp);
                    sopl = SvCUR(*sop_svp);
                    if (sopl == 9 && memcmp(sop, "text.trim", 9) == 0) b->norm_steps[si] = DR_NORM_TRIM;
                    else if (sopl == 14 && memcmp(sop, "text.uppercase", 14) == 0) b->norm_steps[si] = DR_NORM_UPPER;
                    else if (sopl == 14 && memcmp(sop, "text.lowercase", 14) == 0) b->norm_steps[si] = DR_NORM_LOWER;
                    else if (sopl == 17 && memcmp(sop, "text.line_endings", 17) == 0) b->norm_steps[si] = DR_NORM_LINE_ENDINGS;
                    else if (sopl == 18 && memcmp(sop, "text.empty_to_null", 18) == 0) b->norm_steps[si] = DR_NORM_EMPTY_TO_NULL;
                    else if (sopl == 8 && memcmp(sop, "text.nfc", 8) == 0) b->norm_steps[si] = DR_NORM_NFC;
                    else goto fail;
                }
            }
        }
    }

    SvREFCNT_dec((SV *)loc_map);
    loc_map = NULL;

    /* Pre-bucket bindings by (scope_id, op_idx) and by action name for O(1) dispatch */
    {
        static const int OP_BITS[5] = { 0, DR_OPBIT_INSERT, DR_OPBIT_UPDATE, DR_OPBIT_DELETE, DR_OPBIT_UPSERT };
        int s, o;
        size_t bi;
        for (s = 0; s < 5; s++) {
            if (s == DR_STAGE_ACTION_INPUT) continue;
            for (o = 0; o < 5; o++) {
                if (!dr_fill_bucket(pack, &pack->buckets[s][o], s, OP_BITS[o], NULL, 0)) goto fail;
            }
        }
        /* Collect distinct action names for DR_STAGE_ACTION_INPUT */
        for (bi = 0; bi < pack->n_bindings; bi++) {
            const dr_binding_t *b = &pack->bindings[bi];
            size_t ai;
            int found = 0;
            if (b->scope_id != DR_STAGE_ACTION_INPUT) continue;
            for (ai = 0; ai < pack->n_action_buckets; ai++) {
                if (pack->action_buckets[ai].action.len == b->action.len &&
                    (b->action.len == 0 || memcmp(pack->action_buckets[ai].action.str, b->action.str, b->action.len) == 0)) {
                    found = 1;
                    break;
                }
            }
            if (!found) {
                dr_action_bucket_t *nb = (dr_action_bucket_t *)realloc(
                    pack->action_buckets, (pack->n_action_buckets + 1) * sizeof(dr_action_bucket_t));
                if (!nb) goto fail;
                pack->action_buckets = nb;
                memset(&pack->action_buckets[pack->n_action_buckets], 0, sizeof(dr_action_bucket_t));
                pack->action_buckets[pack->n_action_buckets].action.str = (char *)malloc(b->action.len + 1);
                if (!pack->action_buckets[pack->n_action_buckets].action.str) goto fail;
                if (b->action.len > 0) memcpy(pack->action_buckets[pack->n_action_buckets].action.str, b->action.str, b->action.len);
                pack->action_buckets[pack->n_action_buckets].action.str[b->action.len] = '\0';
                pack->action_buckets[pack->n_action_buckets].action.len = b->action.len;
                pack->action_buckets[pack->n_action_buckets].action.is_utf8 = b->action.is_utf8;
                pack->n_action_buckets++;
            }
        }
        for (bi = 0; bi < pack->n_action_buckets; bi++) {
            dr_action_bucket_t *ab = &pack->action_buckets[bi];
            for (o = 0; o < 5; o++) {
                if (!dr_fill_bucket(pack, &ab->op_buckets[o], DR_STAGE_ACTION_INPUT, OP_BITS[o],
                        ab->action.str, ab->action.len)) goto fail;
            }
        }
    }

    /* Attach pack to self_hv via PERL_MAGIC_ext (replace any prior magic) */
    {
        MAGIC *old_mg = mg_findext((SV *)self_hv, PERL_MAGIC_ext, &dr_pack_vtbl);
        if (old_mg) {
            if (old_mg->mg_ptr) dr_free_pack((dr_pack_t *)old_mg->mg_ptr);
            old_mg->mg_ptr = (char *)pack;
        } else {
            sv_magicext((SV *)self_hv, NULL, PERL_MAGIC_ext, &dr_pack_vtbl, (const char *)pack, 0);
        }
    }
    return 1;

fail:
    if (loc_map) SvREFCNT_dec((SV *)loc_map);
    dr_free_pack(pack);
    {
        MAGIC *old_mg = mg_findext((SV *)self_hv, PERL_MAGIC_ext, &dr_pack_vtbl);
        if (old_mg) {
            if (old_mg->mg_ptr) {
                dr_free_pack((dr_pack_t *)old_mg->mg_ptr);
                old_mg->mg_ptr = NULL;
            }
        } else {
            sv_magicext((SV *)self_hv, NULL, PERL_MAGIC_ext, &dr_pack_vtbl, NULL, 0);
        }
    }
    return 0;
}

/* ---- Single-pass subject copy + admission (copy_plain_fast) ------------- */

typedef struct {
    const char *key;
    I32 klen_arg;
    U32 hash;
    SV *val;
    UV check_work;
    uint8_t check_ok;
} dr_top_entry_t;

typedef struct {
    UV nodes;
    UV bytes;
    UV max_nodes;
    UV max_depth;
    UV max_bytes;
    UV max_digits;
    HV *bool_stash;
    const void *ancestors[66];
    /* Fused dr_check_value tracking for top-level subject keys (depth == 1) */
    int track_top;
    UV cur_work;
    uint8_t cur_ok;
    size_t n_top;
    dr_top_entry_t top[32];
} dr_copy_st_t;

static SV *dr_copy_plain_sv(pTHX_ SV *src, UV depth, dr_copy_st_t *st) {
    if (depth > st->max_depth || depth > 64) return NULL;
    if (st->track_top && depth >= 1) {
        st->cur_work += 1;
        if (depth - 1 > DR_MAX_VALUE_DEPTH) st->cur_ok = 0;
    }
    if (!src || !SvOK(src)) return newSV(0);
    if (SvMAGICAL(src)) return NULL;

    if (SvROK(src)) {
        SV *rv = SvRV(src);
        int bval = 0;
        UV a;
        if (SvOBJECT(rv)) {
            int bc = dr_check_blessed_bool(aTHX_ src, &bval);
            if (bc != 1) return NULL;
            if (!uv_add_le(&st->bytes, 1, st->max_bytes)) return NULL;
            if (!st->bool_stash) st->bool_stash = gv_stashpvs("JSON::PP::Boolean", GV_ADD);
            {
                SV *bit = newSViv(bval);
                SV *ref = newRV_noinc(bit);
                sv_bless(ref, st->bool_stash);
                return ref;
            }
        }
        if (has_unsafe_container_magic(aTHX_ rv)) return NULL;
        for (a = 0; a < depth; a++) {
            if (st->ancestors[a] == (const void *)rv) return NULL;
        }
        st->ancestors[depth] = (const void *)rv;

        if (SvTYPE(rv) == SVt_PVHV) {
            HV *hv = (HV *)rv;
            I32 nkeys = HvUSEDKEYS(hv);
            HV *copy;
            HE **buckets;
            if (nkeys < 0) return NULL;
            if (!uv_add_le(&st->nodes, (UV)nkeys, st->max_nodes)) return NULL;
            if (st->track_top && depth >= 1 && nkeys > DR_MAX_CONTAINER) st->cur_ok = 0;
            copy = newHV();
            if (nkeys > 0) hv_ksplit(copy, (IV)nkeys);
            buckets = HvARRAY(hv);
            if (buckets) {
                SSize_t bmax = (SSize_t)HvMAX(hv);
                SSize_t bi;
                for (bi = 0; bi <= bmax; bi++) {
                    HE *he;
                    for (he = buckets[bi]; he != NULL; he = HeNEXT(he)) {
                        I32 klen;
                        SV *val = HeVAL(he);
                        SV *cv;
                        if (val == &PL_sv_placeholder) continue;
                        klen = HeKLEN(he);
                        if (klen == HEf_SVKEY || klen < 0) { SvREFCNT_dec((SV *)copy); return NULL; }
                        if (!uv_add_le(&st->bytes, (UV)klen, st->max_bytes)) { SvREFCNT_dec((SV *)copy); return NULL; }
                        if (st->track_top) {
                            if (depth == 0) {
                                st->cur_work = 0;
                                st->cur_ok = 1;
                            } else {
                                if (klen > DR_MAX_TEXT_BYTES ||
                                    (HeKUTF8(he) && dr_has_utf8_surrogate((const unsigned char *)HeKEY(he), (size_t)klen))) {
                                    st->cur_ok = 0;
                                }
                                st->cur_work += (UV)klen + 1;
                            }
                        }
                        cv = dr_copy_plain_sv(aTHX_ val, depth + 1, st);
                        if (!cv) { SvREFCNT_dec((SV *)copy); return NULL; }
                        if (!hv_store(copy, HeKEY(he), HeKUTF8(he) ? -klen : klen, cv, HeHASH(he))) {
                            SvREFCNT_dec(cv);
                            SvREFCNT_dec((SV *)copy);
                            return NULL;
                        }
                        if (st->track_top && depth == 0 && st->n_top < 32) {
                            dr_top_entry_t *te = &st->top[st->n_top++];
                            te->key = HeKEY(he);
                            te->klen_arg = HeKUTF8(he) ? -klen : klen;
                            te->hash = HeHASH(he);
                            te->val = cv;
                            te->check_work = st->cur_work;
                            te->check_ok = st->cur_ok;
                        }
                    }
                }
            }
            return newRV_noinc((SV *)copy);
        }
        if (SvTYPE(rv) == SVt_PVAV) {
            AV *av = (AV *)rv;
            SSize_t top = av_len(av);
            AV *copy;
            SV **arr;
            SV **dst;
            SSize_t i;
            if (top >= 0) {
                if (!uv_add_le(&st->nodes, (UV)(top + 1), st->max_nodes)) return NULL;
            }
            if (st->track_top && depth >= 1 && top + 1 > DR_MAX_CONTAINER) st->cur_ok = 0;
            copy = newAV();
            if (top >= 0) {
                av_extend(copy, top);
                arr = AvARRAY(av);
                dst = AvARRAY(copy);
                for (i = 0; i <= top; i++) {
                    SV *ce = dr_copy_plain_sv(aTHX_ arr ? arr[i] : NULL, depth + 1, st);
                    if (!ce) {
                        AvFILLp(copy) = i - 1;
                        SvREFCNT_dec((SV *)copy);
                        return NULL;
                    }
                    dst[i] = ce;
                }
                AvFILLp(copy) = top;
            }
            return newRV_noinc((SV *)copy);
        }
        return NULL;
    }

    if (is_core_bool(aTHX_ src)) return NULL;
    if (SvPOK(src)) {
        STRLEN len = SvCUR(src);
        if (!uv_add_le(&st->bytes, (UV)len, st->max_bytes)) return NULL;
        if (st->track_top && depth >= 1) {
            if (len > DR_MAX_TEXT_BYTES ||
                (SvUTF8(src) && dr_has_utf8_surrogate((const unsigned char *)SvPVX_const(src), (size_t)len))) {
                st->cur_ok = 0;
            }
            st->cur_work += (UV)len + 1;
        }
        /* Use Perl's native Copy-On-Write (COW) for plain POK-only strings:
         * zero malloc/memcpy while keeping caller and result 100% isolated. */
        if (!SvIOK(src) && !SvNOK(src)) {
            return newSVsv_nomg(src);
        }
        {
            SV *copy = newSVpvn(SvPVX_const(src), len);
            if (SvUTF8(src)) SvUTF8_on(copy);
            return copy;
        }
    }
    if (SvIOK(src)) {
        if (SvIsUV(src)) {
            UV u = SvUVX(src);
            STRLEN dlen = uv_digit_len(u);
            if (!uv_add_le(&st->bytes, (UV)dlen, st->max_bytes)) return NULL;
            if (st->track_top && depth >= 1 && st->max_digits < UV_MAX - 2 && (UV)dlen > st->max_digits + 2)
                st->cur_ok = 0;
            return newSVuv(u);
        } else {
            IV v = SvIVX(src);
            STRLEN dlen = iv_digit_len(v);
            if (!uv_add_le(&st->bytes, (UV)dlen, st->max_bytes)) return NULL;
            if (st->track_top && depth >= 1 && st->max_digits < UV_MAX - 2 && (UV)dlen > st->max_digits + 2)
                st->cur_ok = 0;
            return newSViv(v);
        }
    }
    /* Bare NV float or other -> fallback */
    return NULL;
}

/* ---- Runtime evaluation helpers ----------------------------------------- */

typedef struct {
    UV max_digits;
    UV work_limit;
    UV work;
} dr_eval_ctx_t;

static inline int dr_spend(dr_eval_ctx_t *ctx, UV units) {
    if (units > ctx->work_limit || ctx->work > ctx->work_limit - units) {
        ctx->work = ctx->work_limit;
        return 0;
    }
    ctx->work += units;
    return 1;
}

static inline int dr_at_path(pTHX_ HV *root_hv, const dr_path_t *path, SV **out_val) {
    HV *cur_hv = root_hv;
    size_t i;
    if (path->len == 1) {
        const dr_seg_t *seg = &path->segs[0];
        SV **svp = (SV **)hv_common_key_len(cur_hv, seg->key, seg->klen_arg, HV_FETCH_JUST_SV, NULL, seg->hash);
        if (!svp) return 0;
        *out_val = *svp;
        return 1;
    }
    for (i = 0; i < path->len; i++) {
        const dr_seg_t *seg = &path->segs[i];
        SV **svp = (SV **)hv_common_key_len(cur_hv, seg->key, seg->klen_arg, HV_FETCH_JUST_SV, NULL, seg->hash);
        if (!svp) return 0;
        if (i + 1 < path->len) {
            SV *nxt = *svp;
            if (!nxt || !SvROK(nxt) || SvOBJECT(SvRV(nxt)) || SvTYPE(SvRV(nxt)) != SVt_PVHV)
                return 0;
            cur_hv = (HV *)SvRV(nxt);
        } else {
            *out_val = *svp;
            return 1;
        }
    }
    return 0;
}

static inline int dr_set_path(pTHX_ HV *root_hv, const dr_path_t *path, SV *new_val) {
    HV *cur_hv = root_hv;
    size_t i;
    for (i = 0; i + 1 < path->len; i++) {
        const dr_seg_t *seg = &path->segs[i];
        SV **svp = (SV **)hv_common_key_len(cur_hv, seg->key, seg->klen_arg, HV_FETCH_JUST_SV, NULL, seg->hash);
        if (!svp || !*svp || !SvROK(*svp) || SvTYPE(SvRV(*svp)) != SVt_PVHV) {
            SvREFCNT_dec(new_val);
            return 0;
        }
        cur_hv = (HV *)SvRV(*svp);
    }
    {
        const dr_seg_t *last = &path->segs[path->len - 1];
        if (!hv_store(cur_hv, last->key, last->klen_arg, new_val, last->hash)) {
            SvREFCNT_dec(new_val);
            return 0;
        }
    }
    return 1;
}

static int dr_check_text_sv(pTHX_ SV *sv, dr_eval_ctx_t *ctx) {
    STRLEN len = SvCUR(sv);
    PERL_UNUSED_CONTEXT;
    if (len > DR_MAX_TEXT_BYTES) return 0;
    if (SvUTF8(sv) && dr_has_utf8_surrogate((const unsigned char *)SvPVX_const(sv), (size_t)len))
        return 0;
    return dr_spend(ctx, (UV)len + 1);
}

/* Mirrors Selecto::RuleTest::check_value */
static int dr_check_value(pTHX_ SV *sv, int depth, dr_eval_ctx_t *ctx) {
    if (!dr_spend(ctx, 1)) return 0;
    if (depth > DR_MAX_VALUE_DEPTH) return 0;
    if (!sv || !SvOK(sv)) return 1;
    if (SvROK(sv)) {
        SV *rv = SvRV(sv);
        if (SvOBJECT(rv)) {
            int bv = 0;
            return dr_check_blessed_bool(aTHX_ sv, &bv) == 1;
        }
        if (SvTYPE(rv) == SVt_PVAV) {
            AV *av = (AV *)rv;
            SSize_t top = av_len(av), i;
            SV **arr;
            if (top + 1 > DR_MAX_CONTAINER) return 0;
            arr = AvARRAY(av);
            for (i = 0; i <= top; i++) {
                if (!dr_check_value(aTHX_ arr ? arr[i] : NULL, depth + 1, ctx)) return 0;
            }
            return 1;
        }
        if (SvTYPE(rv) == SVt_PVHV) {
            HV *hv = (HV *)rv;
            HE **buckets;
            if (HvUSEDKEYS(hv) > DR_MAX_CONTAINER) return 0;
            buckets = HvARRAY(hv);
            if (buckets) {
                SSize_t bmax = (SSize_t)HvMAX(hv);
                SSize_t bi;
                for (bi = 0; bi <= bmax; bi++) {
                    HE *he;
                    for (he = buckets[bi]; he != NULL; he = HeNEXT(he)) {
                        SV *val = HeVAL(he);
                        I32 klen;
                        if (val == &PL_sv_placeholder) continue;
                        klen = HeKLEN(he);
                        if (klen == HEf_SVKEY || klen > DR_MAX_TEXT_BYTES) return 0;
                        if (HeKUTF8(he) && dr_has_utf8_surrogate((const unsigned char *)HeKEY(he), (size_t)klen))
                            return 0;
                        if (!dr_spend(ctx, (UV)klen + 1)) return 0;
                        if (!dr_check_value(aTHX_ val, depth + 1, ctx)) return 0;
                    }
                }
            }
            return 1;
        }
        return 0;
    }
    if (SvPOK(sv)) {
        return dr_check_text_sv(aTHX_ sv, ctx);
    }
    if (SvIOK(sv)) {
        STRLEN dlen = SvIsUV(sv) ? uv_digit_len(SvUVX(sv)) : iv_digit_len(SvIVX(sv));
        if (ctx->max_digits >= UV_MAX - 2) return 1;
        return (UV)dlen <= ctx->max_digits + 2;
    }
    return 0;
}

static int dr_check_num_preflight(pTHX_ SV *val, int present, UV max_digits) {
    PERL_UNUSED_CONTEXT;
    if (!present || !val || !SvOK(val) || SvROK(val)) return 1;
    if (SvPOK(val)) {
        STRLEN len = SvCUR(val);
        const char *s = SvPVX_const(val);
        STRLEN i;
        UV digits = 0;
        if (max_digits < UV_MAX - 2 && (UV)len > max_digits + 2) return 0;
        if ((UV)len > max_digits) {
            for (i = 0; i < len; i++) {
                if (s[i] >= '0' && s[i] <= '9') digits++;
            }
            if (digits > max_digits) return 0;
        }
        return 1;
    }
    if (SvIOK(val)) {
        STRLEN d = SvIsUV(val) ? uv_digit_len(SvUVX(val)) : iv_digit_len(SvIVX(val));
        if (!SvIsUV(val) && SvIVX(val) < 0) d--;
        return (UV)d <= max_digits;
    }
    return 0;
}

static int dr_numeric_order_candidate(pTHX_ SV *sv, UV max_digits) {
    dr_dec_t dummy;
    PERL_UNUSED_CONTEXT;
    if (!sv || !SvOK(sv) || SvROK(sv)) return 0;
    if (SvIOK(sv) && !SvPOK(sv)) return 1;
    if (SvPOK(sv)) {
        int r = dr_parse_dec_str(SvPVX_const(sv), (size_t)SvCUR(sv), max_digits, &dummy);
        return r != 0; /* 1 or -1 (exceeds digits) both enter numeric order */
    }
    return 0;
}

/* Mirrors Selecto::RuleTest::preflight */
static int dr_preflight_node(pTHX_ const dr_node_t *node, SV *val, int present, HV *root_hv, dr_eval_ctx_t *ctx) {
    size_t i;
    if (!dr_spend(ctx, 1)) return 0;
    switch (node->op) {
        case DR_OP_FALLBACK:
            return 0;
        case DR_OP_PATH_TEST: {
            SV *rel = NULL;
            int found = dr_at_path(aTHX_ root_hv, &node->path, &rel);
            if (!dr_check_value(aTHX_ found ? rel : NULL, 0, ctx)) return 0;
            return dr_preflight_node(aTHX_ &node->children[0], rel, found, root_hv, ctx);
        }
        case DR_OP_NUM_GT:
        case DR_OP_NUM_GTE:
        case DR_OP_NUM_LT:
        case DR_OP_NUM_LTE:
        case DR_OP_NUM_RANGE:
        case DR_OP_NUM_INTEGER:
        case DR_OP_NUM_MULTIPLE_OF:
            return dr_check_num_preflight(aTHX_ val, present, ctx->max_digits);
        case DR_OP_COLL_SUM: {
            if (present && val && SvROK(val) && !SvOBJECT(SvRV(val)) && SvTYPE(SvRV(val)) == SVt_PVAV) {
                AV *av = (AV *)SvRV(val);
                SSize_t top = av_len(av), k;
                SV **arr = AvARRAY(av);
                for (k = 0; k <= top; k++) {
                    SV *elem = arr ? arr[k] : NULL;
                    SV *part = NULL;
                    int found = 0;
                    if (!dr_spend(ctx, 2)) return 0;
                    if (elem && SvROK(elem) && !SvOBJECT(SvRV(elem)) && SvTYPE(SvRV(elem)) == SVt_PVHV) {
                        found = dr_at_path(aTHX_ (HV *)SvRV(elem), &node->path, &part);
                    }
                    if (!dr_check_num_preflight(aTHX_ part, found, ctx->max_digits)) return 0;
                }
            }
            return 1;
        }
        case DR_OP_COMPARE_PATH: {
            SV *rel = NULL;
            int found = dr_at_path(aTHX_ root_hv, &node->path, &rel);
            if (!dr_check_value(aTHX_ found ? rel : NULL, 0, ctx)) return 0;
            if (node->subop != DR_CMP_EQ && node->subop != DR_CMP_NEQ) {
                if (present && found &&
                    dr_numeric_order_candidate(aTHX_ val, ctx->max_digits) &&
                    dr_numeric_order_candidate(aTHX_ rel, ctx->max_digits)) {
                    if (!dr_check_num_preflight(aTHX_ val, present, ctx->max_digits)) return 0;
                    if (!dr_check_num_preflight(aTHX_ rel, found, ctx->max_digits)) return 0;
                }
            }
            return 1;
        }
        case DR_OP_ALL:
        case DR_OP_ANY:
        case DR_OP_NOT:
            for (i = 0; i < node->n_children; i++) {
                if (!dr_preflight_node(aTHX_ &node->children[i], val, present, root_hv, ctx)) return 0;
            }
            return 1;
        default:
            return 1;
    }
}

/* Apply normalizer pipeline to copied SV.
 * Returns: 0 = OK (*out_val = new SV if *changed), 1 = normalization_error, 2 = fallback
 */
static int dr_apply_normalizer(
    pTHX_
    SV *val,
    const int *steps,
    size_t nsteps,
    dr_eval_ctx_t *ctx,
    SV **out_val,
    int *changed
) {
    char buf[DR_MAX_TEXT_BYTES + 2];
    size_t len;
    int is_utf8;
    int mutated = 0;
    size_t i;

    *changed = 0;
    *out_val = NULL;
    if (!val || !SvOK(val)) return 0;
    if (SvROK(val) || !SvPOK(val)) return 1; /* normalization_error (not text) */

    len = (size_t)SvCUR(val);
    is_utf8 = SvUTF8(val) ? 1 : 0;
    if (len > DR_MAX_TEXT_BYTES) return 2;
    if (is_utf8 && dr_has_utf8_surrogate((const unsigned char *)SvPVX_const(val), len)) return 2;
    if (len > 0) memcpy(buf, SvPVX_const(val), len);

    for (i = 0; i < nsteps; i++) {
        int op = steps[i];
        if (!dr_spend(ctx, (UV)len + 1)) return 2;
        if (op == DR_NORM_TRIM) {
            size_t lo = 0, hi = len;
            while (lo < hi && (buf[lo] == ' ' || buf[lo] == '\t' || buf[lo] == '\r' ||
                               buf[lo] == '\n' || buf[lo] == '\f' || buf[lo] == '\v')) lo++;
            while (hi > lo && (buf[hi - 1] == ' ' || buf[hi - 1] == '\t' || buf[hi - 1] == '\r' ||
                               buf[hi - 1] == '\n' || buf[hi - 1] == '\f' || buf[hi - 1] == '\v')) hi--;
            if (lo > 0 || hi < len) {
                if (lo > 0 && hi > lo) memmove(buf, buf + lo, hi - lo);
                len = hi - lo;
                mutated = 1;
            }
        } else if (op == DR_NORM_UPPER || op == DR_NORM_LOWER) {
            size_t k;
            for (k = 0; k < len; k++) {
                unsigned char c = (unsigned char)buf[k];
                if (c >= 0x80) return 1; /* non-ASCII fails ascii_v1 case normalizer */
                if (op == DR_NORM_UPPER && c >= 'a' && c <= 'z') {
                    buf[k] = (char)(c - 32);
                    mutated = 1;
                } else if (op == DR_NORM_LOWER && c >= 'A' && c <= 'Z') {
                    buf[k] = (char)(c + 32);
                    mutated = 1;
                }
            }
        } else if (op == DR_NORM_LINE_ENDINGS) {
            size_t k, w = 0;
            for (k = 0; k < len; k++) {
                if (buf[k] == '\r') {
                    if (k + 1 < len && buf[k + 1] == '\n') k++;
                    buf[w++] = '\n';
                    mutated = 1;
                } else {
                    buf[w++] = buf[k];
                }
            }
            len = w;
        } else if (op == DR_NORM_EMPTY_TO_NULL) {
            if (len == 0) {
                *out_val = newSV(0);
                *changed = 1;
                return 0;
            }
        } else if (op == DR_NORM_NFC) {
            if (is_utf8 ? !dr_is_nfc_quick_utf8((const unsigned char *)buf, len)
                        : dr_has_non_ascii((const unsigned char *)buf, len)) {
                /* Call Perl's Unicode::Normalize::NFC on this string instead
                 * of bailing out of the entire C evaluation. The module is
                 * always pre-loaded by Selecto::DataRules. */
                dSP;
                SV *in_sv, *out_sv;
                const char *nfc_pv;
                STRLEN nfc_len;
                int nfc_count;

                in_sv = sv_2mortal(newSVpvn(buf, len));
                if (is_utf8) SvUTF8_on(in_sv);

                ENTER; SAVETMPS;
                PUSHMARK(SP);
                XPUSHs(in_sv);
                PUTBACK;
                nfc_count = call_pv("Unicode::Normalize::NFC", G_SCALAR | G_EVAL);
                SPAGAIN;
                if (SvTRUE(ERRSV) || nfc_count != 1) {
                    while (nfc_count-- > 0) (void)POPs;
                    PUTBACK; FREETMPS; LEAVE;
                    return 2;
                }
                out_sv = POPs;
                PUTBACK;
                nfc_pv = SvPV(out_sv, nfc_len);
                if (nfc_len > DR_MAX_TEXT_BYTES) {
                    FREETMPS; LEAVE;
                    return 2;
                }
                if (nfc_len != len || memcmp(buf, nfc_pv, len) != 0) {
                    memcpy(buf, nfc_pv, nfc_len);
                    len = nfc_len;
                    is_utf8 = SvUTF8(out_sv) ? 1 : 0;
                    mutated = 1;
                }
                FREETMPS; LEAVE;
            }
        } else {
            return 2;
        }
    }

    if (mutated) {
        SV *ns = newSVpvn(buf, len);
        if (is_utf8) SvUTF8_on(ns);
        *out_val = ns;
        *changed = 1;
    }
    return 0;
}

#define DR_FALLBACK ((const char *)(intptr_t)-1)

static const char *dr_eval_node(
    pTHX_
    const dr_node_t *node,
    SV *val,
    int present,
    HV *root_hv,
    dr_eval_ctx_t *ctx
) {
    if (!dr_spend(ctx, 1)) return DR_FALLBACK;

    switch (node->op) {
        case DR_OP_FALLBACK:
            return DR_FALLBACK;
        case DR_OP_ALL: {
            const char *first_fail = NULL;
            size_t i;
            for (i = 0; i < node->n_children; i++) {
                const char *r = dr_eval_node(aTHX_ &node->children[i], val, present, root_hv, ctx);
                if (r == DR_FALLBACK) return DR_FALLBACK;
                if (r && !first_fail) first_fail = r;
            }
            return first_fail;
        }
        case DR_OP_ANY: {
            int any_pass = 0;
            size_t i;
            for (i = 0; i < node->n_children; i++) {
                const char *r = dr_eval_node(aTHX_ &node->children[i], val, present, root_hv, ctx);
                if (r == DR_FALLBACK) return DR_FALLBACK;
                if (!r) any_pass = 1;
            }
            return any_pass ? NULL : "no_rule_matched";
        }
        case DR_OP_NOT: {
            const char *r = dr_eval_node(aTHX_ &node->children[0], val, present, root_hv, ctx);
            if (r == DR_FALLBACK) return DR_FALLBACK;
            return r ? NULL : "negated_rule_matched";
        }
        case DR_OP_PATH_TEST: {
            SV *rel = NULL;
            int found = dr_at_path(aTHX_ root_hv, &node->path, &rel);
            return dr_eval_node(aTHX_ &node->children[0], rel, found, root_hv, ctx);
        }
        case DR_OP_PRESENCE_REQUIRED:
            return present ? NULL : "required";
        case DR_OP_PRESENCE_NON_NULL:
            return (present && val && SvOK(val)) ? NULL : "null";
        case DR_OP_PRESENCE_ABSENT:
            return present ? "forbidden" : NULL;
        default:
            break;
    }

    if (!present) return "invalid_type";

    switch (node->op) {
        case DR_OP_VALUE_EQ:
        case DR_OP_VALUE_NEQ: {
            char stack_mem[512];
            dr_strbuf_t sb;
            int eq;
            dr_sb_init(&sb, stack_mem, sizeof(stack_mem));
            if (!dr_append_canon_json(aTHX_ &sb, val, 0, ctx->max_digits)) {
                dr_sb_free(&sb);
                return DR_FALLBACK;
            }
            if (!dr_spend(ctx, (UV)sb.len + 1)) { dr_sb_free(&sb); return DR_FALLBACK; }
            eq = (sb.len == node->canon.len && (sb.len == 0 || memcmp(sb.data, node->canon.data, sb.len) == 0));
            dr_sb_free(&sb);
            if (node->op == DR_OP_VALUE_EQ) return eq ? NULL : "not_equal";
            return eq ? "equal_to_excluded" : NULL;
        }
        case DR_OP_MEMBERSHIP_IN:
        case DR_OP_MEMBERSHIP_NOT_IN: {
            char stack_mem[512];
            dr_strbuf_t sb;
            uint64_t h;
            size_t i;
            int found = 0;
            dr_sb_init(&sb, stack_mem, sizeof(stack_mem));
            if (!dr_append_canon_json(aTHX_ &sb, val, 0, ctx->max_digits)) {
                dr_sb_free(&sb);
                return DR_FALLBACK;
            }
            if (!dr_spend(ctx, (UV)node->n_members * ((UV)sb.len + 2))) {
                dr_sb_free(&sb);
                return DR_FALLBACK;
            }
            h = dr_fnv1a(sb.data, sb.len);
            for (i = 0; i < node->n_members; i++) {
                if (node->members[i].hash == h && node->members[i].len == sb.len &&
                    (sb.len == 0 || memcmp(sb.data, node->members[i].data, sb.len) == 0)) {
                    found = 1;
                    break;
                }
            }
            dr_sb_free(&sb);
            if (node->op == DR_OP_MEMBERSHIP_IN) return found ? NULL : "not_included";
            return found ? "excluded" : NULL;
        }
        case DR_OP_COMPARE_PATH: {
            SV *rel = NULL;
            int found = dr_at_path(aTHX_ root_hv, &node->path, &rel);
            if (!found) return "missing_related_value";
            if (node->subop == DR_CMP_EQ || node->subop == DR_CMP_NEQ) {
                char s1[512], s2[512];
                dr_strbuf_t b1, b2;
                int eq, ok;
                dr_sb_init(&b1, s1, sizeof(s1));
                dr_sb_init(&b2, s2, sizeof(s2));
                if (!dr_append_canon_json(aTHX_ &b1, val, 0, ctx->max_digits) ||
                    !dr_append_canon_json(aTHX_ &b2, rel, 0, ctx->max_digits)) {
                    dr_sb_free(&b1);
                    dr_sb_free(&b2);
                    return DR_FALLBACK;
                }
                if (!dr_spend(ctx, (UV)b1.len + (UV)b2.len + 2)) {
                    dr_sb_free(&b1);
                    dr_sb_free(&b2);
                    return DR_FALLBACK;
                }
                eq = (b1.len == b2.len && (b1.len == 0 || memcmp(b1.data, b2.data, b1.len) == 0));
                dr_sb_free(&b1);
                dr_sb_free(&b2);
                ok = (node->subop == DR_CMP_EQ) ? eq : !eq;
                return ok ? NULL : "related_value_comparison";
            }
            {
                dr_dec_t dl, dr;
                int kl = dr_sv_to_dec(aTHX_ val, ctx->max_digits, &dl);
                int kr = dr_sv_to_dec(aTHX_ rel, ctx->max_digits, &dr);
                int order = 0, ok = 0;
                if (kl < 0 || kr < 0) return DR_FALLBACK;
                if (kl == 1 && kr == 1) {
                    __int128 la, lb;
                    if (dr_align_dec(dl, dr, &la, &lb) < 0) return DR_FALLBACK;
                    order = (la > lb) - (la < lb);
                } else if (val && SvOK(val) && !SvROK(val) && SvPOK(val) &&
                           rel && SvOK(rel) && !SvROK(rel) && SvPOK(rel)) {
                    const unsigned char *p1 = (const unsigned char *)SvPVX_const(val);
                    size_t l1 = (size_t)SvCUR(val);
                    const unsigned char *p2 = (const unsigned char *)SvPVX_const(rel);
                    size_t l2 = (size_t)SvCUR(rel);
                    size_t m;
                    int c;
                    if ((!SvUTF8(val) && dr_has_non_ascii(p1, l1)) ||
                        (!SvUTF8(rel) && dr_has_non_ascii(p2, l2)))
                        return DR_FALLBACK;
                    if (!dr_check_text_sv(aTHX_ val, ctx) || !dr_check_text_sv(aTHX_ rel, ctx)) return DR_FALLBACK;
                    m = l1 < l2 ? l1 : l2;
                    c = m ? memcmp(p1, p2, m) : 0;
                    if (c == 0) c = (l1 > l2) - (l1 < l2);
                    order = (c > 0) - (c < 0);
                } else {
                    return "invalid_related_value_type";
                }
                if (node->subop == DR_CMP_GT) ok = order > 0;
                else if (node->subop == DR_CMP_GTE) ok = order >= 0;
                else if (node->subop == DR_CMP_LT) ok = order < 0;
                else if (node->subop == DR_CMP_LTE) ok = order <= 0;
                return ok ? NULL : "related_value_comparison";
            }
        }
        default:
            break;
    }

    if (!val || !SvOK(val)) return "invalid_type";

    switch (node->op) {
        case DR_OP_TYPE_IS: {
            int ok = 0;
            switch (node->subop) {
                case DR_TYPE_BOOLEAN: {
                    int bv = 0;
                    ok = (dr_check_blessed_bool(aTHX_ val, &bv) == 1);
                    break;
                }
                case DR_TYPE_INTEGER: {
                    /* Must be native number (IV/UV), NOT text */
                    if (SvROK(val) || SvPOK(val)) {
                        ok = 0;
                    } else {
                        dr_dec_t d;
                        int k = dr_sv_to_dec(aTHX_ val, ctx->max_digits, &d);
                        if (k < 0) return DR_FALLBACK;
                        ok = (k == 1 && d.scale == 0);
                    }
                    break;
                }
                case DR_TYPE_DECIMAL: {
                    dr_dec_t d;
                    int k = dr_sv_to_dec(aTHX_ val, ctx->max_digits, &d);
                    if (k < 0) return DR_FALLBACK;
                    ok = (k == 1);
                    break;
                }
                case DR_TYPE_TEXT:
                    ok = (!SvROK(val) && SvPOK(val));
                    break;
                case DR_TYPE_COLLECTION:
                    ok = (SvROK(val) && !SvOBJECT(SvRV(val)) && SvTYPE(SvRV(val)) == SVt_PVAV);
                    break;
                case DR_TYPE_OBJECT:
                    ok = (SvROK(val) && !SvOBJECT(SvRV(val)) && SvTYPE(SvRV(val)) == SVt_PVHV);
                    break;
                default:
                    return DR_FALLBACK;
            }
            return ok ? NULL : "invalid_type";
        }
        case DR_OP_TEXT_NONBLANK:
        case DR_OP_TEXT_LENGTH:
        case DR_OP_TEXT_PATTERN:
        case DR_OP_TEXT_PREFIX:
        case DR_OP_TEXT_SUFFIX:
        case DR_OP_TEXT_CONTAINS: {
            const unsigned char *s;
            size_t slen;
            int is_utf8;
            if (SvROK(val) || !SvPOK(val)) return "invalid_type";
            if (!dr_check_text_sv(aTHX_ val, ctx)) return DR_FALLBACK;
            s = (const unsigned char *)SvPVX_const(val);
            slen = (size_t)SvCUR(val);
            is_utf8 = SvUTF8(val) ? 1 : 0;

            if (node->op == DR_OP_TEXT_PATTERN) {
                /* Conservative pure-Perl NFA work bound */
                UV est = ((UV)node->pattern->n_nfa * 6 + 16) * ((UV)slen + 1);
                if (!dr_spend(ctx, est)) return DR_FALLBACK;
                return dr_pattern_match(node->pattern, s, slen, is_utf8) ? NULL : "pattern_mismatch";
            }
            if (node->op == DR_OP_TEXT_LENGTH) {
                int64_t clen = is_utf8 ? (int64_t)dr_utf8_char_len(s, slen) : (int64_t)slen;
                if (node->has_exact && clen != node->exact_i) return "invalid_text_length";
                if (node->has_min && clen < node->min_i) return "invalid_text_length";
                if (node->has_max && clen > node->max_i) return "invalid_text_length";
                return NULL;
            }
            if (node->op == DR_OP_TEXT_NONBLANK) {
                size_t i;
                for (i = 0; i < slen; i++) {
                    unsigned char c = s[i];
                    if (c >= 0x80) return DR_FALLBACK; /* Unicode White_Space -> fallback */
                    if (!(c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == '\v')) {
                        return NULL;
                    }
                }
                return "blank";
            }
            /* prefix / suffix / contains: bail out only if Latin-1 non-ASCII */
            if (!is_utf8 && dr_has_non_ascii(s, slen)) return DR_FALLBACK;
            if (node->op == DR_OP_TEXT_PREFIX) {
                int ok = (slen >= node->text.len &&
                          (node->text.len == 0 || memcmp(s, node->text.str, node->text.len) == 0));
                return ok ? NULL : "text_mismatch";
            }
            if (node->op == DR_OP_TEXT_SUFFIX) {
                int ok = (slen >= node->text.len &&
                          (node->text.len == 0 || memcmp(s + slen - node->text.len, node->text.str, node->text.len) == 0));
                return ok ? NULL : "text_mismatch";
            }
            /* DR_OP_TEXT_CONTAINS */
            if (node->text.len == 0) return NULL;
            if (slen < node->text.len) return "text_mismatch";
            {
                size_t i, lim = slen - node->text.len;
                char first = node->text.str[0];
                for (i = 0; i <= lim; i++) {
                    if ((char)s[i] == first && memcmp(s + i, node->text.str, node->text.len) == 0)
                        return NULL;
                }
            }
            return "text_mismatch";
        }
        case DR_OP_NUM_GT:
        case DR_OP_NUM_GTE:
        case DR_OP_NUM_LT:
        case DR_OP_NUM_LTE:
        case DR_OP_NUM_RANGE:
        case DR_OP_NUM_INTEGER:
        case DR_OP_NUM_MULTIPLE_OF: {
            dr_dec_t num;
            int k = dr_sv_to_dec(aTHX_ val, ctx->max_digits, &num);
            if (k < 0) return DR_FALLBACK;
            if (k == 0) return "invalid_type";
            if (!dr_spend(ctx, 20)) return DR_FALLBACK;
            if (node->op == DR_OP_NUM_INTEGER) {
                if (num.scale == 0) return NULL;
                if (num.scale > 34) return DR_FALLBACK;
                return (num.mantissa % DR_POW10_128[num.scale] == 0) ? NULL : "not_integer";
            }
            if (node->op == DR_OP_NUM_RANGE) {
                __int128 la, lb;
                if (dr_align_dec(num, node->dec_a, &la, &lb) < 0) return DR_FALLBACK;
                if (node->inc_min ? !(la >= lb) : !(la > lb)) return "numeric_range";
                if (dr_align_dec(num, node->dec_b, &la, &lb) < 0) return DR_FALLBACK;
                return (node->inc_max ? (la <= lb) : (la < lb)) ? NULL : "numeric_range";
            }
            {
                __int128 la, lb;
                if (dr_align_dec(num, node->dec_a, &la, &lb) < 0) return DR_FALLBACK;
                if (node->op == DR_OP_NUM_MULTIPLE_OF) {
                    if (lb == 0) return DR_FALLBACK;
                    return (la % lb == 0) ? NULL : "not_multiple";
                }
                if (node->op == DR_OP_NUM_GT) return (la > lb) ? NULL : "numeric_bound";
                if (node->op == DR_OP_NUM_GTE) return (la >= lb) ? NULL : "numeric_bound";
                if (node->op == DR_OP_NUM_LT) return (la < lb) ? NULL : "numeric_bound";
                return (la <= lb) ? NULL : "numeric_bound";
            }
        }
        case DR_OP_COLL_COUNT: {
            int64_t clen;
            if (!SvROK(val) || SvOBJECT(SvRV(val)) || SvTYPE(SvRV(val)) != SVt_PVAV) return "invalid_type";
            clen = (int64_t)(av_len((AV *)SvRV(val)) + 1);
            if (node->has_exact && clen != node->exact_i) return "invalid_collection_count";
            if (node->has_min && clen < node->min_i) return "invalid_collection_count";
            if (node->has_max && clen > node->max_i) return "invalid_collection_count";
            return NULL;
        }
        case DR_OP_COLL_SUM: {
            AV *av;
            SSize_t top, i;
            SV **arr;
            dr_dec_t total = { 0, 0 };
            __int128 max_abs = ((__int128)1 << 118);
            if (!SvROK(val) || SvOBJECT(SvRV(val)) || SvTYPE(SvRV(val)) != SVt_PVAV) return "invalid_type";
            av = (AV *)SvRV(val);
            top = av_len(av);
            arr = AvARRAY(av);
            for (i = 0; i <= top; i++) {
                SV *elem = arr ? arr[i] : NULL;
                SV *part = NULL;
                dr_dec_t item;
                int k;
                __int128 la, lb, sum;
                if (!elem || !SvROK(elem) || SvOBJECT(SvRV(elem)) || SvTYPE(SvRV(elem)) != SVt_PVHV ||
                    !dr_at_path(aTHX_ (HV *)SvRV(elem), &node->path, &part)) {
                    return "missing_sum_field";
                }
                k = dr_sv_to_dec(aTHX_ part, ctx->max_digits, &item);
                if (k < 0) return DR_FALLBACK;
                if (k == 0) return "invalid_type";
                if (!dr_spend(ctx, 40)) return DR_FALLBACK;
                if (dr_align_dec(total, item, &la, &lb) < 0) return DR_FALLBACK;
                if (la > max_abs || la < -max_abs || lb > max_abs || lb < -max_abs) return DR_FALLBACK;
                sum = la + lb;
                total.mantissa = sum;
                total.scale = total.scale > item.scale ? total.scale : item.scale;
            }
            if (node->has_exact) {
                __int128 la, lb;
                if (dr_align_dec(total, node->dec_exact, &la, &lb) < 0) return DR_FALLBACK;
                if (la != lb) return "invalid_collection_sum";
            }
            if (node->has_min) {
                __int128 la, lb;
                if (dr_align_dec(total, node->dec_a, &la, &lb) < 0) return DR_FALLBACK;
                if (la < lb) return "invalid_collection_sum";
            }
            if (node->has_max) {
                __int128 la, lb;
                if (dr_align_dec(total, node->dec_b, &la, &lb) < 0) return DR_FALLBACK;
                if (la > lb) return "invalid_collection_sum";
            }
            return NULL;
        }
        case DR_OP_COLL_UNIQUE_BY: {
            AV *av;
            SSize_t n, i;
            char pool_stack[2048];
            dr_strbuf_t pool;
            size_t cap_slots = 16;
            typedef struct { uint64_t hash; size_t off; size_t len; } dr_slot_t;
            dr_slot_t stack_slots[64];
            dr_slot_t *slots = stack_slots;
            if (!SvROK(val) || SvOBJECT(SvRV(val)) || SvTYPE(SvRV(val)) != SVt_PVAV) return "invalid_type";
            av = (AV *)SvRV(val);
            n = av_len(av) + 1;
            if (n <= 0) return NULL;
            if (n > DR_MAX_CONTAINER) return DR_FALLBACK;
            /* Conservative work check for pure-Perl O(N^2) unique_by budget */
            if (!dr_spend(ctx, ((UV)n * (UV)(n - 1)) / 2 + (UV)n * (UV)node->n_unique_paths))
                return DR_FALLBACK;

            dr_sb_init(&pool, pool_stack, sizeof(pool_stack));
            while (cap_slots < (size_t)n * 2) cap_slots <<= 1;
            if (cap_slots > 64) {
                slots = (dr_slot_t *)calloc(cap_slots, sizeof(dr_slot_t));
                if (!slots) { dr_sb_free(&pool); return DR_FALLBACK; }
            } else {
                memset(stack_slots, 0, cap_slots * sizeof(dr_slot_t));
            }
            SV **uarr = AvARRAY(av);
            for (i = 0; i < n; i++) {
                SV *item = uarr ? uarr[i] : NULL;
                size_t key_off, key_len, p, mask, pos;
                uint64_t h;
                if (!item || !SvROK(item) || SvOBJECT(SvRV(item)) || SvTYPE(SvRV(item)) != SVt_PVHV) {
                    if (slots != stack_slots) free(slots);
                    dr_sb_free(&pool);
                    return "invalid_collection_item";
                }
                key_off = pool.len;
                for (p = 0; p < node->n_unique_paths; p++) {
                    SV *part = NULL;
                    if (!dr_at_path(aTHX_ (HV *)SvRV(item), &node->unique_paths[p], &part)) {
                        if (slots != stack_slots) free(slots);
                        dr_sb_free(&pool);
                        return "missing_unique_field";
                    }
                    if (!dr_sb_putc(&pool, '\x1f')) {
                        if (slots != stack_slots) free(slots);
                        dr_sb_free(&pool);
                        return DR_FALLBACK;
                    }
                    if (part && SvPOK(part) && !SvROK(part) && !SvMAGICAL(part)) {
                        if (!dr_sb_put_json_str(&pool, (const unsigned char *)SvPVX_const(part),
                                (size_t)SvCUR(part), SvUTF8(part) ? 1 : 0)) {
                            if (slots != stack_slots) free(slots);
                            dr_sb_free(&pool);
                            return DR_FALLBACK;
                        }
                    } else if (!dr_append_canon_json(aTHX_ &pool, part, 0, ctx->max_digits)) {
                        if (slots != stack_slots) free(slots);
                        dr_sb_free(&pool);
                        return DR_FALLBACK;
                    }
                }
                key_len = pool.len - key_off;
                h = dr_fnv1a(pool.data + key_off, key_len);
                mask = cap_slots - 1;
                pos = (size_t)h & mask;
                for (;;) {
                    if (slots[pos].hash == 0) {
                        slots[pos].hash = h;
                        slots[pos].off = key_off;
                        slots[pos].len = key_len;
                        break;
                    }
                    if (slots[pos].hash == h && slots[pos].len == key_len &&
                        memcmp(pool.data + slots[pos].off, pool.data + key_off, key_len) == 0) {
                        if (slots != stack_slots) free(slots);
                        dr_sb_free(&pool);
                        return "duplicate_collection_value";
                    }
                    pos = (pos + 1) & mask;
                }
            }
            if (slots != stack_slots) free(slots);
            dr_sb_free(&pool);
            return NULL;
        }
        default:
            return DR_FALLBACK;
    }
}

/* ---- Outcome / Envelope builders ---------------------------------------- */

static const char *dr_default_message_for_code(const char *code) {
    if (!code) return NULL;
    switch (code[0]) {
        case 'b': if (strcmp(code, "blank") == 0) return "text must not be blank"; break;
        case 'd': if (strcmp(code, "duplicate_collection_value") == 0) return "collection values must be unique"; break;
        case 'e':
            if (strcmp(code, "excluded") == 0) return "value is excluded";
            if (strcmp(code, "equal_to_excluded") == 0) return "value equals the excluded value";
            if (strcmp(code, "evaluation_limit") == 0) return "rule evaluation exceeds its finite resource budget";
            break;
        case 'f': if (strcmp(code, "forbidden") == 0) return "value must be absent"; break;
        case 'i':
            if (strcmp(code, "invalid_type") == 0) return "value has the wrong type";
            if (strcmp(code, "invalid_text_length") == 0) return "text length is outside its declared bounds";
            if (strcmp(code, "invalid_collection_count") == 0) return "collection count is outside its declared bounds";
            if (strcmp(code, "invalid_collection_sum") == 0) return "collection sum is outside its declared bounds";
            if (strcmp(code, "invalid_collection_item") == 0) return "collection item must be an object";
            if (strcmp(code, "invalid_related_value_type") == 0) return "related values cannot be ordered";
            break;
        case 'm':
            if (strcmp(code, "missing_sum_field") == 0) return "collection item is missing the sum field";
            if (strcmp(code, "missing_unique_field") == 0) return "collection item is missing a unique field";
            if (strcmp(code, "missing_related_value") == 0) return "related value is missing";
            break;
        case 'n':
            if (strcmp(code, "null") == 0) return "value must not be null";
            if (strcmp(code, "numeric_bound") == 0) return "number violates its declared bound";
            if (strcmp(code, "numeric_range") == 0) return "number is outside its declared range";
            if (strcmp(code, "not_integer") == 0) return "number must be an integer";
            if (strcmp(code, "not_multiple") == 0) return "number is not a declared multiple";
            if (strcmp(code, "not_included") == 0) return "value is not included";
            if (strcmp(code, "not_equal") == 0) return "value is not equal";
            if (strcmp(code, "no_rule_matched") == 0) return "no rule matched";
            if (strcmp(code, "negated_rule_matched") == 0) return "negated rule matched";
            if (strcmp(code, "normalization_error") == 0) return "value could not be normalized";
            break;
        case 'p': if (strcmp(code, "pattern_mismatch") == 0) return "text does not match its declared pattern"; break;
        case 'r':
            if (strcmp(code, "required") == 0) return "value is required";
            if (strcmp(code, "related_value_comparison") == 0) return "value does not satisfy its related comparison";
            break;
        case 't': if (strcmp(code, "text_mismatch") == 0) return "text does not contain the declared text"; break;
        default: break;
    }
    return "rule failed";
}

static int dr_hashes_ready = 0;
static U32 DR_H_BINDING_ID, DR_H_RULE_ID, DR_H_RULE_VERSION, DR_H_PATH;
static U32 DR_H_ENFORCEMENT, DR_H_DISPOSITION, DR_H_CODE, DR_H_MESSAGE;
static U32 DR_H_MESSAGE_KEY, DR_H_DETAILS, DR_H_ID, DR_H_VERSION;
static U32 DR_H_STAGE, DR_H_RULE, DR_H_SCHEMA, DR_H_VALUES, DR_H_OUTCOMES, DR_H_OBLIGATIONS;
static U32 DR_H_REQUIRED, DR_H_ADVISORY, DR_H_PASSED, DR_H_FAILED, DR_H_NA, DR_H_PENDING, DR_H_RESULT_SCHEMA;

static void dr_init_hashes(void) {
    if (dr_hashes_ready) return;
    PERL_HASH(DR_H_BINDING_ID,    "binding_id",   10);
    PERL_HASH(DR_H_RULE_ID,       "rule_id",       7);
    PERL_HASH(DR_H_RULE_VERSION,  "rule_version", 12);
    PERL_HASH(DR_H_PATH,          "path",          4);
    PERL_HASH(DR_H_ENFORCEMENT,   "enforcement",  11);
    PERL_HASH(DR_H_DISPOSITION,   "disposition",  11);
    PERL_HASH(DR_H_CODE,          "code",          4);
    PERL_HASH(DR_H_MESSAGE,       "message",       7);
    PERL_HASH(DR_H_MESSAGE_KEY,   "message_key",  11);
    PERL_HASH(DR_H_DETAILS,       "details",       7);
    PERL_HASH(DR_H_ID,            "id",            2);
    PERL_HASH(DR_H_VERSION,       "version",       7);
    PERL_HASH(DR_H_STAGE,         "stage",         5);
    PERL_HASH(DR_H_RULE,          "rule",          4);
    PERL_HASH(DR_H_SCHEMA,        "schema",        6);
    PERL_HASH(DR_H_VALUES,        "values",        6);
    PERL_HASH(DR_H_OUTCOMES,      "outcomes",      8);
    PERL_HASH(DR_H_OBLIGATIONS,   "obligations",  11);
    PERL_HASH(DR_H_REQUIRED,      "required",      8);
    PERL_HASH(DR_H_ADVISORY,      "advisory",      8);
    PERL_HASH(DR_H_PASSED,        "passed",        6);
    PERL_HASH(DR_H_FAILED,        "failed",        6);
    PERL_HASH(DR_H_NA,            "not_applicable", 14);
    PERL_HASH(DR_H_PENDING,       "pending",       7);
    PERL_HASH(DR_H_RESULT_SCHEMA, "selecto.rule_evaluation_result.v1", 33);
    dr_hashes_ready = 1;
}

static inline SV *dr_new_str_sv(pTHX_ const dr_str_t *s) {
    return newSVpvn_share(s->str, s->is_utf8 ? -(I32)s->len : (I32)s->len, s->hash);
}

static inline SV *dr_new_ver_sv(pTHX_ const dr_binding_t *b) {
    return b->rule_ver_is_iv ? newSViv(b->rule_ver_iv) : dr_new_str_sv(aTHX_ &b->rule_ver_str);
}

static SV *dr_build_outcome_sv(
    pTHX_
    const dr_binding_t *b,
    const char *disp,
    STRLEN disp_len,
    U32 disp_hash,
    const char *code
) {
    HV *hv = newHV();
    AV *path_av = newAV();
    size_t i;

    hv_ksplit(hv, 10);
    av_extend(path_av, (SSize_t)(b->path.len - 1));
    for (i = 0; i < b->path.len; i++) {
        const dr_seg_t *seg = &b->path.segs[i];
        SV *seg_sv = newSVpvn_share(seg->key, seg->is_utf8 ? -(I32)seg->len : (I32)seg->len, seg->hash);
        av_store(path_av, (SSize_t)i, seg_sv);
    }

    (void)hv_store(hv, "binding_id", 10, dr_new_str_sv(aTHX_ &b->binding_id), DR_H_BINDING_ID);
    (void)hv_store(hv, "rule_id", 7, dr_new_str_sv(aTHX_ &b->rule_id), DR_H_RULE_ID);
    (void)hv_store(hv, "rule_version", 12, dr_new_ver_sv(aTHX_ b), DR_H_RULE_VERSION);
    (void)hv_store(hv, "path", 4, newRV_noinc((SV *)path_av), DR_H_PATH);
    (void)hv_store(hv, "enforcement", 11,
        b->required ? newSVpvn_share("required", 8, DR_H_REQUIRED)
                    : newSVpvn_share("advisory", 8, DR_H_ADVISORY),
        DR_H_ENFORCEMENT);
    (void)hv_store(hv, "disposition", 11, newSVpvn_share(disp, (I32)disp_len, disp_hash), DR_H_DISPOSITION);
    if (code) {
        (void)hv_store(hv, "code", 4, newSVpvn_share(code, (I32)strlen(code), 0), DR_H_CODE);
        if (disp_len == 6 && memcmp(disp, "failed", 6) == 0 && b->has_msg_default) {
            (void)hv_store(hv, "message", 7, dr_new_str_sv(aTHX_ &b->msg_default), DR_H_MESSAGE);
        } else {
            const char *msg = dr_default_message_for_code(code);
            (void)hv_store(hv, "message", 7, newSVpvn_share(msg, (I32)strlen(msg), 0), DR_H_MESSAGE);
        }
    } else {
        (void)hv_store(hv, "code", 4, newSV(0), DR_H_CODE);
        (void)hv_store(hv, "message", 7, newSV(0), DR_H_MESSAGE);
    }
    (void)hv_store(hv, "message_key", 11,
        b->has_msg_key ? dr_new_str_sv(aTHX_ &b->msg_key) : newSV(0), DR_H_MESSAGE_KEY);
    (void)hv_store(hv, "details", 7, newRV_noinc((SV *)newHV()), DR_H_DETAILS);

    return newRV_noinc((SV *)hv);
}

static SV *dr_build_obligation_sv(
    pTHX_
    const dr_binding_t *b,
    const char *stage_str,
    STRLEN stage_len
) {
    HV *hv = newHV();
    HV *rhv = newHV();
    hv_ksplit(hv, 4);
    hv_ksplit(rhv, 2);
    (void)hv_store(rhv, "id", 2, dr_new_str_sv(aTHX_ &b->rule_id), DR_H_ID);
    (void)hv_store(rhv, "version", 7, dr_new_ver_sv(aTHX_ b), DR_H_VERSION);

    (void)hv_store(hv, "binding_id", 10, dr_new_str_sv(aTHX_ &b->binding_id), DR_H_BINDING_ID);
    (void)hv_store(hv, "stage", 5, newSVpvn_share(stage_str, (I32)stage_len, 0), DR_H_STAGE);
    (void)hv_store(hv, "rule", 4, newRV_noinc((SV *)rhv), DR_H_RULE);
    (void)hv_store(hv, "enforcement", 11,
        b->required ? newSVpvn_share("required", 8, DR_H_REQUIRED)
                    : newSVpvn_share("advisory", 8, DR_H_ADVISORY),
        DR_H_ENFORCEMENT);
    return newRV_noinc((SV *)hv);
}

/* Main entry: eval_data_rules_xs -> returns envelope HV ref, or &PL_sv_undef on fallback */
static SV *dr_eval_rules_xs(
    pTHX_
    SV *self_sv,
    SV *stage_sv,
    SV *op_sv,
    SV *action_sv,
    SV *auth_stage_sv,
    SV *subject_sv,
    int test_only,
    UV max_nodes,
    UV max_depth,
    UV max_bytes,
    UV max_digits,
    UV max_work
) {
    MAGIC *mg;
    dr_pack_t *pack;
    const char *stage_s;
    STRLEN stage_len;
    int scope_id;
    int op_bit = 0;
    int op_idx = 0;
    const char *act_s = NULL;
    size_t act_len = 0;
    int unavailable = 0;
    const dr_bucket_t *bucket = NULL;
    const size_t *app = NULL;
    size_t n_app = 0, k;
    int any_normalizer = 0;
    SV *norm_sv = NULL;
    HV *norm_hv = NULL;
    dr_copy_st_t copy_st;
    dr_eval_ctx_t ctx;
    uint8_t loc_fail_stack[64];
    uint8_t loc_chk_stack[64];
    uint8_t loc_pres_stack[64];
    UV      loc_work_stack[64];
    SV     *loc_val_stack[64];
    uint8_t *loc_fail = loc_fail_stack;
    uint8_t *loc_chk  = loc_chk_stack;
    uint8_t *loc_pres = loc_pres_stack;
    UV      *loc_work = loc_work_stack;
    SV     **loc_val  = loc_val_stack;
    size_t n_locs;
    int normalized_mutated = 0;
    int any_norm_fail = 0;
    AV *outcomes_av = NULL;
    AV *obligations_av = NULL;
    int has_req_fail = 0;
    int has_req_pending = 0;
    int all_na = 1;
    const char *disp_str;
    STRLEN disp_len;
    U32 disp_hash;
    HV *env_hv;

    if (!dr_hashes_ready) dr_init_hashes();
    if (max_work < DR_MIN_FAST_WORK) return &PL_sv_undef;
    if (!self_sv || SvMAGICAL(self_sv) || !SvROK(self_sv) ||
        has_unsafe_container_magic(aTHX_ SvRV(self_sv)) || SvTYPE(SvRV(self_sv)) != SVt_PVHV) return &PL_sv_undef;
    mg = mg_findext(SvRV(self_sv), PERL_MAGIC_ext, &dr_pack_vtbl);
    if (!mg) {
        dr_compile_pack_xs(aTHX_ self_sv);
        mg = mg_findext(SvRV(self_sv), PERL_MAGIC_ext, &dr_pack_vtbl);
    }
    if (!mg || !mg->mg_ptr) return &PL_sv_undef;
    pack = (dr_pack_t *)mg->mg_ptr;

    /* Validate stage */
    if (!stage_sv || !SvOK(stage_sv) || SvROK(stage_sv) || SvMAGICAL(stage_sv) || !SvPOK(stage_sv))
        return &PL_sv_undef;
    stage_s = SvPVX_const(stage_sv);
    stage_len = SvCUR(stage_sv);
    scope_id = dr_parse_stage_str(stage_s, stage_len);
    if (scope_id < 0) return &PL_sv_undef;

    /* Validate operation if defined */
    if (op_sv && SvOK(op_sv)) {
        if (SvROK(op_sv) || SvMAGICAL(op_sv) || !SvPOK(op_sv)) return &PL_sv_undef;
        op_bit = dr_parse_opbit_str(SvPVX_const(op_sv), SvCUR(op_sv));
        if (op_bit < 0) return &PL_sv_undef;
        op_idx = dr_opbit_to_idx(op_bit);
    }

    /* Validate action if stage == action_input */
    if (scope_id == DR_STAGE_ACTION_INPUT) {
        if (!action_sv || !SvOK(action_sv) || SvROK(action_sv) || SvMAGICAL(action_sv) ||
            !SvPOK(action_sv) || SvCUR(action_sv) == 0)
            return &PL_sv_undef;
        act_s = SvPVX_const(action_sv);
        act_len = (size_t)SvCUR(action_sv);
        if (!SvUTF8(action_sv) && dr_has_non_ascii((const unsigned char *)act_s, act_len))
            return &PL_sv_undef;
    }

    /* Validate subject is unblessed HV ref */
    if (!subject_sv || !SvROK(subject_sv) || SvMAGICAL(subject_sv) ||
        SvOBJECT(SvRV(subject_sv)) || SvTYPE(SvRV(subject_sv)) != SVt_PVHV)
        return &PL_sv_undef;

    /* Determine unavailable stage */
    if (scope_id == DR_STAGE_TRANSACTION || scope_id == DR_STAGE_EVIDENCE) {
        unavailable = 1;
        if (auth_stage_sv && SvOK(auth_stage_sv)) {
            if (SvROK(auth_stage_sv) || SvMAGICAL(auth_stage_sv) || !SvPOK(auth_stage_sv))
                return &PL_sv_undef;
            if (SvCUR(auth_stage_sv) == stage_len && memcmp(SvPVX_const(auth_stage_sv), stage_s, stage_len) == 0)
                unavailable = 0;
        }
    }

    /* O(1) pre-bucketed lookup of applicable bindings */
    if (scope_id == DR_STAGE_ACTION_INPUT) {
        size_t ai;
        for (ai = 0; ai < pack->n_action_buckets; ai++) {
            if (pack->action_buckets[ai].action.len == act_len &&
                (act_len == 0 || memcmp(pack->action_buckets[ai].action.str, act_s, act_len) == 0)) {
                bucket = &pack->action_buckets[ai].op_buckets[op_idx];
                break;
            }
        }
    } else {
        bucket = &pack->buckets[scope_id][op_idx];
    }

    if (bucket) {
        app = bucket->binding_idxs;
        n_app = bucket->n_bindings;
        any_normalizer = bucket->any_normalizer;
    }

    /* Step 1: Single-pass subject admission + COW-backed copy + fused
     * dr_check_value accounting for top-level keys (avoids walking 32-item
     * nested arrays a second time during preflight!). */
    copy_st.nodes = 1;
    copy_st.bytes = 0;
    copy_st.max_nodes = max_nodes;
    copy_st.max_depth = max_depth;
    copy_st.max_bytes = max_bytes;
    copy_st.max_digits = max_digits;
    copy_st.bool_stash = NULL;
    copy_st.track_top = (HvUSEDKEYS((HV *)SvRV(subject_sv)) <= 32) ? 1 : 0;
    copy_st.n_top = 0;
    copy_st.cur_work = 0;
    copy_st.cur_ok = 1;
    if (copy_st.nodes > copy_st.max_nodes) return &PL_sv_undef;
    norm_sv = dr_copy_plain_sv(aTHX_ subject_sv, 0, &copy_st);
    if (!norm_sv) return &PL_sv_undef;
    norm_hv = (HV *)SvRV(norm_sv);

    n_locs = (size_t)pack->max_loc_id + 1;
    if (n_locs > 64) {
        loc_fail = (uint8_t *)calloc(n_locs, 1);
        loc_chk  = (uint8_t *)calloc(n_locs, 1);
        loc_pres = (uint8_t *)calloc(n_locs, 1);
        loc_work = (UV *)calloc(n_locs, sizeof(UV));
        loc_val  = (SV **)calloc(n_locs, sizeof(SV *));
        if (!loc_fail || !loc_chk || !loc_pres || !loc_work || !loc_val) goto fallback;
    } else {
        memset(loc_chk_stack, 0, n_locs);
    }

    /* Step 2: Preflight every applicable binding before normalizers/conditions.
     * Reuse fused top-level check_value results and deduplicate per loc_id. */
    ctx.max_digits = max_digits;
    ctx.work_limit = max_work / 2;
    ctx.work = 0;

    for (k = 0; k < n_app; k++) {
        const dr_binding_t *b = &pack->bindings[app[k]];
        int lid = b->loc_id;
        SV *val;
        int present;
        if (loc_chk[lid]) {
            val = loc_val[lid];
            present = loc_pres[lid];
            if (!dr_spend(&ctx, loc_work[lid])) goto fallback;
        } else if (copy_st.track_top && b->path.len == 1) {
            const dr_seg_t *seg = &b->path.segs[0];
            size_t ti;
            int matched = 0;
            val = NULL;
            present = 0;
            for (ti = 0; ti < copy_st.n_top; ti++) {
                const dr_top_entry_t *te = &copy_st.top[ti];
                if (te->klen_arg == seg->klen_arg &&
                    (seg->hash == 0 || te->hash == seg->hash) &&
                    memcmp(te->key, seg->key, seg->len) == 0) {
                    if (!te->check_ok) goto fallback;
                    if (!dr_spend(&ctx, te->check_work)) goto fallback;
                    val = te->val;
                    present = 1;
                    loc_chk[lid] = 1;
                    loc_val[lid] = val;
                    loc_pres[lid] = 1;
                    loc_work[lid] = te->check_work;
                    matched = 1;
                    break;
                }
            }
            if (!matched) {
                /* Key absent from subject: dr_check_value(NULL) spends 1 */
                if (!dr_spend(&ctx, 1)) goto fallback;
                loc_chk[lid] = 1;
                loc_val[lid] = NULL;
                loc_pres[lid] = 0;
                loc_work[lid] = 1;
            }
        } else {
            UV w0 = ctx.work;
            val = NULL;
            present = dr_at_path(aTHX_ norm_hv, &b->path, &val);
            if (!dr_check_value(aTHX_ present ? val : NULL, 0, &ctx)) goto fallback;
            loc_chk[lid] = 1;
            loc_val[lid] = val;
            loc_pres[lid] = (uint8_t)present;
            loc_work[lid] = ctx.work - w0;
        }
        if (!dr_preflight_node(aTHX_ b->rule_node, val, present, norm_hv, &ctx)) goto fallback;
        if (b->cond_node && !dr_preflight_node(aTHX_ b->cond_node, val, present, norm_hv, &ctx)) goto fallback;
    }

    /* Step 3: Run pre-deduplicated normalizers */
    if (!test_only && !unavailable && any_normalizer && bucket->n_norms > 0) {
        if (n_locs <= 64) memset(loc_fail_stack, 0, n_locs);
        for (k = 0; k < bucket->n_norms; k++) {
            const dr_binding_t *b = &pack->bindings[bucket->norm_idxs[k]];
            int lid = b->loc_id;
            SV *cur_val = loc_val[lid];
            SV *next_val = NULL;
            int changed = 0, nrc;
            if (!loc_pres[lid] || !cur_val || !SvOK(cur_val))
                continue;
            nrc = dr_apply_normalizer(aTHX_ cur_val, b->norm_steps, b->n_norm_steps, &ctx, &next_val, &changed);
            if (nrc == 2) goto fallback;
            if (nrc == 1) {
                loc_fail[lid] = 1;
                any_norm_fail = 1;
            } else if (changed) {
                if (!dr_set_path(aTHX_ norm_hv, &b->path, next_val)) goto fallback;
                normalized_mutated = 1;
            }
        }
    }

    /* Step 4: Evaluate applicable bindings */
    outcomes_av = newAV();
    obligations_av = newAV();
    if (n_app > 0) {
        if (unavailable) av_extend(obligations_av, (SSize_t)(n_app - 1));
        else av_extend(outcomes_av, (SSize_t)(n_app - 1));
    }

    for (k = 0; k < n_app; k++) {
        const dr_binding_t *b = &pack->bindings[app[k]];
        SV *val = NULL;
        int present;
        const char *cond_code = NULL;
        const char *rule_code = NULL;

        if (!normalized_mutated) {
            val = loc_val[b->loc_id];
            present = loc_pres[b->loc_id];
        } else {
            present = dr_at_path(aTHX_ norm_hv, &b->path, &val);
            if (b->needs_post_norm) {
                if (!dr_preflight_node(aTHX_ b->rule_node, val, present, norm_hv, &ctx)) goto fallback;
                if (b->cond_node && !dr_preflight_node(aTHX_ b->cond_node, val, present, norm_hv, &ctx)) goto fallback;
            }
        }
        if (unavailable) {
            /* Conservative work upper bound: when the binding has no fallback
             * ops and its worst-case evaluation work fits within ctx.work_limit,
             * we can emit the obligation directly while still enforcing exact
             * resource refusal on large or tight-budget inputs. */
            if (!b->has_fallback && !b->cond_node) {
                UV ub = 64;
                const dr_node_t *rn = b->rule_node;
                if (rn->op == DR_OP_COLL_UNIQUE_BY) {
                    if (present && val && SvROK(val) && !SvOBJECT(SvRV(val)) && SvTYPE(SvRV(val)) == SVt_PVAV) {
                        UV n = (UV)(av_len((AV *)SvRV(val)) + 1);
                        ub = (n * (n > 0 ? n - 1 : 0)) / 2 + n * (UV)rn->n_unique_paths + 16;
                    }
                } else if (rn->op == DR_OP_COLL_SUM) {
                    if (present && val && SvROK(val) && !SvOBJECT(SvRV(val)) && SvTYPE(SvRV(val)) == SVt_PVAV) {
                        UV n = (UV)(av_len((AV *)SvRV(val)) + 1);
                        ub = n * 40 + 16;
                    }
                } else if (rn->op == DR_OP_TEXT_PATTERN && rn->pattern) {
                    UV slen = (present && val && SvPOK(val)) ? (UV)SvCUR(val) : 0;
                    ub = ((UV)rn->pattern->n_nfa * 6 + 16) * (slen + 1) + 16;
                }
                if (ub <= ctx.work_limit && ctx.work <= ctx.work_limit - ub) {
                    ctx.work += ub;
                    av_push(obligations_av, dr_build_obligation_sv(aTHX_ b, stage_s, stage_len));
                    if (b->required) has_req_pending = 1;
                    continue;
                }
            }
        }

        if (b->cond_node) {
            cond_code = dr_eval_node(aTHX_ b->cond_node, val, present, norm_hv, &ctx);
            if (cond_code == DR_FALLBACK) goto fallback;
        }
        rule_code = dr_eval_node(aTHX_ b->rule_node, val, present, norm_hv, &ctx);
        if (rule_code == DR_FALLBACK) goto fallback;

        if (unavailable) {
            av_push(obligations_av, dr_build_obligation_sv(aTHX_ b, stage_s, stage_len));
            if (b->required) has_req_pending = 1;
            continue;
        }

        if (any_norm_fail && loc_fail[b->loc_id]) {
            all_na = 0;
            if (b->required) has_req_fail = 1;
            av_push(outcomes_av, dr_build_outcome_sv(aTHX_ b, "failed", 6, DR_H_FAILED, "normalization_error"));
        } else if (cond_code != NULL) {
            av_push(outcomes_av, dr_build_outcome_sv(aTHX_ b, "not_applicable", 14, DR_H_NA, NULL));
        } else if (rule_code != NULL) {
            all_na = 0;
            if (b->required) has_req_fail = 1;
            av_push(outcomes_av, dr_build_outcome_sv(aTHX_ b, "failed", 6, DR_H_FAILED, rule_code));
        } else {
            all_na = 0;
            av_push(outcomes_av, dr_build_outcome_sv(aTHX_ b, "passed", 6, DR_H_PASSED, NULL));
        }
    }

    if (has_req_fail) {
        disp_str = "failed"; disp_len = 6; disp_hash = DR_H_FAILED;
    } else if (has_req_pending) {
        disp_str = "pending"; disp_len = 7; disp_hash = DR_H_PENDING;
    } else if (n_app > 0 && av_len(obligations_av) < 0 && all_na) {
        disp_str = "not_applicable"; disp_len = 14; disp_hash = DR_H_NA;
    } else {
        disp_str = "passed"; disp_len = 6; disp_hash = DR_H_PASSED;
    }

    if (loc_fail != loc_fail_stack) {
        free(loc_fail);
        free(loc_chk);
        free(loc_pres);
        free(loc_work);
        free(loc_val);
    }

    env_hv = newHV();
    hv_ksplit(env_hv, 5);
    (void)hv_store(env_hv, "schema", 6, newSVpvn_share("selecto.rule_evaluation_result.v1", 33, DR_H_RESULT_SCHEMA), DR_H_SCHEMA);
    (void)hv_store(env_hv, "disposition", 11, newSVpvn_share(disp_str, (I32)disp_len, disp_hash), DR_H_DISPOSITION);
    (void)hv_store(env_hv, "values", 6, norm_sv, DR_H_VALUES);
    (void)hv_store(env_hv, "outcomes", 8, newRV_noinc((SV *)outcomes_av), DR_H_OUTCOMES);
    (void)hv_store(env_hv, "obligations", 11, newRV_noinc((SV *)obligations_av), DR_H_OBLIGATIONS);
    return newRV_noinc((SV *)env_hv);

fallback:
    if (outcomes_av) SvREFCNT_dec((SV *)outcomes_av);
    if (obligations_av) SvREFCNT_dec((SV *)obligations_av);
    if (norm_sv) SvREFCNT_dec(norm_sv);
    if (loc_fail != loc_fail_stack) {
        free(loc_fail);
        free(loc_chk);
        free(loc_pres);
        free(loc_work);
        free(loc_val);
    }
    return &PL_sv_undef;
}

#endif /* SELECTO_XS_DATA_RULES_H */
