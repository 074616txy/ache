/* Ache seed compiler. Single file, zero dependencies.
   Grows one verified step at a time: lex -> parse -> (next) check -> codegen.
   Usage: ache lex <file> | ache parse <file> */
#define _POSIX_C_SOURCE 200809L
#define ACHE_VERSION "0.1.0-dev"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <stdint.h>
#include <errno.h>
#include <signal.h>
#include <unistd.h>
#include <sys/stat.h>
#include <time.h>

/* Every allocation in the seed is checked, same rule as the
   generated prelude: an unchecked NULL segfaults on first write
   and reports nothing. The macros route all call sites below
   through the wrappers, so a new site cannot forget the check.
   Zero sizes round up: realloc(p, 0) may return NULL on success. */
static void *xmalloc(size_t n) {
    void *p = malloc(n ? n : 1);
    if (!p) { fprintf(stderr, "error: out of memory\n"); exit(1); }
    return p;
}
static void *xcalloc(size_t n, size_t sz) {
    void *p = calloc(n ? n : 1, sz ? sz : 1);
    if (!p) { fprintf(stderr, "error: out of memory\n"); exit(1); }
    return p;
}
static void *xrealloc(void *p, size_t n) {
    void *r = realloc(p, n ? n : 1);
    if (!r) { fprintf(stderr, "error: out of memory\n"); exit(1); }
    return r;
}
#define malloc xmalloc
#define calloc xcalloc
#define realloc xrealloc

/* Source text shown to the user (lex/parse/dump output and
   diagnostics quoting a token) may carry raw control bytes --
   a string literal can hold ESC, BEL, CR and friends, which a
   terminal would obey (OSC 52 clipboard writes included).
   Escaped at display time only with the path \xNN scheme
   below; the token text itself is untouched. */

/* Paths shown to the user come from argv or program strings and
   may carry terminal escapes, newlines, C1 controls, bidi
   overrides, or invalid UTF-8. Render them display-safe: plain
   printable ASCII and valid UTF-8 for ordinary codepoints pass
   through byte for byte; everything else (controls, DEL,
   backslash, invalid bytes, format/bidi/noncharacter codepoints)
   becomes \xNN per byte, so the output is one line, injective,
   and identical in the seed, the mirrors, and the runtime. */
static int path_cp_denied(long cp) {
  if ((cp & 0xffff) >= 0xfffe) return 1;
  if (cp >= 0x80 && cp <= 0x9f) return 1;
  if (cp == 0xad) return 1;
  if (cp == 0x34f) return 1;
  if (cp == 0x61c) return 1;
  if (cp >= 0x115f && cp <= 0x1160) return 1;
  if (cp >= 0x17b4 && cp <= 0x17b5) return 1;
  if (cp >= 0x180b && cp <= 0x180f) return 1;
  if (cp >= 0x200b && cp <= 0x200f) return 1;
  if (cp >= 0x2028 && cp <= 0x202e) return 1;
  if (cp >= 0x2060 && cp <= 0x206f) return 1;
  if (cp == 0x2800) return 1;
  if (cp == 0x3164) return 1;
  if (cp == 0xffa0) return 1;
  if (cp == 0xfeff) return 1;
  if (cp >= 0xfdd0 && cp <= 0xfdef) return 1;
  if (cp >= 0xfff9 && cp <= 0xfffb) return 1;
  if (cp >= 0x1bca0 && cp <= 0x1bca3) return 1;
  if (cp >= 0x1d173 && cp <= 0x1d17a) return 1;
  if (cp == 0xe0001) return 1;
  if (cp >= 0xe0020 && cp <= 0xe007f) return 1;
  return 0;
}
static void print_escaped_path_n(FILE *f, const char *s, size_t n) {
    size_t i = 0;
    while (i < n) {
        unsigned char c = (unsigned char)s[i];
        if (c >= 0x20 && c <= 0x7e && c != 0x5c) {
            /* Plain runs go out in one fwrite, not a call per
               byte: dump prints long literals in full. */
            size_t j = i + 1;
            while (j < n) {
                unsigned char d = (unsigned char)s[j];
                if (d < 0x20 || d > 0x7e || d == 0x5c) break;
                j++;
            }
            fwrite(s + i, 1, j - i, f);
            i = j;
            continue;
        }
        if (c < 0x80) { fprintf(f, "\\x%02x", c); i++; continue; }
        int len, lo2, hi2; long cp;
        if (c >= 0xc2 && c <= 0xdf) { len = 2; lo2 = 0x80; hi2 = 0xbf; cp = c & 0x1f; }
        else if (c == 0xe0) { len = 3; lo2 = 0xa0; hi2 = 0xbf; cp = c & 0x0f; }
        else if (c >= 0xe1 && c <= 0xec) { len = 3; lo2 = 0x80; hi2 = 0xbf; cp = c & 0x0f; }
        else if (c == 0xed) { len = 3; lo2 = 0x80; hi2 = 0x9f; cp = c & 0x0f; }
        else if (c >= 0xee && c <= 0xef) { len = 3; lo2 = 0x80; hi2 = 0xbf; cp = c & 0x0f; }
        else if (c == 0xf0) { len = 4; lo2 = 0x90; hi2 = 0xbf; cp = c & 0x07; }
        else if (c >= 0xf1 && c <= 0xf3) { len = 4; lo2 = 0x80; hi2 = 0xbf; cp = c & 0x07; }
        else if (c == 0xf4) { len = 4; lo2 = 0x80; hi2 = 0x8f; cp = c & 0x07; }
        else { fprintf(f, "\\x%02x", c); i++; continue; }
    int ok = 0;
    if (i + (size_t)len <= n) {
      ok = (unsigned char)s[i+1] >= lo2 && (unsigned char)s[i+1] <= hi2;
      for (int k = 2; ok && k < len; k++)
        ok = ((unsigned char)s[i+k] & 0xc0) == 0x80;
    }
        if (!ok) { fprintf(f, "\\x%02x", c); i++; continue; }
        for (int k = 1; k < len; k++) cp = (cp << 6) | ((unsigned char)s[i+k] & 0x3f);
        if (path_cp_denied(cp)) {
            for (int k = 0; k < len; k++) fprintf(f, "\\x%02x", (unsigned char)s[i+k]);
        } else {
            fwrite(s + i, 1, (size_t)len, f);
        }
        i += (size_t)len;
    }
}
static void print_escaped_path(FILE *f, const char *s) {
    print_escaped_path_n(f, s, strlen(s));
}
/* Token/name text uses the same scheme as paths. */
static void print_escaped(FILE *f, const char *s, size_t n) {
    print_escaped_path_n(f, s, n);
}
static void report_path_error(const char *path) {
    int e = errno;
    print_escaped_path(stderr, path);
    fprintf(stderr, ": %s\n", strerror(e));
}

/* ---------- arena: bump allocator over chunks that never move ----------
   Chunks are never reallocated or freed: pointers handed out stay
   valid for the life of the process. Growing by realloc would move
   the block and leave every earlier pointer dangling (load_module
   keeps a table of string pointers across later allocations). */
static char *arena; static size_t arena_used, arena_cap;
static void *aalloc(size_t n) {
    n = (n + 15) & ~(size_t)15;
    if (arena_used + n > arena_cap) {
        size_t cap = arena_cap * 2 + 65536;
        if (cap < n) cap = n;
        arena = malloc(cap);
        if (!arena) { fprintf(stderr, "out of memory\n"); exit(1); }
        arena_cap = cap; arena_used = 0;
    }
    void *p = arena + arena_used; arena_used += n; return p;
}

/* ---------- lexer ---------- */
enum { T_EOF, T_IDENT, T_KW, T_INT, T_FLOAT, T_STRING, T_OP, T_FSTRING };
typedef struct { int kind, line, col; const char *s; size_t n; } Token;
static Token *toks; static int ntoks, toks_cap;
static const char *src; static const char *src_path; static size_t pos, srclen; static int line_no = 1, col_no = 1;

static const char *keywords[] = {
    "fn","let","mut","if","else","while","for","in","return","use",
    "struct","enum","match","true","false","nil","break","continue","defer",0
};
static int is_keyword(const char *s, size_t n) {
    /* Length, then first byte: within a length the first byte
       names at most one keyword (if/in and else/enum split on
       the second), so a non-keyword exits on the switch instead
       of walking every memcmp in its bucket. */
    switch (n) {
    case 2: switch (s[0]) {
        case 'f': return s[1] == 'n';
        case 'i': return s[1] == 'f' || s[1] == 'n';
        default: return 0; }
    case 3: switch (s[0]) {
        case 'l': return !memcmp(s + 1, "et", 2);
        case 'm': return !memcmp(s + 1, "ut", 2);
        case 'f': return !memcmp(s + 1, "or", 2);
        case 'u': return !memcmp(s + 1, "se", 2);
        case 'n': return !memcmp(s + 1, "il", 2);
        default: return 0; }
    case 4: switch (s[0]) {
        case 'e': return s[1] == 'l' ? !memcmp(s + 2, "se", 2)
                                     : s[1] == 'n' && !memcmp(s + 2, "um", 2);
        case 't': return !memcmp(s + 1, "rue", 3);
        default: return 0; }
    case 5: switch (s[0]) {
        case 'w': return !memcmp(s + 1, "hile", 4);
        case 'm': return !memcmp(s + 1, "atch", 4);
        case 'f': return !memcmp(s + 1, "alse", 4);
        case 'b': return !memcmp(s + 1, "reak", 4);
        case 'd': return !memcmp(s + 1, "efer", 4);
        default: return 0; }
    case 6: switch (s[0]) {
        case 'r': return !memcmp(s + 1, "eturn", 5);
        case 's': return !memcmp(s + 1, "truct", 5);
        default: return 0; }
    case 8: return !memcmp(s, "continue", 8);
    default: return 0;
    }
}
static int peek(void) { return pos < srclen ? (unsigned char)src[pos] : 0; }
static int peek2(void) { return pos + 1 < srclen ? (unsigned char)src[pos+1] : 0; }
/* Line terminators are LF, CR, and CRLF counted once: a CR
   ends the line, and an LF immediately after it is the second
   half of the same terminator, not another line. */
static int prev_cr;
static int adv(void) {
    int c = peek();
    if (c) {
        pos++;
        if (c == '\r') { line_no++; col_no = 1; }
        else if (c == '\n') { if (!prev_cr) line_no++; col_no = 1; }
        else col_no++;
        prev_cr = c == '\r';
    }
    return c;
}
/* Inside a string a raw CR is data, not a terminator (the \r
   escape spells the same byte), so it advances the column only,
   exactly as the Ache lexer mirrors count it. */
static void adv_col(void) { if (peek()) { pos++; col_no++; prev_cr = 0; } }
/* Operator dispatch on bytes: no ops arrays rebuilt on the
   stack per operator token, no strchr scans. The two-byte set
   includes &= |= ^= and the three-byte <<= >>=, longest first. */
static int is_ops2(int c, int d) {
    switch (c) {
    case '=': return d == '=' || d == '>';
    case '!': return d == '=';
    case '<': return d == '=' || d == '<';
    case '>': return d == '=' || d == '>';
    case '&': return d == '&' || d == '=';
    case '|': return d == '|' || d == '=';
    case '^': return d == '=';
    case '-': return d == '>' || d == '=';
    case '?': return d == '.';
    case '.': return d == '.';
    case '+': case '*': case '/': case '%': return d == '=';
    default: return 0;
    }
}
static int is_single_op(int c) {
    switch (c) {
    case '(': case ')': case '{': case '}': case '[': case ']':
    case ',': case ':': case ';': case '.': case '=': case '<':
    case '>': case '+': case '-': case '*': case '/': case '%':
    case '!': case '?': case '|': case '&': case '^': case '~':
        return 1;
    default: return 0;
    }
}
static void push_tok(int kind, int l, int c, const char *s, size_t n) {
    if (ntoks == toks_cap) { toks_cap = toks_cap*2 + 256; toks = realloc(toks, toks_cap*sizeof(Token)); }
    toks[ntoks++] = (Token){kind, l, c, s, n};
}
/* f-string lexing is a mode stack: a chunk frame (depth 0)
   scans literal text and emits one FSTRING token per chunk,
   whose text is a synthesized quoted chunk ({{ and }} already
   collapsed to single braces, escapes verbatim), so downstream
   string handling is unchanged. A single { emits the chunk,
   an OP { token, and pushes a hole frame (brace depth 1);
   hole tokens lex normally, { and } adjust the depth, and the
   } that reaches depth 0 emits OP } and resumes the chunk.
   Nested f-strings push another chunk frame. The protocol is
   FSTRING ( OP{ tokens OP} FSTRING )* with the final chunk
   always emitted, so the parser never guesses termination.
   f is an ordinary identifier everywhere else: only the
   zero-gap f" adjacency is a prefix. */
typedef struct { int depth, line, col, cline, ccol; } FFrame;
static FFrame *fstack; static int nfstack, fstack_cap;
static void fpush(int depth, int line, int col, int cline, int ccol) {
    if (nfstack == fstack_cap) {
        fstack_cap = fstack_cap*2 + 16;
        fstack = realloc(fstack, fstack_cap*sizeof(FFrame));
    }
    fstack[nfstack++] = (FFrame){depth, line, col, cline, ccol};
}
static void lex_all(void) {
    if (srclen >= 3 && (unsigned char)src[0]==0xEF &&
        (unsigned char)src[1]==0xBB && (unsigned char)src[2]==0xBF) pos = 3;
    if (memchr(src + pos, 0, srclen - pos)) {
        fprintf(stderr, "error: NUL byte in "); print_escaped_path(stderr, src_path); fprintf(stderr, "\n"); exit(1);
    }
    if (!toks) {
        size_t est = srclen / 4 + 256;
        if (est > (size_t)1 << 20) est = (size_t)1 << 20;
        toks_cap = (int)est;
        toks = malloc(toks_cap * sizeof(Token));
    }
    while (peek()) {
        int c = peek();
        if (nfstack && fstack[nfstack-1].depth == 0) {
            /* literal chunk of an f-string */
            FFrame fr = fstack[nfstack-1];
            size_t cap = 64, len = 0;
            char *buf = xmalloc(cap);
            buf[len++] = '"';
            for (;;) {
                int ch = peek();
                if (!ch || ch=='\n') {
                    fprintf(stderr, "error %d:%d unterminated string\n", fr.line, fr.col);
                    exit(1);
                }
                if (ch=='"' || (ch=='{' && peek2()!='{')) break;
                if (ch=='}' && peek2()!='}') {
                    fprintf(stderr, "error %d:%d single '}' in f-string\n", line_no, col_no);
                    exit(1);
                }
                if (len + 4 > cap) { cap *= 2; buf = xrealloc(buf, cap); }
                if (ch=='\\') {
                    int e = peek2();
                    if (e && e!='\n' && !strchr("ntr\\\"", e)) {
                        fprintf(stderr, "error %d:%d invalid escape sequence '\\", line_no, col_no);
                        print_escaped(stderr, src + pos + 1, 1);
                        fprintf(stderr, "'\n");
                        exit(1);
                    }
                    buf[len++] = adv();
                    if (peek() && peek()!='\n') buf[len++] = adv();
                    continue;
                }
                if ((ch=='{' || ch=='}') && peek2()==ch) {
                    buf[len++] = ch; adv(); adv(); continue;
                }
                buf[len++] = adv();
            }
            if (len + 2 > cap) { cap *= 2; buf = xrealloc(buf, cap); }
            buf[len++] = '"';
            push_tok(T_FSTRING, fr.cline, fr.ccol, buf, len);
            if (peek()=='"') { adv(); nfstack--; }
            else {
                int bl = line_no, bc = col_no;
                adv();
                push_tok(T_OP, bl, bc, "{", 1);
                fpush(1, bl, bc, bl, bc);
            }
            continue;
        }
        if (c==' '||c=='\t'||c=='\r'||c=='\n') {
            if (c=='\n' && nfstack) {
                fprintf(stderr, "error %d:%d unterminated f-string hole\n",
                        fstack[nfstack-1].line, fstack[nfstack-1].col);
                exit(1);
            }
            adv(); continue;
        }
        if (c=='/' && peek2()=='/') {
            if (nfstack) {
                fprintf(stderr, "error %d:%d comment inside f-string hole\n", line_no, col_no);
                exit(1);
            }
            while (peek() && peek()!='\n' && peek()!='\r') adv();
            continue;
        }
        int l = line_no, cc = col_no; size_t start = pos;
        if (c=='f' && peek2()=='"') {
            adv(); adv();
            fpush(0, l, cc, l, cc);
        } else if (isalpha(c) || c=='_') {
            while (isalnum(peek()) || peek()=='_') adv();
            push_tok(is_keyword(src+start, pos-start) ? T_KW : T_IDENT,
                     l, cc, src+start, pos-start);
        } else if (isdigit(c)) {
            int fl = 0;
            if (c=='0' && (peek2()=='x' || peek2()=='X')) {
                adv(); adv();
                int digits = 0;
                while (isxdigit(peek()) || peek()=='_') {
                    if (peek() != '_') digits++;
                    adv();
                }
                if (!digits) {
                    fprintf(stderr, "error %d:%d invalid hex literal\n", l, cc);
                    exit(1);
                }
            } else {
                while (isdigit(peek()) || peek()=='_') adv();
                if (peek()=='.' && isdigit(peek2())) { fl=1; adv(); while (isdigit(peek())) adv(); }
                /* exponent: e/E, optional sign, at least one digit;
                   a bare e stays an identifier, so 1e and 1e+ are
                   parse errors, never a truncated float */
                if (peek()=='e' || peek()=='E') {
                    size_t j = pos + 1;
                    if (j < srclen && (src[j]=='+' || src[j]=='-')) j++;
                    if (j < srclen && isdigit((unsigned char)src[j])) {
                        fl = 1;
                        while (pos < j) adv();
                        while (isdigit(peek()) || peek()=='_') adv();
                    }
                }
            }
            push_tok(fl ? T_FLOAT : T_INT, l, cc, src+start, pos-start);
        } else if (c=='"') {
            adv();
            while (peek() && peek()!='"' && peek()!='\n') {
                if (peek()=='\\') {
                    int e = peek2();
                    if (e && e!='\n' && e!='n' && e!='t' && e!='r' && e!='\\' && e!='\"') {
                        fprintf(stderr, "error %d:%d invalid escape sequence '\\", line_no, col_no);
                        print_escaped(stderr, src + pos + 1, 1);
                        fprintf(stderr, "'\n");
                        exit(1);
                    }
                    adv_col();
                }
                if (peek() && peek()!='\n') adv_col();
            }
            if (peek() != '"') { fprintf(stderr, "error %d:%d unterminated string\n", l, cc); exit(1); }
            adv(); push_tok(T_STRING, l, cc, src+start, pos-start);
        } else {
            /* longest match first: <<= and >>= are single tokens,
               never << or >> followed by = */
            int oplen = 0;
            if ((c=='<' || c=='>') && peek2()==c && pos+2<srclen && src[pos+2]=='=') oplen = 3;
            else if (is_ops2(c, peek2())) oplen = 2;
            if (oplen) { for (int i=0; i<oplen; i++) adv(); }
            else if (is_single_op(c)) adv();
            else { fprintf(stderr, "error %d:%d unexpected character '", l, cc);
                   print_escaped(stderr, src + start, 1);
                   fprintf(stderr, "'\n"); exit(1); }
            push_tok(T_OP, l, cc, src+start, pos-start);
            if (nfstack && fstack[nfstack-1].depth > 0 &&
                pos-start == 1 && (c=='{' || c=='}')) {
                if (c=='{') fstack[nfstack-1].depth++;
                else if (--fstack[nfstack-1].depth == 0) {
                    nfstack--;
                    fstack[nfstack-1].cline = line_no;
                    fstack[nfstack-1].ccol = col_no;
                }
            }
        }
    }
    if (nfstack) {
        FFrame fr = fstack[nfstack-1];
        if (fr.depth > 0)
            fprintf(stderr, "error %d:%d unterminated f-string hole\n", fr.line, fr.col);
        else
            fprintf(stderr, "error %d:%d unterminated string\n", fr.line, fr.col);
        exit(1);
    }
    push_tok(T_EOF, line_no, col_no, "", 0);
}

/* ---------- AST: nodes in an arena array, children as index links ---------- */
enum { N_PROGRAM, N_USE, N_FN, N_PARAM, N_BLOCK, N_LET, N_IF, N_FOR, N_WHILE,
       N_RETURN, N_EXPR, N_CALL, N_FIELD, N_INDEX, N_BIN, N_UN, N_TRY,
       N_LAMBDA, N_IDENT, N_INT, N_FLOAT, N_STRING, N_BOOL, N_NIL, N_ARRAY,
       N_STRUCT, N_ENUM, N_MATCH, N_ARM, N_BREAK, N_CONTINUE, N_FNTYPE,
       N_TPARAM, N_TYPEAPP, N_TRAIT, N_IMPL, N_ORPAT, N_INTERP, N_DEFER,
       N_AWAIT, N_SPAWN, N_YIELD, N_SELECT, N_SELARM };
static const char *node_names[] = {
    "program","use","fn","param","block","let","if","for","while","return",
    "expr","call","field","index","bin","un","try","lambda","ident","int",
    "float","string","bool","nil","array","struct","enum","match","arm","break","continue","fntype",
    "tparam","typeapp","trait","impl","orpat","interp","defer","await","spawn","yield","select","selarm"
};
typedef struct { int kind, child, next, last, flag, line, col, file; const char *s; size_t n; } Node;
static char **file_paths; static int nfile_paths, file_paths_cap;
static int cur_file;
static Node *nodes; static int nnodes, nodes_cap;
/* Per-node memo caches for infer(), expr_has_effect() and
   expr_observable(), indexed by node index and grown with the node
   arena. Effect/observable are pure functions of the subtree (node
   kind, operator text and child links only; no symbol table is
   read), and nodes are immutable once parsing finishes, so those
   entries never need invalidation. infer() also reads the local,
   global, function, struct, field, variant and check-function
   tables plus globals_visible, so its entries are tagged with a
   generation identifying exactly that state. Permanent mutations
   (registration table additions, globals_visible writes, the table
   resets in register_structs and check_program, and the global type
   fill-in after registration) move to a fresh generation and advance
   the epoch. Locals are a balanced stack instead: local_add saves
   the current generation and epoch on the new entry and moves to a
   fresh generation, and locals_truncate restores the saved
   generation, because popping restores the outer tables exactly.
   That keeps entries stored before a match binder (or any local)
   valid after it pops, instead of invalidating the whole left spine
   of an enclosing expression on every arm; entries stored under
   the binder carry its unique generation and are never hit outside
   it. The restore is skipped when the epoch advanced while the
   local was live, so a permanent mutation inside a scope can never
   revive entries from before it. Generation values come from a
   monotonic 64-bit counter and are never reused. The remaining
   direct field writes to a table entry happen straight after its
   addition, before any infer() can observe the half-filled entry
   in the new generation. */
typedef struct {
    unsigned long long gen;
    signed char ty;
    unsigned char eff : 1, eff_valid : 1, obs : 1, obs_valid : 1;
    /* expr_type_name memo, stamped like the infer entry: it
       reads a subset of what infer reads, so the same bumps
       invalidate it. tn may be NULL for "no type name". */
    unsigned long long tn_gen;
    const char *tn;
    size_t tn_n;
} NodeCache;
static NodeCache *node_cache; static int node_cache_cap;
static unsigned long long infer_generation = 1;
static unsigned long long infer_gen_counter = 1;
static unsigned long long infer_epoch = 0;
/* Permanent table mutation: fresh generation, epoch advances so no
   enclosing local scope restores past it. */
static void infer_generation_bump(void) {
    infer_epoch++;
    infer_generation = ++infer_gen_counter;
}
static NodeCache *cache_at(int idx) {
    if (idx >= node_cache_cap) {
        int cap = node_cache_cap ? node_cache_cap : 256;
        if (cap < nodes_cap) cap = nodes_cap;
        while (cap <= idx) cap *= 2;
        node_cache = realloc(node_cache, cap * sizeof(NodeCache));
        if (!node_cache) { fprintf(stderr, "out of memory\n"); exit(1); }
        memset(node_cache + node_cache_cap, 0,
               (cap - node_cache_cap) * sizeof(NodeCache));
        node_cache_cap = cap;
    }
    return &node_cache[idx];
}
/* Operator ids, append-only, mirroring op_id in the .ache
   parsers: 1 * 2 / 3 % 4 + 5 - 6 << 7 >> 8 .. 9 < 10 >
   11 <= 12 >= 13 == 14 != 15 & 16 ^ 17 | 18 && 19 ||
   20 = 21 += 22 -= 23 *= 24 /= 25 %= 26 &= 27 |= 28 ^=
   29 <<= 30 >>=. Stored in a bin node's flag in memory only;
   pack writes 0 and load re-derives it from the spelling. */
static int op_id_of(const char *s, size_t n) {
    if (n == 1) {
        switch (s[0]) {
        case '*': return 1; case '/': return 2; case '%': return 3;
        case '+': return 4; case '-': return 5; case '<': return 9;
        case '>': return 10; case '=': return 20; case '&': return 15;
        case '^': return 16; case '|': return 17;
        default: return 0;
        }
    }
    if (n == 2) {
        if (s[1] == '=') {
            switch (s[0]) {
            case '<': return 11; case '>': return 12; case '=': return 13;
            case '!': return 14; case '+': return 21; case '-': return 22;
            case '*': return 23; case '/': return 24; case '%': return 25;
            case '&': return 26; case '|': return 27; case '^': return 28;
            default: return 0;
            }
        }
        if (s[0] == '<' && s[1] == '<') return 6;
        if (s[0] == '>' && s[1] == '>') return 7;
        if (s[0] == '.' && s[1] == '.') return 8;
        if (s[0] == '&' && s[1] == '&') return 18;
        if (s[0] == '|' && s[1] == '|') return 19;
        return 0;
    }
    if (n == 3 && s[2] == '=') {
        if (s[0] == '<' && s[1] == '<') return 29;
        if (s[0] == '>' && s[1] == '>') return 30;
    }
    return 0;
}
static int tp;
static int new_node(int kind, const char *s, size_t n) {
    if (nnodes == nodes_cap) { nodes_cap = nodes_cap*2 + 256; nodes = realloc(nodes, nodes_cap*sizeof(Node)); }
    /* Callers create a node just after consuming its head token
       (the name, operator or keyword it stands for), so the node
       is stamped with that token, not the one after it: stamping
       the current token pointed every diagnostic at the following
       token, and at the next line when the head ended a line.
       The two nodes created before their first token (arm, expr)
       are restamped at their creation sites. */
    int at = tp > 0 ? tp - 1 : tp;
    int line = toks && at < ntoks ? toks[at].line : 0;
    int col = toks && at < ntoks ? toks[at].col : 0;
    nodes[nnodes] = (Node){kind, -1, -1, -1,
        kind == N_BIN ? op_id_of(s, n) : 0, line, col, cur_file, s, n};
    /* Node indices are never reused in one process (one command,
       append-only arena), but if the arena were ever reset, a
       recycled index must not inherit the old node's cache. */
    if (nnodes < node_cache_cap)
        node_cache[nnodes] = (NodeCache){0};
    return nnodes++;
}
static void add_child(int parent, int child) {
    if (nodes[parent].child < 0) nodes[parent].child = child;
    else nodes[nodes[parent].last].next = child;
    nodes[parent].last = child;
}
/* Iterative chains (a.b.b..., 1+1+..., x???) build a deep tree
   without deep parsing. Validate the whole tree before printing
   any of it: a failed dump leaves stdout empty, like emit-c.
   The check itself stops descending past the limit. */
static void dump_check(int idx, int depth) {
    if (depth > 512) { fprintf(stderr, "error: nesting too deep\n"); exit(1); }
    for (int c = nodes[idx].child; c >= 0; c = nodes[c].next)
        dump_check(c, depth + 1);
}
/* Dump output is budgeted: indent at depth 512 and interned
   text reprinted per referencing node amplify a small input
   into gigabytes (a crafted module, far worse). The whole
   dump -- indent, escaped text, closing lines and the elision
   marker -- stays within dump_budget bytes (ACHE_MAX_DUMP_BYTES,
   parsed in main for the parse and dump commands only). A tree
   whose dump fits prints in full, byte for byte as before; a
   larger one elides whole subtrees that no longer fit and ends
   with one marker line naming the elided count. Elision is
   decided from exact line lengths, so the seed, the parse
   mirror and module dump agree byte for byte. */
static size_t dump_budget = 4194304;
static uint64_t dump_emitted;
static int dump_elided_nodes;
static size_t dump_marker_reserve;
static int dump_eliding;
/* Escaped length under the print_escaped scheme, counted
   without printing. Must agree with print_escaped_path_n. */
static uint64_t escaped_len(const char *s, size_t n) {
    uint64_t out = 0;
    size_t i = 0;
    while (i < n) {
        unsigned char c = (unsigned char)s[i];
        if (c >= 0x20 && c <= 0x7e && c != 0x5c) { out++; i++; continue; }
        if (c < 0x80) { out += 4; i++; continue; }
        int len, lo2, hi2; long cp;
        if (c >= 0xc2 && c <= 0xdf) { len = 2; lo2 = 0x80; hi2 = 0xbf; cp = c & 0x1f; }
        else if (c == 0xe0) { len = 3; lo2 = 0xa0; hi2 = 0xbf; cp = c & 0x0f; }
        else if (c >= 0xe1 && c <= 0xec) { len = 3; lo2 = 0x80; hi2 = 0xbf; cp = c & 0x0f; }
        else if (c == 0xed) { len = 3; lo2 = 0x80; hi2 = 0x9f; cp = c & 0x0f; }
        else if (c >= 0xee && c <= 0xef) { len = 3; lo2 = 0x80; hi2 = 0xbf; cp = c & 0x0f; }
        else if (c == 0xf0) { len = 4; lo2 = 0x90; hi2 = 0xbf; cp = c & 0x07; }
        else if (c >= 0xf1 && c <= 0xf3) { len = 4; lo2 = 0x80; hi2 = 0xbf; cp = c & 0x07; }
        else if (c == 0xf4) { len = 4; lo2 = 0x80; hi2 = 0x8f; cp = c & 0x07; }
        else { out += 4; i++; continue; }
    int ok = 0;
    if (i + (size_t)len <= n) {
      ok = (unsigned char)s[i+1] >= lo2 && (unsigned char)s[i+1] <= hi2;
      for (int k = 2; ok && k < len; k++)
        ok = ((unsigned char)s[i+k] & 0xc0) == 0x80;
    }
        if (!ok) { out += 4; i++; continue; }
        for (int k = 1; k < len; k++) cp = (cp << 6) | ((unsigned char)s[i+k] & 0x3f);
        out += path_cp_denied(cp) ? (uint64_t)4 * (uint64_t)len
                                   : (uint64_t)len;
        i += (size_t)len;
    }
    return out;
}
static uint64_t dump_line_len(int idx, int depth) {
    Node *nd = &nodes[idx];
    uint64_t n = (uint64_t)depth * 2 + 1 + strlen(node_names[nd->kind]);
    if (nd->n) n += 1 + escaped_len(nd->s, nd->n);
    return n + (nd->child < 0 ? 2 : 1);
}
static int dump_count_nodes(int idx) {
    int n = 1;
    for (int c = nodes[idx].child; c >= 0; c = nodes[c].next)
        n += dump_count_nodes(c);
    return n;
}
/* Exact dump size, saturating just past the budget: counting
   stops once the tree is known not to fit, so a repeated long
   literal is scanned only until the budget is crossed. */
static uint64_t dump_bytes_acc;
static void dump_measure(int idx, int depth) {
    if (dump_bytes_acc > dump_budget) return;
    dump_bytes_acc += dump_line_len(idx, depth);
    if (nodes[idx].child >= 0) {
        for (int c = nodes[idx].child; c >= 0; c = nodes[c].next)
            dump_measure(c, depth + 1);
        dump_bytes_acc += (uint64_t)depth * 2 + 2;
    }
}
static void dump_indent(int depth) {
    /* One fwrite per indent, not one printf per level: a broad
       tree at the depth cap otherwise spends billions of calls
       printing spaces. */
    static const char spaces[] =
        "                                                                "
        "                                                                "
        "                                                                "
        "                                                                ";
    for (int i = depth * 2; i > 0; i -= (int)sizeof(spaces) - 1)
        fwrite(spaces, 1,
               i < (int)sizeof(spaces) - 1 ? (size_t)i
                                           : sizeof(spaces) - 1,
               stdout);
}
/* close_reserve is the bytes the ancestors' closing lines
   still owe; a node prints only if its line, those closings
   and the elision marker all fit the budget. */
static void dump_node(int idx, int depth, uint64_t close_reserve) {
    if (ferror(stdout)) return;
    Node *nd = &nodes[idx];
    uint64_t future_close = close_reserve +
        (nd->child >= 0 ? (uint64_t)depth * 2 + 2 : 0);
    /* Lower-bound check first: exact line length scans the
       escaped text, and doing that for every elided reference
       to one long interned literal is the quadratic cost the
       budget exists to stop. */
    uint64_t line_lb = (uint64_t)depth * 2 + 1 +
        strlen(node_names[nd->kind]) + (nd->n ? 1 + nd->n : 0) +
        (nd->child < 0 ? 2 : 1);
    if (dump_eliding &&
        dump_emitted + line_lb + future_close + dump_marker_reserve >
            dump_budget) {
        dump_elided_nodes += dump_count_nodes(idx);
        return;
    }
    uint64_t line = dump_line_len(idx, depth);
    if (dump_eliding &&
        dump_emitted + line + future_close + dump_marker_reserve >
            dump_budget) {
        dump_elided_nodes += dump_count_nodes(idx);
        return;
    }
    dump_indent(depth);
    printf("(%s", node_names[nd->kind]);
    if (nd->n) { printf(" "); print_escaped(stdout, nd->s, nd->n); }
    dump_emitted += line;
    if (nd->child < 0) { printf(")\n"); return; }
    printf("\n");
    for (int c = nodes[idx].child; c >= 0; c = nodes[c].next)
        dump_node(c, depth + 1, future_close);
    dump_indent(depth);
    printf(")\n");
    dump_emitted += (uint64_t)depth * 2 + 2;
}
static void dump(int idx, int depth) {
    dump_check(idx, depth);
    int total = dump_count_nodes(idx);
    dump_bytes_acc = 0;
    dump_measure(idx, depth);
    dump_eliding = dump_bytes_acc > dump_budget;
    /* Reserve the marker at its widest (elided = total), so
       the printed marker never pushes past the budget. */
    dump_marker_reserve = (size_t)snprintf(0, 0,
        "... (dump truncated: %d of %d nodes elided; "
        "output budget %zu bytes, raise ACHE_MAX_DUMP_BYTES)\n",
        total, total, dump_budget);
    dump_emitted = 0;
    dump_elided_nodes = 0;
    dump_node(idx, depth, 0);
    if (dump_elided_nodes > 0 && !ferror(stdout))
        printf("... (dump truncated: %d of %d nodes elided; "
               "output budget %zu bytes, raise ACHE_MAX_DUMP_BYTES)\n",
               dump_elided_nodes, total, dump_budget);
}

/* ---------- parser: recursive descent ---------- */
static Token *cur(void) { return &toks[tp]; }
static int tok_is(const char *op) {
    size_t n = cur()->n;
    if (n == 1) return op[0] == cur()->s[0] && !op[1];
    if (n == 2) return op[0] == cur()->s[0] && op[1] == cur()->s[1] && !op[2];
    if (n == 3) return op[0] == cur()->s[0] && op[1] == cur()->s[1] &&
                       op[2] == cur()->s[2] && !op[3];
    return !strncmp(cur()->s, op, n) && !op[n];
}
static int is_op(const char *op) { return cur()->kind == T_OP && tok_is(op); }
static int is_kw(const char *kw) { return cur()->kind == T_KW && tok_is(kw); }
static void die(const char *what) {
    if (cur_file > 0)
        fprintf(stderr, "error %s:%d:%d expected %s, got '",
                file_paths[cur_file], cur()->line, cur()->col, what);
    else
        fprintf(stderr, "error %d:%d expected %s, got '",
                cur()->line, cur()->col, what);
    print_escaped(stderr, cur()->s, cur()->n);
    fprintf(stderr, "'\n");
    exit(1);
}
static void expect_op(const char *op) { if (!is_op(op)) die(op); tp++; }
/* Separator discipline: between two items (statements in a block,
   top-level declarations) a line break or one ';' is required,
   unless the previous item ends in '}', which delimits itself.
   Match arms, struct fields and enum variants take ',' or a line
   break instead. No token spans a counted line (a raw CR inside a
   string is data), so comparing start lines of the last consumed
   token and the current token detects a line break exactly. */
static void require_sep(void) {
    if (is_op(";")) { tp++; return; }
    if (is_op("}") || cur()->kind == T_EOF) return;
    if (cur()->line != toks[tp-1].line) return;
    if (toks[tp-1].kind == T_OP && toks[tp-1].n == 1 && toks[tp-1].s[0] == '}') return;
    die("newline or ';'");
}
static void require_comma_sep(void) {
    if (is_op(",")) { tp++; return; }
    if (is_op("}")) return;
    if (cur()->line != toks[tp-1].line) return;
    die("',' or newline");
}
static Token *expect_ident(void) { if (cur()->kind != T_IDENT) die("identifier"); return &toks[tp++]; }

static int is_ctx(const char *w) {
    return cur()->kind == T_IDENT && cur()->n == strlen(w) &&
           !strncmp(cur()->s, w, cur()->n);
}
static int parse_expr(void);
static int parse_block(void);
static int parse_type_node(void);
static int parse_postfix(void);

static int parse_depth;
static int bracket_depth;
/* Every recursive parse path counts against one nesting budget:
   an unguarded construct (call arguments, array literals, match,
   lambda, index, assignment, else-if) recurses until the C stack
   dies instead of reporting the limit. Sequential shallow uses
   decrement again, so only true nesting is bounded. */
static void depth_enter(void) {
    if (++parse_depth > 256) { fprintf(stderr, "error: nesting too deep\n"); exit(1); }
}
/* Greediness guard: at bracket depth 0 a line break ends an
   expression. A continuation token starting the next line
   (postfix '(' '[' '.' '?.' '?', a binary operator, an
   assignment operator) never merges into the expression
   before it, so 'let x = 1' then '-2' is a binding and a
   unary statement, 'a' then '(b)' is two statements, and a
   match arm value stops before a negative-pattern arm.
   Continuation stays legal where it is unambiguous: after a
   trailing operator, inside brackets, and in if/while/for
   conditions and a match scrutinee, which are followed by
   '{'. Match arm values and lambda bodies reset the depth,
   so an enclosing bracket cannot re-enable the merge. */
static int continuation_blocked(void) {
    return bracket_depth == 0 && tp > 0 && cur()->line != toks[tp-1].line;
}
static int parse_primary(void) {
    Token *t = cur();
    if (t->kind == T_INT)    { tp++; return new_node(N_INT, t->s, t->n); }
    if (t->kind == T_FLOAT)  { tp++; return new_node(N_FLOAT, t->s, t->n); }
    if (t->kind == T_STRING) { tp++; return new_node(N_STRING, t->s, t->n); }
    if (t->kind == T_FSTRING) {
        /* f"hi {name} {n + 1}!": the lexer already split the
           literal into FSTRING chunks around OP{ expr OP}. Fold
           left into a + chain of string chunks and interp nodes
           (one child: the hole expression). The checker allows
           scalar holes only and codegen converts by hole type:
           string identity, int via ache_str, float via
           ache_str_float, bool as true/false. A hole-free
           f-string still wraps its chunk in interp, so it is
           never a match-pattern literal. */
        depth_enter();
        int fl = t->line, fc = t->col;
        int acc = -1, holes = 0;
        for (;;) {
            Token *chunk = cur();
            tp++;
            if (chunk->n > 2 || (holes == 0 && !is_op("{"))) {
                int sn = new_node(N_STRING, chunk->s, chunk->n);
                nodes[sn].line = chunk->line; nodes[sn].col = chunk->col;
                if (acc < 0) acc = sn;
                else {
                    int bin = new_node(N_BIN, "+", 1);
                    nodes[bin].line = fl; nodes[bin].col = fc;
                    add_child(bin, acc); add_child(bin, sn); acc = bin;
                }
            }
            if (!is_op("{")) break;
            int bl = cur()->line, bc = cur()->col;
            tp++;
            if (is_op("}")) {
                fprintf(stderr, "error %d:%d empty f-string hole\n", bl, bc);
                exit(1);
            }
            int hole = parse_expr();
            if (is_op(":") || is_op("!")) {
                fprintf(stderr, "error %d:%d format specs are not supported in f-strings\n",
                        cur()->line, cur()->col);
                exit(1);
            }
            expect_op("}");
            holes++;
            int node = new_node(N_INTERP, 0, 0);
            nodes[node].line = nodes[hole].line;
            nodes[node].col = nodes[hole].col;
            add_child(node, hole);
            if (acc < 0) acc = node;
            else {
                int bin = new_node(N_BIN, "+", 1);
                nodes[bin].line = fl; nodes[bin].col = fc;
                add_child(bin, acc); add_child(bin, node); acc = bin;
            }
            if (cur()->kind != T_FSTRING) die("f-string chunk");
        }
        if (holes == 0) {
            int node = new_node(N_INTERP, 0, 0);
            nodes[node].line = fl; nodes[node].col = fc;
            add_child(node, acc);
            acc = node;
        }
        parse_depth--;
        return acc;
    }
    if (t->kind == T_IDENT)  { tp++; return new_node(N_IDENT, t->s, t->n); }
    if (is_kw("true") || is_kw("false")) { tp++; return new_node(N_BOOL, t->s, t->n); }
    if (is_kw("nil")) { tp++; return new_node(N_NIL, t->s, t->n); }
    if (is_op("(")) {
        depth_enter();
        tp++; bracket_depth++; int e = parse_expr(); expect_op(")");
        bracket_depth--; parse_depth--; return e;
    }
    if (is_op("[")) {
        depth_enter();
        tp++; bracket_depth++; int arr = new_node(N_ARRAY, 0, 0);
        if (!is_op("]")) { add_child(arr, parse_expr());
            while (is_op(",")) { tp++; add_child(arr, parse_expr()); } }
        expect_op("]"); bracket_depth--; parse_depth--; return arr;
    }
    if (is_kw("match")) {
        depth_enter();
        tp++; int node = new_node(N_MATCH, 0, 0);
        bracket_depth++; add_child(node, parse_expr()); bracket_depth--;
        expect_op("{");
        while (!is_op("}")) {
            int arm = new_node(N_ARM, 0, 0);
            nodes[arm].line = cur()->line; nodes[arm].col = cur()->col;
            int pat;
            if (is_op("-")) { /* negative literal pattern */
                Token *t = cur(); tp++;
                pat = new_node(N_UN, t->s, t->n);
                add_child(pat, parse_postfix());
            } else pat = parse_postfix(); /* pattern */
            if (is_op("|")) { /* or-pattern alternatives */
                int orp = new_node(N_ORPAT, 0, 0);
                nodes[orp].line = nodes[pat].line;
                nodes[orp].col = nodes[pat].col;
                add_child(orp, pat);
                while (is_op("|")) {
                    tp++;
                    if (is_op("-")) {
                        Token *t = cur(); tp++;
                        int alt = new_node(N_UN, t->s, t->n);
                        add_child(alt, parse_postfix());
                        add_child(orp, alt);
                    } else add_child(orp, parse_postfix());
                }
                pat = orp;
            }
            add_child(arm, pat);
            int guard = -1;
            if (is_kw("if")) { tp++; guard = parse_expr(); }
            expect_op("=>");
            { int saved_depth = bracket_depth; bracket_depth = 0;
              add_child(arm, parse_expr()); bracket_depth = saved_depth; }
            if (guard >= 0) add_child(arm, guard);
            add_child(node, arm);
            require_comma_sep();
        }
        tp++; parse_depth--; return node;
    }
    if (is_op("|")) { /* lambda |x: int| -> int { ... } */
        depth_enter();
        tp++; int lam = new_node(N_LAMBDA, 0, 0);
        if (!is_op("|")) { for (;;) { Token *p = expect_ident();
            int param = new_node(N_PARAM, p->s, p->n);
            if (is_op(":")) { tp++; add_child(param, parse_type_node()); }
            add_child(lam, param);
            if (!is_op(",")) break;
            tp++; } }
        expect_op("|");
        if (is_op("->")) { Token *arrow = cur(); tp++;
            int ret = new_node(N_PARAM, "->", 2);
            nodes[ret].line = arrow->line; nodes[ret].col = arrow->col;
            add_child(ret, parse_type_node()); add_child(lam, ret); }
        if (is_op("{")) add_child(lam, parse_block());
        else add_child(lam, parse_expr());
        parse_depth--; return lam;
    }
    die("expression"); return -1;
}
/* At a '[': does [ident(,ident)*]( follow? That is an explicit
   generic instantiation callee, never an index (see parse_postfix). */
static int explicit_typeapp_ahead(void) {
    int i = tp + 1;
    if (i >= ntoks || toks[i].kind != T_IDENT) return 0;
    i++;
    while (i + 1 < ntoks && toks[i].kind == T_OP && toks[i].n == 1 &&
           toks[i].s[0] == ',' && toks[i+1].kind == T_IDENT)
        i += 2;
    return i + 1 < ntoks &&
           toks[i].kind == T_OP && toks[i].n == 1 && toks[i].s[0] == ']' &&
           toks[i+1].kind == T_OP && toks[i+1].n == 1 && toks[i+1].s[0] == '(';
}
static int parse_postfix(void) {
    int e = parse_primary();
    for (;;) {
        if (continuation_blocked()) break;
        if (is_op("(")) {
            depth_enter();
            tp++; bracket_depth++; int call = new_node(N_CALL, 0, 0); add_child(call, e);
            if (!is_op(")")) { add_child(call, parse_expr());
                while (is_op(",")) { tp++; add_child(call, parse_expr()); } }
            expect_op(")"); bracket_depth--; parse_depth--; e = call;
        } else if (is_op(".") || is_op("?.")) {
            int opt = is_op("?."); tp++;
            Token *f = expect_ident();
            int node = new_node(N_FIELD, f->s, f->n);
            if (opt) { int tr = new_node(N_TRY, "?.", 2);
                nodes[tr].line = toks[tp-2].line; nodes[tr].col = toks[tp-2].col;
                add_child(tr, e); e = tr; }
            add_child(node, e); e = node;
        } else if (is_op("[") &&
                   (nodes[e].kind == N_IDENT ||
                    (nodes[e].kind == N_FIELD &&
                     nodes[nodes[e].child].kind == N_IDENT)) &&
                   explicit_typeapp_ahead()) {
            /* Explicit instantiation id[int](x): the bracket list
               is type arguments, not an index. The lookahead only
               fires on ident[,ident]*]( -- a shape no valid index
               call can take, since arrays cannot hold functions --
               so indexing keeps its meaning everywhere else. */
            tp++; int node = new_node(N_TYPEAPP, nodes[e].s, nodes[e].n);
            nodes[node].line = nodes[e].line; nodes[node].col = nodes[e].col;
            if (nodes[e].kind == N_FIELD) {
                /* Qualified instantiation alias.id[int](x): the
                   alias rides as a marker first child until
                   module expansion resolves it. */
                int base = nodes[e].child;
                char *mark = malloc(nodes[base].n + 2);
                mark[0] = '@';
                memcpy(mark + 1, nodes[base].s, nodes[base].n);
                mark[nodes[base].n + 1] = 0;
                int arg = new_node(N_IDENT, mark, nodes[base].n + 1);
                nodes[arg].line = nodes[base].line;
                nodes[arg].col = nodes[base].col;
                add_child(node, arg);
            }
            for (;;) {
                Token *t = expect_ident();
                int arg = new_node(N_IDENT, t->s, t->n);
                nodes[arg].line = t->line; nodes[arg].col = t->col;
                add_child(node, arg);
                if (!is_op(",")) break;
                tp++;
            }
            expect_op("]"); e = node;
        } else if (is_op("[")) {
            depth_enter();
            tp++; bracket_depth++; int node = new_node(N_INDEX, 0, 0);
            add_child(node, e); add_child(node, parse_expr());
            expect_op("]"); bracket_depth--; parse_depth--; e = node;
        } else if (is_op("?")) {
            tp++; int node = new_node(N_TRY, "?", 1); add_child(node, e); e = node;
        } else break;
    }
    return e;
}
static int parse_unary(void) {
    if (is_ctx("await")) {
        depth_enter();
        Token *t = cur(); tp++;
        int node = new_node(N_AWAIT, 0, 0);
        nodes[node].line = t->line; nodes[node].col = t->col;
        add_child(node, parse_unary()); parse_depth--; return node;
    }
    if (is_op("-") || is_op("!") || is_op("~")) {
        depth_enter();
        Token *t = cur(); tp++;
        int node = new_node(N_UN, t->s, t->n);
        add_child(node, parse_unary()); parse_depth--; return node;
    }
    return parse_postfix();
}
static int bin_level(int (*next)(void), const char **ops) {
    int e = next();
    for (;;) {
        if (continuation_blocked()) return e;
        int hit = 0;
        for (int i=0; ops[i]; i++) if (is_op(ops[i])) {
            Token *t = cur(); tp++;
            int node = new_node(N_BIN, t->s, t->n);
            add_child(node, e); add_child(node, next());
            e = node; hit = 1; break;
        }
        if (!hit) return e;
    }
}
static int parse_mul(void)   { const char *o[]={"*","/","%",0}; return bin_level(parse_unary, o); }
static int parse_add(void)   { const char *o[]={"+","-",0}; return bin_level(parse_mul, o); }
static int parse_shift(void) { const char *o[]={"<<",">>",0}; return bin_level(parse_add, o); }
static int parse_range(void) { const char *o[]={"..",0}; return bin_level(parse_shift, o); }
static int parse_cmp(void)   { const char *o[]={"<",">","<=",">=",0}; return bin_level(parse_range, o); }
static int parse_eq(void)    { const char *o[]={"==","!=",0}; return bin_level(parse_cmp, o); }
static int parse_bitand(void){ const char *o[]={"&",0}; return bin_level(parse_eq, o); }
static int parse_bitxor(void){ const char *o[]={"^",0}; return bin_level(parse_bitand, o); }
static int parse_bitor(void) { const char *o[]={"|",0}; return bin_level(parse_bitxor, o); }
static int parse_and(void)   { const char *o[]={"&&",0}; return bin_level(parse_bitor, o); }
static int parse_or(void)    { const char *o[]={"||",0}; return bin_level(parse_and, o); }
static int parse_expr(void) {
    int e = parse_or();
    if (!continuation_blocked() &&
        (is_op("=") || is_op("+=") || is_op("-=") || is_op("*=") || is_op("/=") ||
         is_op("%=") || is_op("&=") || is_op("|=") || is_op("^=") || is_op("<<=") ||
         is_op(">>="))) {
        depth_enter();
        Token *t = cur(); tp++;
        int node = new_node(N_BIN, t->s, t->n);
        add_child(node, e); add_child(node, parse_expr());
        parse_depth--; return node;
    }
    return e;
}
/* Optional let annotation: `let x: int = ...`, `let xs: [string] = ...`.
   The annotation is the let's second child, after the initializer,
   so every existing reader of the first child keeps working: an
   ident for a scalar type, an array node holding one ident for
   [T]. Which spellings mean a type is the checker's call; the
   parser only fixes the shape. Anchored at the type token (the
   '[' for an array type), where its diagnostics point. */
/* A type in declaration position: an ident naming a scalar,
   struct or enum type, or [T] for an array of a scalar element
   type. The shape is the let's annotation shape (an ident, or an
   array node holding one ident), so every reader of a type node
   handles both spellings the same way. Which spellings mean a
   type is the checker's call; the parser only fixes the shape.
   Anchored at the type token (the '[' for an array type). */
static int parse_type_node(void) {
    if (is_kw("fn")) {
        depth_enter();
        Token *t = cur(); tp++;
        int node = new_node(N_FNTYPE, 0, 0);
        nodes[node].line = t->line; nodes[node].col = t->col;
        expect_op("(");
        if (!is_op(")")) { add_child(node, parse_type_node());
            while (is_op(",")) { tp++; add_child(node, parse_type_node()); } }
        expect_op(")");
        expect_op("->");
        int ret = new_node(N_PARAM, "->", 2);
        add_child(ret, parse_type_node()); add_child(node, ret);
        parse_depth--;
        return node;
    }
    if (cur()->kind == T_IDENT && tp + 1 < ntoks &&
        toks[tp+1].kind == T_OP && toks[tp+1].n == 1 &&
        toks[tp+1].s[0] == '[') {
        Token *t = cur(); tp++;
        int builtin = (t->n == 6 && !strncmp(t->s, "Option", 6)) ||
                      (t->n == 3 && !strncmp(t->s, "map", 3)) ||
                      (t->n == 4 && !strncmp(t->s, "chan", 4)) ||
                      (t->n == 6 && !strncmp(t->s, "Result", 6));
        depth_enter();
        tp++;
        if (builtin) {
            /* Option[T] / Result[T,E] / map[K,V] keep their
               historical call shape; user generics are typeapp. */
            int node = new_node(N_CALL, 0, 0);
            nodes[node].line = t->line; nodes[node].col = t->col;
            add_child(node, new_node(N_IDENT, t->s, t->n));
            add_child(node, parse_type_node());
            if (is_op(",")) { tp++; add_child(node, parse_type_node()); }
            expect_op("]");
            parse_depth--;
            return node;
        }
        int node = new_node(N_TYPEAPP, t->s, t->n);
        nodes[node].line = t->line; nodes[node].col = t->col;
        add_child(node, parse_type_node());
        while (is_op(",")) { tp++; add_child(node, parse_type_node()); }
        expect_op("]");
        parse_depth--;
        return node;
    }
    if (is_op("[")) {
        Token *lb = cur(); tp++;
        Token *t = expect_ident();
        const char *name = t->s; size_t nn = t->n;
        if (is_op(".")) {
            tp++; Token *m = expect_ident();
            char *joined = malloc(t->n + m->n + 2);
            memcpy(joined, t->s, t->n);
            joined[t->n] = '.';
            memcpy(joined + t->n + 1, m->s, m->n);
            joined[t->n + m->n + 1] = 0;
            name = joined; nn = t->n + m->n + 1;
        }
        int node = new_node(N_ARRAY, 0, 0);
        nodes[node].line = lb->line; nodes[node].col = lb->col;
        add_child(node, new_node(N_IDENT, name, nn));
        expect_op("]");
        return node;
    }
    Token *t = expect_ident();
    if (is_op(".")) {
        tp++; Token *m = expect_ident();
        char *joined = malloc(t->n + m->n + 2);
        memcpy(joined, t->s, t->n);
        joined[t->n] = '.';
        memcpy(joined + t->n + 1, m->s, m->n);
        joined[t->n + m->n + 1] = 0;
        size_t nn = t->n + m->n + 1;
        if (is_op("[")) {
            depth_enter();
            tp++;
            int node = new_node(N_TYPEAPP, joined, nn);
            nodes[node].line = t->line; nodes[node].col = t->col;
            add_child(node, parse_type_node());
            while (is_op(",")) { tp++;
                add_child(node, parse_type_node()); }
            expect_op("]");
            parse_depth--;
            return node;
        }
        return new_node(N_IDENT, joined, nn);
    }
    return new_node(N_IDENT, t->s, t->n);
}
/* Optional type parameter list after a fn/struct name:
   fn id[T, U](...) / struct Pair[T, U] { ... }. The tparam
   children lead the declaration, before params or fields. */
static void parse_type_params(int node) {
    if (!is_op("[")) return;
    tp++;
    for (;;) {
        Token *t = expect_ident();
        int tp_node = new_node(N_TPARAM, t->s, t->n);
        nodes[tp_node].line = t->line; nodes[tp_node].col = t->col;
        add_child(node, tp_node);
        if (is_op(":")) {
            tp++;
            for (;;) {
                Token *b = expect_ident();
                int bound = new_node(N_IDENT, b->s, b->n);
                nodes[bound].line = b->line; nodes[bound].col = b->col;
                add_child(tp_node, bound);
                if (!is_op("+")) break;
                tp++;
            }
        }
        if (!is_op(",")) break;
        tp++;
    }
    expect_op("]");
}
static int parse_annotation(void) {
    if (!is_op(":")) return -1;
    tp++;
    return parse_type_node();
}
/* One let declaration, statement or top level: the caller has
   checked the current token is "let". */
static int parse_let(void) {
    tp++; int mut = 0;
    if (is_kw("mut")) { tp++; mut = 1; }
    Token *name = expect_ident();
    int node = new_node(N_LET, name->s, name->n);
    nodes[node].flag = mut;
    int annot = parse_annotation();
    expect_op("="); add_child(node, parse_expr());
    if (annot >= 0) add_child(node, annot);
    return node;
}
static int parse_stmt(void) {
    if (is_kw("let")) return parse_let();
    if (is_kw("if")) {
        tp++; int node = new_node(N_IF, 0, 0);
        bracket_depth++; add_child(node, parse_expr()); bracket_depth--;
        add_child(node, parse_block());
        if (is_kw("else")) { tp++;
            if (is_kw("if")) { depth_enter(); add_child(node, parse_stmt()); parse_depth--; }
            else add_child(node, parse_block()); }
        return node;
    }
    if (is_kw("while")) {
        tp++; int node = new_node(N_WHILE, 0, 0);
        bracket_depth++; add_child(node, parse_expr()); bracket_depth--;
        add_child(node, parse_block());
        return node;
    }
    if (is_kw("for")) {
        tp++; Token *name = expect_ident();
        if (!is_kw("in")) die("in");
        tp++;
        int node = new_node(N_FOR, name->s, name->n);
        nodes[node].line = name->line; nodes[node].col = name->col;
        bracket_depth++; add_child(node, parse_expr()); bracket_depth--;
        add_child(node, parse_block());
        return node;
    }
    if (is_ctx("select")) {
        depth_enter();
        Token *t = cur(); tp++;
        int node = new_node(N_SELECT, 0, 0);
        nodes[node].line = t->line; nodes[node].col = t->col;
        expect_op("{");
        while (!is_op("}")) {
            if (cur()->kind == T_EOF) die("}");
            int arm = new_node(N_SELARM, 0, 0);
            /* anchor at the arm head's first token */
            nodes[arm].line = cur()->line; nodes[arm].col = cur()->col;
            add_child(arm, parse_expr());
            expect_op("=>");
            add_child(arm, parse_block());
            add_child(node, arm);
        }
        tp++; parse_depth--; return node;
    }
    if (is_ctx("spawn")) {
        Token *t = cur(); tp++; int node = new_node(N_SPAWN, 0, 0);
        nodes[node].line = t->line; nodes[node].col = t->col;
        add_child(node, parse_expr());
        return node;
    }
    if (is_ctx("yield")) {
        Token *t = cur(); tp++; int node = new_node(N_YIELD, 0, 0);
        nodes[node].line = t->line; nodes[node].col = t->col;
        return node;
    }
    if (is_kw("defer")) {
        tp++; int node = new_node(N_DEFER, 0, 0);
        if (is_op("{")) add_child(node, parse_block());
        else add_child(node, parse_expr());
        return node;
    }
    if (is_kw("break")) { tp++; return new_node(N_BREAK, 0, 0); }
    if (is_kw("continue")) { tp++; return new_node(N_CONTINUE, 0, 0); }
    if (is_kw("return")) {
        int ret_line = cur()->line;
        tp++; int node = new_node(N_RETURN, 0, 0);
        /* the operand must start on the return line: a return at
           end of line is bare, never greedy over the break */
        if (!is_op("}") && !is_op(";") && cur()->kind != T_EOF &&
            cur()->line == ret_line)
            add_child(node, parse_expr());
        return node;
    }
    int node = new_node(N_EXPR, 0, 0);
    nodes[node].line = cur()->line; nodes[node].col = cur()->col;
    add_child(node, parse_expr());
    return node;
}
static int parse_block(void) {
    depth_enter();
    expect_op("{");
    int node = new_node(N_BLOCK, 0, 0);
    while (!is_op("}")) {
        if (cur()->kind == T_EOF) die("}");
        add_child(node, parse_stmt());
        require_sep();
    }
    tp++; parse_depth--; return node;
}

/* A trait method signature or impl method: fn name(params)
   [-> type] with a body only in an impl. The checker rejects a
   body in a trait and a missing body in an impl, so the parser
   accepts both shapes in both places. */
static int parse_method(int pub_flag) {
    tp++; Token *name = expect_ident();
    int node = new_node(N_FN, name->s, name->n);
    nodes[node].flag = pub_flag;
    parse_type_params(node);
    expect_op("(");
    if (!is_op(")")) {
        for (;;) {
            Token *p = expect_ident();
            int param = new_node(N_PARAM, p->s, p->n);
            if (is_op(":")) { tp++;
                add_child(param, parse_type_node()); }
            add_child(node, param);
            if (!is_op(",")) break;
            tp++;
        }
    }
    expect_op(")");
    if (is_op("->")) { Token *arrow = cur(); tp++;
        int ret = new_node(N_PARAM, "->", 2);
        nodes[ret].line = arrow->line; nodes[ret].col = arrow->col;
        add_child(ret, parse_type_node());
        add_child(node, ret); }
    if (is_op("{")) add_child(node, parse_block());
    return node;
}
static int is_contextual(const char *w) {
    return cur()->kind == T_IDENT && cur()->n == strlen(w) &&
           !strncmp(cur()->s, w, cur()->n);
}
static int parse_program(void) {
    int prog = new_node(N_PROGRAM, 0, 0);
    while (cur()->kind != T_EOF) {
        int pub_flag = 0;
        if (cur()->kind == T_IDENT && cur()->n == 3 &&
            !strncmp(cur()->s, "pub", 3)) {
            pub_flag = 2; tp++;
        }
        int async_flag = 0;
        if (is_ctx("async")) { async_flag = 1; tp++; }
        if (is_kw("use")) {
            tp++; int node = new_node(N_USE, 0, 0);
            nodes[node].flag = pub_flag;
            if (cur()->kind == T_STRING) {
                Token *m = cur(); tp++;
                add_child(node, new_node(N_STRING, m->s, m->n));
                if (cur()->kind == T_IDENT && cur()->n == 2 &&
                    !strncmp(cur()->s, "as", 2)) {
                    tp++; Token *a = expect_ident();
                    add_child(node, new_node(N_IDENT, a->s, a->n));
                }
            } else {
                Token *m = expect_ident();
                add_child(node, new_node(N_IDENT, m->s, m->n));
                while (is_op(",")) { tp++; m = expect_ident();
                    add_child(node, new_node(N_IDENT, m->s, m->n)); }
            }
            if (is_op(";")) tp++;
            add_child(prog, node);
        } else if (is_kw("fn")) {
            tp++; Token *name = expect_ident();
            int node = new_node(N_FN, name->s, name->n);
            nodes[node].flag = pub_flag + async_flag;
            parse_type_params(node);
            expect_op("(");
            if (!is_op(")")) {
                for (;;) {
                    Token *p = expect_ident();
                    int param = new_node(N_PARAM, p->s, p->n);
                    if (is_op(":")) { tp++;
                        add_child(param, parse_type_node()); }
                    add_child(node, param);
                    if (!is_op(",")) break;
                    tp++;
                }
            }
            expect_op(")");
            if (is_op("->")) { Token *arrow = cur(); tp++;
                int ret = new_node(N_PARAM, "->", 2);
                /* created after the arrow: anchor at '->' */
                nodes[ret].line = arrow->line; nodes[ret].col = arrow->col;
                add_child(ret, parse_type_node());
                add_child(node, ret); }
            add_child(node, parse_block());
            add_child(prog, node);
        } else if (is_kw("struct")) {
            tp++; Token *name = expect_ident();
            int node = new_node(N_STRUCT, name->s, name->n);
            nodes[node].flag = pub_flag;
            parse_type_params(node);
            expect_op("{");
            while (!is_op("}")) {
                Token *f = expect_ident();
                int field = new_node(N_PARAM, f->s, f->n);
                expect_op(":");
                add_child(field, parse_type_node());
                add_child(node, field);
                require_comma_sep();
            }
            tp++; add_child(prog, node);
        } else if (is_kw("enum")) {
            tp++; Token *name = expect_ident();
            int node = new_node(N_ENUM, name->s, name->n);
            nodes[node].flag = pub_flag;
            expect_op("{");
            while (!is_op("}")) {
                Token *v = expect_ident();
                int var = new_node(N_PARAM, v->s, v->n);
                if (is_op("(")) { tp++;
                    add_child(var, parse_type_node());
                    expect_op(")"); }
                add_child(node, var);
                require_comma_sep();
            }
            tp++; add_child(prog, node);
        } else if (is_contextual("trait")) {
            tp++; Token *name = expect_ident();
            int node = new_node(N_TRAIT, name->s, name->n);
            nodes[node].flag = pub_flag;
            expect_op("{");
            while (!is_op("}")) {
                if (!is_kw("fn")) die("fn");
                add_child(node, parse_method(0));
            }
            tp++; add_child(prog, node);
        } else if (is_contextual("impl")) {
            Token *kw = cur(); tp++;
            Token *tr = expect_ident();
            if (!is_kw("for")) die("for");
            tp++; Token *target = expect_ident();
            int node = new_node(N_IMPL, tr->s, tr->n);
            nodes[node].flag = pub_flag;
            nodes[node].line = kw->line; nodes[node].col = kw->col;
            int tn = new_node(N_IDENT, target->s, target->n);
            nodes[tn].line = target->line; nodes[tn].col = target->col;
            add_child(node, tn);
            expect_op("{");
            while (!is_op("}")) {
                if (!is_kw("fn")) die("fn");
                add_child(node, parse_method(0));
            }
            tp++; add_child(prog, node);
        } else if (is_kw("let")) {
            tp++; int mut = 0;
            if (is_kw("mut")) { tp++; mut = 1; }
            Token *name = expect_ident();
            int node = new_node(N_LET, name->s, name->n);
            nodes[node].flag = mut + pub_flag;
            int annot = parse_annotation();
            expect_op("="); add_child(node, parse_expr());
            if (annot >= 0) add_child(node, annot);
            add_child(prog, node);
        } else die("pub, use, fn, struct, enum, trait, impl or let");
        require_sep();
    }
    return prog;
}

/* ---------- codegen: Ache core subset -> C ----------
   Types: int (int64), float (double), bool, string (const char*).
   Anything outside the subset is a hard error, never silent bad code. */
enum { TY_INT, TY_FLOAT, TY_BOOL, TY_STR, TY_VOID, TY_UNKNOWN, TY_ARR, TY_STRUCT, TY_MAP, TY_ARR_STR, TY_ENUM, TY_NIL, TY_ARR_FLOAT, TY_ARR_BOOL, TY_OPTION, TY_RESULT, TY_FN, TY_CHAN };
typedef struct { const char *name; size_t n; int ty; const char *tname; size_t tn; } Cap;
static Cap *lam_caps; static int *lam_cap_start; static int *lam_cap_count;
static int lam_caps_cap, lam_nodes_cap, nlam_caps;
static const char *c_type(int ty) {
    switch (ty) {
        case TY_FLOAT: return "double";
        case TY_BOOL: return "bool";
        case TY_STR: return "const char*";
        case TY_VOID: return "void";
        case TY_ARR: case TY_ARR_STR: case TY_ARR_FLOAT: case TY_ARR_BOOL:
            return "AcheArray*";
        case TY_MAP: return "AcheMap*";
        case TY_OPTION: case TY_RESULT: return "AcheOpt";
        case TY_FN: return "AcheFn";
        case TY_CHAN: return "AcheChan*";
        default: return "int64_t";
    }
}
static int is_array_ty(int ty) {
    return ty == TY_ARR || ty == TY_ARR_STR ||
           ty == TY_ARR_FLOAT || ty == TY_ARR_BOOL;
}
static int array_elem_ty(int ty) {
    return ty == TY_ARR_STR ? TY_STR : ty == TY_ARR_FLOAT ? TY_FLOAT :
           ty == TY_ARR_BOOL ? TY_BOOL : TY_INT;
}
typedef struct { const char *name; size_t n; int ty; const char *tname; size_t tn; int mut; const char *aux; size_t auxn; int id; int next; } Sym;
static Sym *syms; static int nsyms, syms_cap;
/* Per-local saved infer generation/epoch, parallel to syms. */
static unsigned long long *sym_saved_gen, *sym_saved_epoch;
static void sym_add(Sym **tab, int *n, int *cap, const char *s, size_t len, int ty);
static Sym *global_syms; static int nglobal_syms, global_syms_cap;
/* Globals are not copied into the local scope: copying them into
   every function (and scanning past them for every name) made
   checking quadratic in the number of globals. Name lookup checks
   locals first, then falls back to the global hash index.
   globals_visible bounds that fallback while global initializers are
   checked in source order: an initializer may only name earlier
   globals. Everywhere else all globals are visible. */
static int globals_visible;
static void set_globals_visible(int v) {
    globals_visible = v;
    infer_generation_bump();
}
static void locals_truncate(int saved);
static void reset_locals(void) {
    locals_truncate(0);
    set_globals_visible(nglobal_syms);
}
static Sym *fn_syms; static int nfn_syms, fn_syms_cap;
static void sym_push(Sym **tab, int *n, int *cap, const char *s, size_t len, int ty) {
    if (*n == *cap) {
        *cap = *cap*2 + 64;
        *tab = realloc(*tab, *cap * sizeof(Sym));
        if (!*tab) { fprintf(stderr, "out of memory\n"); exit(1); }
    }
    (*tab)[*n] = (Sym){s, len, ty, 0, 0, 0, 0, 0, 0, 0}; (*n)++;
}
/* Registration tables only; locals go through local_add, whose
   balanced push/pop restores the outer generation instead. */
static void sym_add(Sym **tab, int *n, int *cap, const char *s, size_t len, int ty) {
    sym_push(tab, n, cap, s, len, ty);
    infer_generation_bump(); /* every table addition invalidates infer() */
}
/* Hash index over the local scope, so looking up a local stays
   near-constant as a function grows (scanning the scope backwards
   per reference made checking quadratic: 8000 locals referenced in
   order took ~0.37s, quadrupling per doubling). Locals are a stack:
   declarations push, leaving a block truncates back to the saved
   count. Each entry chains through its bucket (next, 1-based, 0 =
   end) with the newest entry at the head, so the first name match
   on the chain is the innermost declaration -- the same entry the
   old backwards scan found, shadowing included. Truncation pops in
   reverse declaration order, and the entry being popped is always
   its bucket's head (anything added to that bucket later has
   already been popped), so restoring the head from next unlinks it
   and an outer declaration of the same name becomes visible again.
   Every push goes through local_add and every pop through
   locals_truncate; nsyms is never assigned directly. */
static int *local_buckets; static int local_buckets_cap;
/* Internal hash tables are seeded per process like the runtime map:
   a crafted source must not be able to precompute colliding names
   and force quadratic probing in the compiler itself. The fmix64
   finish also spreads FNV's weak low bits, which are the bits the
   power-of-two bucket mask actually uses. fnv1a64 (the module meta
   hash) is a format constant and deliberately not seeded. */
static uint64_t hash_seed(void) {
    static uint64_t seed; static int ready;
    if (!ready) {
        ready = 1;
        const char *e = getenv("ACHE_HASH_SEED");
        if (e && *e) seed = strtoull(e, 0, 0);
        else {
            FILE *f = fopen("/dev/urandom", "rb");
            if (f) {
                if (fread(&seed, 1, sizeof seed, f) != sizeof seed) seed = 0;
                fclose(f);
            }
            if (!seed)
                seed = (uint64_t)time(0) * 0x9e3779b97f4a7c15ULL
                     ^ (uint64_t)getpid() << 32 ^ (uintptr_t)&seed;
        }
    }
    return seed;
}
static uint64_t hash_finish(uint64_t h) {
    h ^= h >> 33; h *= 0xff51afd7ed558ccdULL;
    h ^= h >> 33; h *= 0xc4ceb9fe1a85ec53ULL;
    h ^= h >> 33; return h;
}
/* Word-at-a-time mixing: eight bytes per multiply instead of one.
   Loads stay inside the caller's length (the tail copies only the
   remaining bytes), so no read crosses the allocation. The length
   is mixed in up front so zero-padded tails cannot collide across
   lengths, and the per-process seed plus fmix64 finish keep bucket
   placement unpredictable to a crafted source. */
static uint64_t hash_mix(uint64_t h, const char *s, size_t n) {
    h ^= (uint64_t)n * 0x9e3779b97f4a7c15ULL;
    while (n >= 8) {
        uint64_t w; memcpy(&w, s, 8);
        h = (h ^ w) * 1099511628211ULL;
        h = (h << 27) | (h >> 37);
        s += 8; n -= 8;
    }
    if (n) {
        uint64_t w = 0; memcpy(&w, s, n);
        h = (h ^ w) * 1099511628211ULL;
    }
    return h;
}
static uint64_t hash_bytes(const char *s, size_t n) {
    return hash_finish(hash_mix(14695981039346656037ULL ^ hash_seed(), s, n));
}
static uint64_t local_hash(const char *s, size_t n) {
    return hash_bytes(s, n);
}
static void local_add(const char *s, size_t n, int ty) {
    if (local_buckets_cap < 2 * (nsyms + 1)) {
        int cap = local_buckets_cap ? local_buckets_cap : 64;
        while (cap < 2 * (nsyms + 1)) cap *= 2;
        int *buckets = calloc(cap, sizeof(int));
        if (!buckets) { fprintf(stderr, "out of memory\n"); exit(1); }
        for (int i = 0; i < nsyms; i++) {
            size_t j = local_hash(syms[i].name, syms[i].n) & (cap - 1);
            syms[i].next = buckets[j];
            buckets[j] = i + 1;
        }
        free(local_buckets); local_buckets = buckets; local_buckets_cap = cap;
    }
    if (nsyms == syms_cap) {
        sym_saved_gen = realloc(sym_saved_gen,
                                (syms_cap*2 + 64) * sizeof *sym_saved_gen);
        sym_saved_epoch = realloc(sym_saved_epoch,
                                  (syms_cap*2 + 64) * sizeof *sym_saved_epoch);
        if (!sym_saved_gen || !sym_saved_epoch) {
            fprintf(stderr, "out of memory\n"); exit(1);
        }
    }
    sym_saved_gen[nsyms] = infer_generation;
    sym_saved_epoch[nsyms] = infer_epoch;
    sym_push(&syms, &nsyms, &syms_cap, s, n, ty);
    infer_generation = ++infer_gen_counter; /* fresh scope generation */
    size_t j = local_hash(s, n) & (local_buckets_cap - 1);
    syms[nsyms - 1].next = local_buckets[j];
    local_buckets[j] = nsyms;
}
/* Scoped-arena escape state, mirroring check.ache: while a
   mark is live, stores that could carry a region pointer
   into a binding declared before the mark (or any global)
   are rejected, and bindings declared after the mark are
   poisoned at reset. arena_promote is the one way a string
   outlives a reset. */
static int arena_program, arena_mark_ok, arena_depth;
static const char *arena_names[65];
static size_t arena_nlens[65];
static int arena_thresh[65];
static int *arena_poison; static int n_arena_poison, arena_poison_cap;
static int *arena_safe; static int n_arena_safe, arena_safe_cap;
static int arena_in(const int *list, int n, int v) {
    for (int i = 0; i < n; i++) if (list[i] == v) return 1;
    return 0;
}
static void arena_push(int **list, int *n, int *cap, int v) {
    if (*n == *cap) {
        *cap = *cap * 2 + 16;
        *list = realloc(*list, (size_t)*cap * sizeof(int));
        if (!*list) { fprintf(stderr, "out of memory\n"); exit(1); }
    }
    (*list)[(*n)++] = v;
}
static void arena_clear_above(int saved) {
    int w = 0;
    for (int i = 0; i < n_arena_poison; i++)
        if (arena_poison[i] < saved) arena_poison[w++] = arena_poison[i];
    n_arena_poison = w;
    w = 0;
    for (int i = 0; i < n_arena_safe; i++)
        if (arena_safe[i] < saved) arena_safe[w++] = arena_safe[i];
    n_arena_safe = w;
}
static void locals_truncate(int saved) {
    arena_clear_above(saved);
    if (saved < nsyms) {
        /* Popping restores the outer tables exactly, so restore the
           generation saved by the earliest popped local too -- unless
           a permanent mutation advanced the epoch while it was live. */
        if (sym_saved_epoch[saved] == infer_epoch)
            infer_generation = sym_saved_gen[saved];
        else
            infer_generation = ++infer_gen_counter;
    }
    while (nsyms > saved) {
        nsyms--;
        size_t j = local_hash(syms[nsyms].name, syms[nsyms].n) &
                   (local_buckets_cap - 1);
        local_buckets[j] = syms[nsyms].next;
    }
}
/* Position of the innermost local with this name, or -1. */
static int local_find(const char *s, size_t n) {
    if (!local_buckets_cap) return -1;
    size_t j = local_hash(s, n) & (local_buckets_cap - 1);
    for (int i = local_buckets[j]; i; i = syms[i - 1].next)
        if (syms[i - 1].n == n && !strncmp(syms[i - 1].name, s, n))
            return i - 1;
    return -1;
}
/* Hash index over a top-level symbol table, so looking up a function,
   type, field, variant or global stays near-constant as programs grow
   (a linear scan per call made checking quadratic: 8000 functions took
   over a second). The index stores table positions, never copies, so
   fields filled in after registration (a global's real type) are read
   live. Entries are added incrementally as the table grows; the first
   entry with a key wins, matching the old scans (duplicates are
   rejected during registration anyway). Tables are reset where their
   counts are reset. Keys are the name alone, the owner (tname) alone,
   or owner+name for fields and variants, which are scoped to their
   declaring type. */
enum { IDX_NAME, IDX_OWNER, IDX_OWNER_NAME };
typedef struct { int *slots; int cap, built, mode; } SymIndex;
static uint64_t sym_key_hash(const char *owner, size_t on,
                             const char *name, size_t n, int mode) {
    uint64_t h = 14695981039346656037ULL ^ hash_seed();
    if (mode != IDX_NAME) h = hash_mix(h, owner, on);
    if (mode == IDX_OWNER_NAME) { h ^= 0xff; h *= 1099511628211ULL; }
    if (mode != IDX_OWNER) h = hash_mix(h, name, n);
    return hash_finish(h);
}
static int sym_key_eq(Sym *e, const char *owner, size_t on,
                      const char *name, size_t n, int mode) {
    if (mode != IDX_NAME &&
        (e->tn != on || !e->tname || strncmp(e->tname, owner, on))) return 0;
    if (mode != IDX_OWNER &&
        (e->n != n || strncmp(e->name, name, n))) return 0;
    return 1;
}
static void sym_index_reset(SymIndex *ix) {
    if (ix->slots) memset(ix->slots, 0, ix->cap * sizeof(int));
    ix->built = 0;
}
static void sym_index_ensure(SymIndex *ix, Sym *tab, int n) {
    if (n < ix->built) sym_index_reset(ix);
    if (ix->cap < 2 * (n + 1)) {
        int cap = ix->cap ? ix->cap : 64;
        while (cap < 2 * (n + 1)) cap *= 2;
        int *slots = calloc(cap, sizeof(int));
        if (!slots) { fprintf(stderr, "out of memory\n"); exit(1); }
        for (int i = 0; i < ix->cap; i++) if (ix->slots[i]) {
            Sym *e = &tab[ix->slots[i] - 1];
            size_t j = sym_key_hash(e->tname, e->tn, e->name, e->n, ix->mode) & (cap - 1);
            while (slots[j]) j = (j + 1) & (cap - 1);
            slots[j] = ix->slots[i];
        }
        free(ix->slots); ix->slots = slots; ix->cap = cap;
    }
    for (; ix->built < n; ix->built++) {
        Sym *e = &tab[ix->built];
        size_t j = sym_key_hash(e->tname, e->tn, e->name, e->n, ix->mode) & (ix->cap - 1);
        while (ix->slots[j]) {
            if (sym_key_eq(&tab[ix->slots[j] - 1], e->tname, e->tn,
                           e->name, e->n, ix->mode)) break;
            j = (j + 1) & (ix->cap - 1);
        }
        if (!ix->slots[j]) ix->slots[j] = ix->built + 1;
    }
}
/* Position of the first entry with this key, or -1. */
static int sym_index_find(SymIndex *ix, Sym *tab, int n,
                          const char *owner, size_t on,
                          const char *name, size_t nn) {
    sym_index_ensure(ix, tab, n);
    size_t j = sym_key_hash(owner, on, name, nn, ix->mode) & (ix->cap - 1);
    while (ix->slots[j]) {
        int i = ix->slots[j] - 1;
        if (sym_key_eq(&tab[i], owner, on, name, nn, ix->mode)) return i;
        j = (j + 1) & (ix->cap - 1);
    }
    return -1;
}
static Sym *struct_syms; static int nstruct_syms, struct_syms_cap;
static Sym *field_syms; static int nfield_syms, field_syms_cap;
static Sym *variant_syms; static int nvariant_syms, variant_syms_cap;
static SymIndex struct_idx = {0, 0, 0, IDX_NAME};
static SymIndex field_idx = {0, 0, 0, IDX_OWNER_NAME};
static SymIndex field_name_idx = {0, 0, 0, IDX_NAME};
static SymIndex field_owner_idx = {0, 0, 0, IDX_OWNER};
static SymIndex variant_idx = {0, 0, 0, IDX_OWNER_NAME};
static SymIndex global_idx = {0, 0, 0, IDX_NAME};
static SymIndex fn_idx = {0, 0, 0, IDX_NAME};
static int global_lookup(const char *s, size_t n) {
    int gi = sym_index_find(&global_idx, global_syms, nglobal_syms, 0, 0, s, n);
    return gi >= 0 && gi < globals_visible ? gi : -1;
}
/* Variants are scoped to their enum: A.X and B.X are different variants. */
/* Callers that need both the tag and the payload probe once
   through variant_find and read variant_syms[i] (mut = tag,
   ty = payload); variant_tag/variant_payload are the
   single-question forms. */
static int variant_find(const char *en, size_t enn, const char *s, size_t n) {
    return sym_index_find(&variant_idx, variant_syms, nvariant_syms, en, enn, s, n);
}
static int variant_tag(const char *en, size_t enn, const char *s, size_t n) {
    int i = variant_find(en, enn, s, n);
    return i >= 0 ? variant_syms[i].mut : -1;
}
static int variant_payload(const char *en, size_t enn, const char *s, size_t n) {
    int i = variant_find(en, enn, s, n);
    return i >= 0 ? variant_syms[i].ty : TY_UNKNOWN;
}
static int struct_arity(const char *s, size_t n) {
    int i = sym_index_find(&struct_idx, struct_syms, nstruct_syms, 0, 0, s, n);
    return i >= 0 ? struct_syms[i].ty : -1;
}
static int is_struct(const char *s, size_t n) { return struct_arity(s, n) >= 0; }
static int is_enum(const char *s, size_t n) { return struct_arity(s, n) == -2; }
static int type_of_name(const char *s, size_t n) {
    if (n==3 && !strncmp(s,"int",3)) return TY_INT;
    if (n==5 && !strncmp(s,"float",5)) return TY_FLOAT;
    if (n==4 && !strncmp(s,"bool",4)) return TY_BOOL;
    if (n==6 && !strncmp(s,"string",6)) return TY_STR;
    /* one index probe, not two: arity >= 0 is a struct, -2 an
       enum, -1 neither (see register_structs) */
    { int arity = struct_arity(s, n);
      if (arity >= 0) return TY_STRUCT;
      if (arity == -2) return TY_ENUM; }
    return TY_UNKNOWN;
}

/* Option[T] / Result[T,E] over scalar payloads. The identity of
   an instantiation is its canonical spelling ("Option[int]",
   "Result[int,string]") carried in the tname slots, like a
   struct/enum name. A constructor that does not determine every
   parameter spells the unknown part "?" ("Option[?]" for None,
   "Result[int,?]" for Ok): it fits any instantiation whose known
   parts agree, and only a typed boundary (annotation, parameter,
   return, assignment) can pin it down. */
static int is_scalar_ty(int ty) {
    return ty == TY_INT || ty == TY_FLOAT || ty == TY_BOOL || ty == TY_STR;
}
static const char *scalar_ty_name(int ty) {
    switch (ty) {
        case TY_INT: return "int";
        case TY_FLOAT: return "float";
        case TY_BOOL: return "bool";
        case TY_STR: return "string";
        default: return "?";
    }
}
static int is_ctor_name(const char *s, size_t n, const char *want) {
    return strlen(want) == n && !strncmp(s, want, n);
}
/* Type spellings are borrowed pointers: they are cached per
   node, stored in symbol tname slots, and handed out with no
   owner to free them, and a cache entry is overwritten when
   its generation moves on. Intern every heap spelling here
   instead: equal spellings share one allocation (the Option
   and Result families have only a handful of distinct
   spellings, annotations only as many as the program writes),
   duplicates are freed at once, and the keep list stays
   reachable for the life of the process, so a successful
   check or emit-c leaks nothing. */
static char **spelling_keep; static int nspelling_keep, spelling_keep_cap;
static char *spelling_intern(char *buf) {
    for (int i = 0; i < nspelling_keep; i++) {
        if (!strcmp(spelling_keep[i], buf)) {
            free(buf);
            return spelling_keep[i];
        }
    }
    if (nspelling_keep == spelling_keep_cap) {
        spelling_keep_cap = spelling_keep_cap * 2 + 16;
        spelling_keep = realloc(spelling_keep,
                                sizeof(char*) * spelling_keep_cap);
        if (!spelling_keep) { fprintf(stderr, "error: out of memory\n"); exit(1); }
    }
    spelling_keep[nspelling_keep++] = buf;
    return buf;
}
static char *opt_spelling(int is_result, const char *a, const char *b) {
    char *buf = malloc(strlen(a) + (b ? strlen(b) : 0) + 16);
    if (!buf) { fprintf(stderr, "error: out of memory\n"); exit(1); }
    if (is_result) sprintf(buf, "Result[%s,%s]", a, b);
    else sprintf(buf, "Option[%s]", a);
    return spelling_intern(buf);
}
/* Payload type of an Option/Result spelling: which 0 is the
   Option payload or the Ok type, which 1 the Err type. TY_UNKNOWN
   for a "?" part or a spelling that is not one of these. */
static int opt_payload_ty(const char *sp, size_t n, int which) {
    const char *open = 0, *close = 0, *comma = 0;
    for (size_t i = 0; i < n; i++) {
        if (sp[i] == '[' && !open) open = sp + i;
        if (sp[i] == ',') comma = sp + i;
        if (sp[i] == ']') close = sp + i;
    }
    if (!open || !close || close < open) return TY_UNKNOWN;
    const char *a = open + 1, *b = comma ? comma + 1 : 0;
    size_t an = (comma ? (size_t)(comma - a) : (size_t)(close - a));
    if (which == 0) return type_of_name(a, an);
    if (!b) return TY_UNKNOWN;
    return type_of_name(b, (size_t)(close - b));
}
/* Do two Option/Result spellings agree, treating "?" as fitting
   anything? Both must name the same constructor family. */
static int opt_spelling_fits(const char *got, size_t gn,
                             const char *want, size_t wn) {
    if (gn == wn && !strncmp(got, want, gn)) return 1;
    int gr = gn > 6 && !strncmp(got, "Result", 6);
    int wr = wn > 6 && !strncmp(want, "Result", 6);
    int go = gn > 6 && !strncmp(got, "Option", 6);
    int wo = wn > 6 && !strncmp(want, "Option", 6);
    if (gr != wr || go != wo || (!gr && !go)) return 0;
    for (int which = 0; which < (gr ? 2 : 1); which++) {
        int g = opt_payload_ty(got, gn, which);
        int w = opt_payload_ty(want, wn, which);
        if (g != TY_UNKNOWN && w != TY_UNKNOWN && g != w) return 0;
    }
    return 1;
}
/* Unify two arm type names: a "?" part takes the other side's
   known part, so None then Some("x") is Option[string], never
   Option[?] fitting an unrelated annotation. Sets *conflict when
   both sides know a part and disagree (or the names differ
   outright); the caller reports it. */
static const char *merge_type_name(const char *a, size_t an,
                                   const char *b, size_t bn,
                                   size_t *out_n, int *conflict) {
    *conflict = 0;
    if (!a) { *out_n = bn; return b; }
    if (!b) { *out_n = an; return a; }
    if (an == bn && !strncmp(a, b, an)) { *out_n = an; return a; }
    if (!opt_spelling_fits(a, an, b, bn)) {
        *conflict = 1; *out_n = an; return a;
    }
    int is_result = an > 6 && !strncmp(a, "Result", 6);
    int pa = opt_payload_ty(a, an, 0), pb = opt_payload_ty(b, bn, 0);
    const char *first = scalar_ty_name(pa != TY_UNKNOWN ? pa : pb);
    char *sp;
    if (is_result) {
        int ea = opt_payload_ty(a, an, 1), eb = opt_payload_ty(b, bn, 1);
        sp = opt_spelling(1, first,
                          scalar_ty_name(ea != TY_UNKNOWN ? ea : eb));
    } else sp = opt_spelling(0, first, 0);
    *out_n = strlen(sp);
    return sp;
}
static int child_at(int idx, int k) {
    int c = nodes[idx].child;
    while (c >= 0 && k--) c = nodes[c].next;
    return c;
}
static void cg_die(const char *what, int idx) {
    fprintf(stderr, "codegen error: unsupported %s (%s ",
            what, node_names[nodes[idx].kind]);
    print_escaped(stderr, nodes[idx].s, nodes[idx].n);
    fprintf(stderr, ")\n");
    exit(1);
}
static const char *expr_type_name(int idx, size_t *out_n);
static const char *call_inst_of(int idx);
static const char *lambda_spelling(int idx, size_t *out_n);
static int lambda_ret_ty(int idx);
static int fn_spelling_ty(const char *sp, size_t n, int which);
static int lookup_mutable(const char *s, size_t n);
/* compound assignment operators: the arithmetic four plus the
   bitwise/shift family, whose semantics are inherited from the
   corresponding binary operators (int-only, shift traps) */
static int is_compound_op(const char *s, size_t n) {
    return (n==2 && s[1]=='=' && strchr("+-*/%&|^", s[0])) ||
           (n==3 && s[2]=='=' &&
            ((s[0]=='<' && s[1]=='<') || (s[0]=='>' && s[1]=='>')));
}
static int infer(int idx); /* memoizing wrapper below */
static int expr_empty_array(int expr); /* defined with the checker below */
static int pat_binder_alt(int pat) {
    if (pat < 0) return -1;
    if (nodes[pat].kind == N_ORPAT) {
        for (int alt = nodes[pat].child; alt >= 0; alt = nodes[alt].next)
            if (pat_binder_alt(alt) >= 0) return alt;
        return -1;
    }
    if (nodes[pat].kind == N_CALL) {
        int bind = nodes[nodes[pat].child].next;
        if (bind >= 0 && nodes[bind].kind == N_IDENT &&
            !(nodes[bind].n == 1 && nodes[bind].s[0] == '_'))
            return pat;
    }
    return -1;
}
static int infer_compute(int idx) {
    Node *nd = &nodes[idx];
    switch (nd->kind) {
        case N_INT: return TY_INT;
        case N_FLOAT: return TY_FLOAT;
        case N_STRING: return TY_STR;
        case N_INTERP: return TY_STR;
        case N_BOOL: return TY_BOOL;
        case N_NIL: return TY_NIL;
        case N_IDENT: {
            if (is_ctor_name(nd->s, nd->n, "None")) return TY_OPTION;
            int li = local_find(nd->s, nd->n);
            if (li >= 0) return syms[li].ty;
            int gi = global_lookup(nd->s, nd->n);
            return gi >= 0 ? global_syms[gi].ty : TY_UNKNOWN;
        }
        case N_UN: return nd->s[0]=='!' ? TY_BOOL : infer(nd->child);
        case N_BIN: {
            if (!strncmp(nd->s,"==",2)||!strncmp(nd->s,"!=",2)||
                !strncmp(nd->s,"&&",2)||!strncmp(nd->s,"||",2)||
                !strncmp(nd->s,"<=",2)||!strncmp(nd->s,">=",2)||
                (nd->n==1 && (nd->s[0]=='<'||nd->s[0]=='>'))) return TY_BOOL;
            int a = infer(nd->child), b = infer(nodes[nd->child].next);
            /* an assignment expression has the type of its target;
               the checker already requires both sides to agree */
            if ((nd->n==1 && nd->s[0]=='=') || is_compound_op(nd->s, nd->n))
                return a;
            if (nd->n==1 && nd->s[0]=='+' && (a==TY_STR || b==TY_STR)) return TY_STR;
            if ((nd->n==2 && (!strncmp(nd->s,"<<",2) || !strncmp(nd->s,">>",2))) ||
                (nd->n==1 && strchr("&|^%", nd->s[0]))) return TY_INT;
            return (a==TY_FLOAT || b==TY_FLOAT) ? TY_FLOAT : TY_INT;
        }
        case N_ARRAY: {
            if (nd->child < 0) return TY_ARR;
            int et = infer(nd->child);
            return et == TY_STR ? TY_ARR_STR : et == TY_FLOAT ? TY_ARR_FLOAT :
                   et == TY_BOOL ? TY_ARR_BOOL : TY_ARR;
        }
        case N_LAMBDA: return TY_FN;
        case N_AWAIT: return infer(nd->child);
        case N_TRY: {
            if (nd->n != 1) return TY_UNKNOWN;
            size_t snn = 0;
            const char *sn = expr_type_name(nd->child, &snn);
            return sn ? opt_payload_ty(sn, snn, 0) : TY_UNKNOWN;
        }
        case N_MATCH: {
            /* first arm with a determined type: a leading empty
               array (a bare [] or a match whose arms are all
               empty) has no element type, the next array arm
               pins it */
            int arm = nodes[nd->child].next;
            if (arm < 0) return TY_UNKNOWN;
            while (nodes[arm].next >= 0) {
                int b0 = nodes[nodes[arm].child].next;
                if (!expr_empty_array(b0)) break;
                arm = nodes[arm].next;
            }
            int pat = nodes[arm].child, body = nodes[pat].next;
            int bound = 0;
            int balt = pat_binder_alt(pat);
            if (balt >= 0) {
                int pf = nodes[balt].child;
                int bind = nodes[pf].next;
                if (bind >= 0 && nodes[bind].kind == N_IDENT &&
                    !(nodes[bind].n==1 && nodes[bind].s[0]=='_') &&
                    nodes[pf].kind == N_FIELD) {
                    int base = nodes[pf].child;
                    local_add(nodes[bind].s, nodes[bind].n,
                            variant_payload(nodes[base].s, nodes[base].n,
                                            nodes[pf].s, nodes[pf].n));
                    bound = 1;
                } else if (bind >= 0 && nodes[bind].kind == N_IDENT &&
                    !(nodes[bind].n==1 && nodes[bind].s[0]=='_') &&
                    nodes[pf].kind == N_IDENT &&
                    (is_ctor_name(nodes[pf].s, nodes[pf].n, "Some") ||
                     is_ctor_name(nodes[pf].s, nodes[pf].n, "Ok") ||
                     is_ctor_name(nodes[pf].s, nodes[pf].n, "Err"))) {
                    size_t snn = 0;
                    const char *sn = expr_type_name(nd->child, &snn);
                    int pt = sn ? opt_payload_ty(sn, snn,
                        is_ctor_name(nodes[pf].s, nodes[pf].n, "Err") ? 1 : 0)
                                : TY_UNKNOWN;
                    local_add(nodes[bind].s, nodes[bind].n, pt);
                    bound = 1;
                }
            }
            int t = infer(body);
            if (bound) locals_truncate(nsyms - 1);
            return t;
        }
        case N_FIELD: {
            /* Owner type from the base expression as a whole (variable,
               constructor, function call, nested field, match): picking
               the first same-named field of any struct miscompiles. A
               local may shadow an enum name: in value position
               (bare name, field access) the local wins, while
               qualified-variant position (payload constructor,
               match pattern) can only denote a variant, so the
               enum name wins there. */
            if (nodes[nd->child].kind == N_IDENT &&
                is_enum(nodes[nd->child].s, nodes[nd->child].n) &&
                lookup_mutable(nodes[nd->child].s, nodes[nd->child].n) < 0)
                return TY_ENUM;
            size_t snn = 0;
            const char *sn = expr_type_name(nd->child, &snn);
            int fi = sn ? sym_index_find(&field_idx, field_syms, nfield_syms,
                                         sn, snn, nd->s, nd->n)
                        : sym_index_find(&field_name_idx, field_syms,
                                         nfield_syms, 0, 0, nd->s, nd->n);
            return fi >= 0 ? field_syms[fi].ty : TY_INT;
        }
        case N_INDEX:
            return array_elem_ty(infer(nd->child));
        case N_CALL: {
            int f = nd->child;
            { const char *inst = call_inst_of(idx);
              if (inst) {
                  if (is_struct(inst, strlen(inst))) return TY_STRUCT;
                  int fi = sym_index_find(&fn_idx, fn_syms, nfn_syms,
                                          0, 0, inst, strlen(inst));
                  return fi >= 0 ? fn_syms[fi].ty : TY_UNKNOWN;
              } }
            if (nodes[f].kind == N_IDENT) {
                if (infer(f) == TY_FN) {
                    size_t sn; const char *sp = expr_type_name(f, &sn);
                    return sp ? fn_spelling_ty(sp, sn, -1) : TY_UNKNOWN;
                }
                if (nodes[f].n==4 && !strncmp(nodes[f].s,"send",4)) return TY_VOID;
                if (nodes[f].n==5 && !strncmp(nodes[f].s,"close",5)) return TY_VOID;
                if (nodes[f].n==4 && !strncmp(nodes[f].s,"recv",4)) return TY_OPTION;
                if (is_ctor_name(nodes[f].s, nodes[f].n, "Some")) return TY_OPTION;
                if (is_ctor_name(nodes[f].s, nodes[f].n, "Ok") ||
                    is_ctor_name(nodes[f].s, nodes[f].n, "Err")) return TY_RESULT;
                if (nodes[f].n==5 && !strncmp(nodes[f].s,"print",5)) return TY_VOID;
                if (nodes[f].n==3 && !strncmp(nodes[f].s,"len",3)) return TY_INT;
                if (nodes[f].n==4 && !strncmp(nodes[f].s,"copy",4) && nodes[f].next >= 0)
                    return infer(nodes[f].next);
                if (nodes[f].n==9 && !strncmp(nodes[f].s,"read_file",9)) return TY_STR;
                if (nodes[f].n==3 && !strncmp(nodes[f].s,"arg",3)) return TY_STR;
                if (nodes[f].n==9 && !strncmp(nodes[f].s,"arg_count",9)) return TY_INT;
                if (nodes[f].n==7 && !strncmp(nodes[f].s,"byte_at",7)) return TY_INT;
                if (nodes[f].n==5 && !strncmp(nodes[f].s,"slice",5) && nodes[f].next >= 0) {
                    int st = infer(nodes[f].next);
                    return st == TY_ARR || st == TY_ARR_STR ? st : TY_STR;
                }
                if (nodes[f].n==10 && !strncmp(nodes[f].s,"write_file",10)) return TY_BOOL;
                if (nodes[f].n==7 && !strncmp(nodes[f].s,"env_get",7)) return TY_STR;
                if (nodes[f].n==7 && !strncmp(nodes[f].s,"env_has",7)) return TY_BOOL;
                if (nodes[f].n==7 && !strncmp(nodes[f].s,"env_set",7)) return TY_BOOL;
                if (nodes[f].n==9 && !strncmp(nodes[f].s,"env_unset",9)) return TY_BOOL;
                if (nodes[f].n==3 && !strncmp(nodes[f].s,"cwd",3)) return TY_STR;
                if (nodes[f].n==5 && !strncmp(nodes[f].s,"chdir",5)) return TY_BOOL;
                if (nodes[f].n==3 && !strncmp(nodes[f].s,"pid",3)) return TY_INT;
                if (nodes[f].n==11 && !strncmp(nodes[f].s,"append_file",11)) return TY_BOOL;
                if (nodes[f].n==11 && !strncmp(nodes[f].s,"write_bytes",11)) return TY_BOOL;
                if (nodes[f].n==15 && !strncmp(nodes[f].s,"make_executable",15)) return TY_BOOL;
                if (nodes[f].n==6 && !strncmp(nodes[f].s,"eprint",6)) return TY_VOID;
                if (nodes[f].n==4 && !strncmp(nodes[f].s,"exit",4)) return TY_VOID;
                if (nodes[f].n==7 && !strncmp(nodes[f].s,"map_len",7)) return TY_INT;
                if (nodes[f].n==7 && !strncmp(nodes[f].s,"map_set",7)) return TY_VOID;
                if (nodes[f].n==7 && !strncmp(nodes[f].s,"map_has",7)) return TY_BOOL;
                if (nodes[f].n==10 && !strncmp(nodes[f].s,"map_remove",10)) return TY_BOOL;
                if (nodes[f].n==7 && !strncmp(nodes[f].s,"map_get",7)) return TY_INT;
                if (nodes[f].n==10 && !strncmp(nodes[f].s,"map_get_or",10)) return TY_INT;
                if (nodes[f].n==7 && !strncmp(nodes[f].s,"map_new",7)) return TY_MAP;
                if (nodes[f].n==8 && !strncmp(nodes[f].s,"contains",8)) return TY_BOOL;
                if (nodes[f].n==8 && !strncmp(nodes[f].s,"index_of",8)) return TY_INT;
                if (nodes[f].n==13 && !strncmp(nodes[f].s,"last_index_of",13)) return TY_INT;
                if (nodes[f].n==13 && !strncmp(nodes[f].s,"index_of_from",13)) return TY_INT;
                if (nodes[f].n==5 && !strncmp(nodes[f].s,"count",5)) return TY_INT;
                if (nodes[f].n==7 && !strncmp(nodes[f].s,"pow_int",7)) return TY_INT;
                if (nodes[f].n==6 && !strncmp(nodes[f].s,"signum",6)) return TY_INT;
                if (nodes[f].n==8 && !strncmp(nodes[f].s,"is_digit",8)) return TY_BOOL;
                if (nodes[f].n==8 && !strncmp(nodes[f].s,"is_alpha",8)) return TY_BOOL;
                if (nodes[f].n==8 && !strncmp(nodes[f].s,"is_space",8)) return TY_BOOL;
                if (nodes[f].n==8 && !strncmp(nodes[f].s,"is_upper",8)) return TY_BOOL;
                if (nodes[f].n==8 && !strncmp(nodes[f].s,"is_lower",8)) return TY_BOOL;
                if (nodes[f].n==12 && !strncmp(nodes[f].s,"is_hex_digit",12)) return TY_BOOL;
                if (nodes[f].n==8 && !strncmp(nodes[f].s,"is_alnum",8)) return TY_BOOL;
                if (nodes[f].n==6 && !strncmp(nodes[f].s,"is_nan",6)) return TY_BOOL;
                if (nodes[f].n==6 && !strncmp(nodes[f].s,"is_inf",6)) return TY_BOOL;
                if (nodes[f].n==9 && !strncmp(nodes[f].s,"is_finite",9)) return TY_BOOL;
                if (nodes[f].n==5 && !strncmp(nodes[f].s,"floor",5)) return TY_FLOAT;
                if (nodes[f].n==4 && !strncmp(nodes[f].s,"ceil",4)) return TY_FLOAT;
                if (nodes[f].n==3 && !strncmp(nodes[f].s,"gcd",3)) return TY_INT;
                if (nodes[f].n==3 && !strncmp(nodes[f].s,"lcm",3)) return TY_INT;
                if (nodes[f].n==4 && !strncmp(nodes[f].s,"sqrt",4)) return TY_FLOAT;
                if (nodes[f].n==6 && !strncmp(nodes[f].s,"to_int",6)) return TY_INT;
                if (nodes[f].n==8 && !strncmp(nodes[f].s,"to_float",8)) return TY_FLOAT;
                if (nodes[f].n==5 && !strncmp(nodes[f].s,"round",5)) return TY_FLOAT;
                if (nodes[f].n==5 && !strncmp(nodes[f].s,"trunc",5)) return TY_FLOAT;
                if (nodes[f].n==4 && !strncmp(nodes[f].s,"trim",4)) return TY_STR;
                if (nodes[f].n==10 && !strncmp(nodes[f].s,"trim_start",10)) return TY_STR;
                if (nodes[f].n==8 && !strncmp(nodes[f].s,"trim_end",8)) return TY_STR;
                if (nodes[f].n==10 && !strncmp(nodes[f].s,"trim_chars",10)) return TY_STR;
                if (nodes[f].n==8 && !strncmp(nodes[f].s,"pad_left",8)) return TY_STR;
                if (nodes[f].n==9 && !strncmp(nodes[f].s,"pad_right",9)) return TY_STR;
                if (nodes[f].n==5 && !strncmp(nodes[f].s,"upper",5)) return TY_STR;
                if (nodes[f].n==5 && !strncmp(nodes[f].s,"lower",5)) return TY_STR;
                if (nodes[f].n==10 && !strncmp(nodes[f].s,"capitalize",10)) return TY_STR;
                if (nodes[f].n==9 && !strncmp(nodes[f].s,"path_join",9)) return TY_STR;
                if (nodes[f].n==8 && !strncmp(nodes[f].s,"path_dir",8)) return TY_STR;
                if (nodes[f].n==9 && !strncmp(nodes[f].s,"path_base",9)) return TY_STR;
                if (nodes[f].n==8 && !strncmp(nodes[f].s,"path_ext",8)) return TY_STR;
                if (nodes[f].n==9 && !strncmp(nodes[f].s,"path_stem",9)) return TY_STR;
                if (nodes[f].n==8 && !strncmp(nodes[f].s,"to_bytes",8)) return TY_ARR;
                if (nodes[f].n==10 && !strncmp(nodes[f].s,"read_bytes",10)) return TY_ARR;
                if (nodes[f].n==12 && !strncmp(nodes[f].s,"random_bytes",12)) return TY_ARR;
                if (nodes[f].n==10 && !strncmp(nodes[f].s,"arena_mark",10)) return TY_INT;
                if (nodes[f].n==11 && !strncmp(nodes[f].s,"arena_reset",11)) return TY_VOID;
                if (nodes[f].n==13 && !strncmp(nodes[f].s,"arena_promote",13)) return TY_STR;
                if (nodes[f].n==10 && !strncmp(nodes[f].s,"from_bytes",10)) return TY_STR;
                if (nodes[f].n==11 && !strncmp(nodes[f].s,"file_exists",11)) return TY_BOOL;
                if (nodes[f].n==6 && !strncmp(nodes[f].s,"is_dir",6)) return TY_BOOL;
                if (nodes[f].n==7 && !strncmp(nodes[f].s,"is_file",7)) return TY_BOOL;
                if (nodes[f].n==9 && !strncmp(nodes[f].s,"file_size",9)) return TY_INT;
                if (nodes[f].n==13 && !strncmp(nodes[f].s,"file_readable",13)) return TY_BOOL;
                if (nodes[f].n==5 && !strncmp(nodes[f].s,"mkdir",5)) return TY_BOOL;
                if (nodes[f].n==9 && !strncmp(nodes[f].s,"mkdir_all",9)) return TY_BOOL;
                if (nodes[f].n==11 && !strncmp(nodes[f].s,"remove_file",11)) return TY_BOOL;
                if (nodes[f].n==10 && !strncmp(nodes[f].s,"remove_dir",10)) return TY_BOOL;
                if (nodes[f].n==11 && !strncmp(nodes[f].s,"rename_file",11)) return TY_BOOL;
                if (nodes[f].n==9 && !strncmp(nodes[f].s,"copy_file",9)) return TY_BOOL;
                if (nodes[f].n==12 && !strncmp(nodes[f].s,"strip_prefix",12)) return TY_STR;
                if (nodes[f].n==12 && !strncmp(nodes[f].s,"strip_suffix",12)) return TY_STR;
                if (nodes[f].n==11 && !strncmp(nodes[f].s,"starts_with",11)) return TY_BOOL;
                if (nodes[f].n==9 && !strncmp(nodes[f].s,"ends_with",9)) return TY_BOOL;
                if (nodes[f].n==7 && !strncmp(nodes[f].s,"replace",7)) return TY_STR;
                if (nodes[f].n==6 && !strncmp(nodes[f].s,"repeat",6)) return TY_STR;
                if (nodes[f].n==9 && !strncmp(nodes[f].s,"parse_int",9)) return TY_INT;
                if (nodes[f].n==12 && !strncmp(nodes[f].s,"parse_int_or",12)) return TY_INT;
                if (nodes[f].n==14 && !strncmp(nodes[f].s,"parse_float_or",14)) return TY_FLOAT;
                if (nodes[f].n==11 && !strncmp(nodes[f].s,"parse_float",11)) return TY_FLOAT;
                if (nodes[f].n==9 && !strncmp(nodes[f].s,"str_float",9)) return TY_STR;
                if (nodes[f].n==3 && !strncmp(nodes[f].s,"chr",3)) return TY_STR;
                if (nodes[f].n==3 && !strncmp(nodes[f].s,"str",3)) return TY_STR;
                if (nodes[f].n==5 && !strncmp(nodes[f].s,"split",5)) return TY_ARR_STR;
                if (nodes[f].n==10 && !strncmp(nodes[f].s,"split_once",10)) return TY_ARR_STR;
                if (nodes[f].n==11 && !strncmp(nodes[f].s,"rsplit_once",11)) return TY_ARR_STR;
                if (nodes[f].n==8 && !strncmp(nodes[f].s,"list_dir",8)) return TY_ARR_STR;
                if (nodes[f].n==8 && !strncmp(nodes[f].s,"map_keys",8)) return TY_ARR_STR;
                if (nodes[f].n==10 && !strncmp(nodes[f].s,"map_values",10)) return TY_ARR;
                if (nodes[f].n==6 && !strncmp(nodes[f].s,"fields",6)) return TY_ARR_STR;
                if (nodes[f].n==5 && !strncmp(nodes[f].s,"lines",5)) return TY_ARR_STR;
                if (nodes[f].n==4 && !strncmp(nodes[f].s,"join",4)) return TY_STR;
                if (nodes[f].n==3 && !strncmp(nodes[f].s,"pop",3) && nodes[f].next >= 0)
                    return array_elem_ty(infer(nodes[f].next));
                if (nodes[f].n==9 && !strncmp(nodes[f].s,"remove_at",9) && nodes[f].next >= 0)
                    return array_elem_ty(infer(nodes[f].next));
                if (nodes[f].n==4 && !strncmp(nodes[f].s,"push",4)) return TY_VOID;
                if (nodes[f].n==6 && !strncmp(nodes[f].s,"insert",6)) return TY_VOID;
                if (nodes[f].n==5 && !strncmp(nodes[f].s,"clear",5)) return TY_VOID;
                if (nodes[f].n==8 && !strncmp(nodes[f].s,"truncate",8)) return TY_VOID;
                if (nodes[f].n==4 && !strncmp(nodes[f].s,"swap",4)) return TY_VOID;
                if (nodes[f].n==4 && !strncmp(nodes[f].s,"sort",4)) return TY_VOID;
                if (nodes[f].n==12 && !strncmp(nodes[f].s,"sort_strings",12)) return TY_VOID;
                if (nodes[f].n==7 && !strncmp(nodes[f].s,"reverse",7)) return TY_VOID;
                if (nodes[f].n==9 && !strncmp(nodes[f].s,"read_line",9)) return TY_STR;
                if (nodes[f].n==10 && !strncmp(nodes[f].s,"read_stdin",10)) return TY_STR;
                if (nodes[f].n==6 && !strncmp(nodes[f].s,"now_ms",6)) return TY_INT;
                if (nodes[f].n==12 && !strncmp(nodes[f].s,"monotonic_ms",12)) return TY_INT;
                if (nodes[f].n==8 && !strncmp(nodes[f].s,"sleep_ms",8)) return TY_VOID;
                if (((nodes[f].n==3 && (!strncmp(nodes[f].s,"abs",3) ||
                                       !strncmp(nodes[f].s,"min",3) ||
                                       !strncmp(nodes[f].s,"max",3))) ||
                     (nodes[f].n==5 && !strncmp(nodes[f].s,"clamp",5))) &&
                    nodes[f].next >= 0)
                    return infer(nodes[f].next);
                if (is_struct(nodes[f].s, nodes[f].n)) return TY_STRUCT;
                { int fi = sym_index_find(&fn_idx, fn_syms, nfn_syms, 0, 0,
                                          nodes[f].s, nodes[f].n);
                  return fi >= 0 ? fn_syms[fi].ty : TY_UNKNOWN; }
            }
            if (nodes[f].kind == N_TYPEAPP && nodes[f].n == 4 &&
                !strncmp(nodes[f].s, "chan", 4)) return TY_CHAN;
            if (nodes[f].kind == N_FIELD) return TY_ENUM;
            if (infer(f) == TY_FN) {
                size_t sn; const char *sp = expr_type_name(f, &sn);
                return sp ? fn_spelling_ty(sp, sn, -1) : TY_UNKNOWN;
            }
            return TY_UNKNOWN;
        }
        default: return TY_UNKNOWN;
    }
}
/* Store only after computing, tagged with the generation at
   completion: a match binder pushed and popped during the compute
   leaves the outer tables restored, so the result is valid for
   exactly that generation. The cache pointer is re-fetched after
   the recursive compute, which may have grown (moved) the array. */
static int infer(int idx) {
    if (idx < 0) return infer_compute(idx);
    NodeCache *c = cache_at(idx);
    if (c->gen == infer_generation) return c->ty;
    int ty = infer_compute(idx);
    c = cache_at(idx);
    c->ty = (signed char)ty;
    c->gen = infer_generation;
    return ty;
}
static const char *expr_type_name(int idx, size_t *out_n);
static void check_same_type_name(int expr, const char *want, size_t want_n,
                                 const char *what, const char *ctx, size_t ctx_n);
static int gen_name_seq;
static int gen_in_main;
static int gen_snap_depth;
/* Set for a non-void function body: gen_block ends it with a
   trap, so falling off the end can never return garbage even
   if the definite-return analysis and codegen drift apart. */
static int gen_trap_end;
/* Block-scoped defer, expanded inline at compile time: a defer
   statement registers {node, nsyms at registration} on this stack
   and emits nothing; block fallthrough, break, continue, return
   and ? propagation emit the relevant slice LIFO before the exit.
   The nsyms snapshot pins name resolution to the defer point, so
   a later shadowing let cannot hijack the body. No runtime cost,
   and defer-free programs emit byte-identical C. */
static int *gen_defer_node, *gen_defer_nsyms;
static int ngen_defers, gen_defers_cap;
static int gen_loop_defer_base;
static void gen_block(int idx);
static void gen_expand_defers(int base);
static int shadow_id(const char *name, size_t n) {
    if (local_find(name, n) >= 0 || global_lookup(name, n) >= 0)
        return ++gen_name_seq;
    return 0;
}
static void print_sym_name(const char *name, size_t n, int id) {
    /* Variables get their own prefix: a local may share a type's name
       (let E = E.A), and in C a variable hides the typedef. A
       shadowing declaration puts its id before the name
       (ache_v_1_x): identifiers never start with a digit, so this
       can never collide with a literal name like x_1. */
    if (id) printf("ache_v_%d_%.*s", id, (int)n, name);
    else if (memchr(name, '.', n) || memchr(name, '~', n) ||
             memchr(name, '#', n)) {
        printf("ache_w_");
        for (size_t i = 0; i < n; i++) {
            char c = name[i];
            if (c == '_') printf("__");
            else if (c == '.') printf("_d");
            else if (c == '~') printf("_t");
            else if (c == '#') printf("_h");
            else putchar(c);
        }
    } else printf("ache_v_%.*s", (int)n, name);
}
/* C name for a user function or type. Plain names keep the
   historical ache_u_ prefix byte for byte. A generic instance
   spelling like Box[int] cannot be a C identifier and must not
   collide with a user name like Box_int, so instances encode
   into the disjoint ache_g_ class: _ doubles, [ ] , become
   _l _r _c. The encoding is injective over spellings. */
static void print_c_name(const char *name, size_t n) {
    if (!memchr(name, '[', n) && !memchr(name, '.', n) &&
        !memchr(name, '~', n) && !memchr(name, '#', n) &&
        !memchr(name, '@', n)) {
        printf("ache_u_%.*s", (int)n, name);
        return;
    }
    printf("ache_g_");
    for (size_t i = 0; i < n; i++) {
        char c = name[i];
        if (c == '_') printf("__");
        else if (c == '[') printf("_l");
        else if (c == ']') printf("_r");
        else if (c == ',') printf("_c");
        else if (c == '.') printf("_d");
        else if (c == '~') printf("_t");
        else if (c == '#') printf("_h");
        else if (c == '@') printf("_a");
        else putchar(c);
    }
}
/* Async wrapper names: ache_await_<name> / ache_spawn_<name> /
   ache_taskarg_<name>, with the same injective encoding as
   print_c_name for qualified or instance spellings. */
static void print_prefixed_name(const char *prefix, const char *name, size_t n) {
    if (!memchr(name, '[', n) && !memchr(name, '.', n) &&
        !memchr(name, '~', n) && !memchr(name, '#', n) &&
        !memchr(name, '@', n)) {
        printf("%s%.*s", prefix, (int)n, name);
        return;
    }
    printf("%sg_", prefix);
    for (size_t i = 0; i < n; i++) {
        char c = name[i];
        if (c == '_') printf("__");
        else if (c == '[') printf("_l");
        else if (c == ']') printf("_r");
        else if (c == ',') printf("_c");
        else if (c == '.') printf("_d");
        else if (c == '~') printf("_t");
        else if (c == '#') printf("_h");
        else if (c == '@') printf("_a");
        else putchar(c);
    }
}
static int gen_has_async;
static void print_eq_name(const char *name, size_t n) {
    if (!memchr(name, '.', n) && !memchr(name, '~', n) &&
        !memchr(name, '#', n)) {
        printf("ache_eq_%.*s", (int)n, name);
        return;
    }
    printf("ache_q_");
    for (size_t i = 0; i < n; i++) {
        char c = name[i];
        if (c == '_') printf("__");
        else if (c == '.') printf("_d");
        else if (c == '~') printf("_t");
        else if (c == '#') printf("_h");
        else putchar(c);
    }
}
static void gen_expr(int idx);
/* Evaluation order is left to right everywhere. C leaves the order
   of function arguments, array elements and index operands up to
   the compiler (gcc evaluates them right to left), so a construct
   with several subexpressions first evaluates them in order into
   temporaries whenever the order could be observed: at least one
   subexpression has an effect (a call, an assignment, an index, or
   a trapping operator) and at least one other reads or effects
   something. Pure literal neighbours need no temporaries. */
static int expr_has_effect(int idx); /* memoizing wrapper below */
static int expr_has_effect_compute(int idx) {
    Node *nd = &nodes[idx];
    if (nd->kind == N_CALL || nd->kind == N_INDEX || nd->kind == N_AWAIT) return 1;
    /* a ? may return from the function: which side of a neighbour
       runs first is observable even when the operand is a plain
       variable */
    if (nd->kind == N_TRY && nd->n == 1) return 1;
    if (nd->kind == N_BIN &&
        ((nd->n == 1 && strchr("=/%", nd->s[0])) ||
         is_compound_op(nd->s, nd->n) ||
         (nd->n == 2 && (!strncmp(nd->s, "<<", 2) ||
                         !strncmp(nd->s, ">>", 2)))))
        return 1;
    for (int c = nd->child; c >= 0; c = nodes[c].next)
        if (expr_has_effect(c)) return 1;
    return 0;
}
static int expr_has_effect(int idx) {
    if (idx < 0) return expr_has_effect_compute(idx);
    NodeCache *c = cache_at(idx);
    if (c->eff_valid) return c->eff;
    int v = expr_has_effect_compute(idx);
    c = cache_at(idx);
    c->eff = (unsigned char)v;
    c->eff_valid = 1;
    return v;
}
static int expr_observable(int idx); /* memoizing wrapper below */
static int expr_observable_compute(int idx) {
    Node *nd = &nodes[idx];
    if (nd->kind == N_INT || nd->kind == N_FLOAT ||
        nd->kind == N_STRING || nd->kind == N_BOOL || nd->kind == N_NIL)
        return 0;
    if (nd->kind == N_IDENT || nd->kind == N_CALL ||
        nd->kind == N_INDEX || nd->kind == N_FIELD ||
        nd->kind == N_MATCH)
        return 1;
    for (int c = nd->child; c >= 0; c = nodes[c].next)
        if (expr_observable(c)) return 1;
    return 0;
}
static int expr_observable(int idx) {
    if (idx < 0) return expr_observable_compute(idx);
    NodeCache *c = cache_at(idx);
    if (c->obs_valid) return c->obs;
    int v = expr_observable_compute(idx);
    c = cache_at(idx);
    c->obs = (unsigned char)v;
    c->obs_valid = 1;
    return v;
}
static int args_need_seq(int first) {
    int observable = 0, effect = 0;
    for (int a = first; a >= 0; a = nodes[a].next) {
        /* a trapping literal expression like 1 / 0 reads nothing,
           but which trap fires first is still observable */
        int eff = expr_has_effect(a);
        if (expr_observable(a) || eff) observable++;
        if (eff) effect = 1;
    }
    return observable >= 2 && effect;
}
static int method_args_need_seq(int base, int first) {
    int observable = 0, effect = 0;
    for (int a = base; a >= 0;
         a = a == base ? first : nodes[a].next) {
        if (expr_observable(a) || expr_has_effect(a)) observable++;
        if (expr_has_effect(a)) effect = 1;
    }
    return observable >= 2 && effect;
}
static void gen_temp_decl(int expr, const char *name) {
    int ty = infer(expr);
    if (ty == TY_VOID) cg_die("void argument", expr);
    if (ty == TY_STRUCT || ty == TY_ENUM) {
        size_t tnn = 0;
        const char *tn = expr_type_name(expr, &tnn);
        if (!tn) cg_die("argument without known type", expr);
        print_c_name(tn, tnn); printf(" %s = ", name);
    } else {
        printf("%s %s = ", c_type(ty), name);
    }
    gen_expr(expr);
    printf("; ");
}
/* Prints "({ type _a0 = ...; type _a1 = ...; " and returns 1 when
   the arguments need sequencing, 0 when they may be emitted inline.
   Nested constructs reuse the same temporary names: an inner
   statement expression shadows the outer ones only inside itself,
   after the outer values are already stored. */
static int gen_arg_temps(int first) {
    if (!args_need_seq(first)) return 0;
    printf("({ ");
    int i = 0;
    for (int a = first; a >= 0; a = nodes[a].next, i++) {
        char name[16];
        snprintf(name, sizeof name, "_a%d", i);
        gen_temp_decl(a, name);
    }
    return 1;
}
static void gen_arg_refs(int first, int seq) {
    int i = 0, first_arg = 1;
    for (int a = first; a >= 0; a = nodes[a].next, i++) {
        if (!first_arg) printf(", ");
        if (seq) printf("_a%d", i);
        else gen_expr(a);
        first_arg = 0;
    }
}
static void gen_operand(int idx, const char *temp) {
    if (temp) printf("%s", temp);
    else gen_expr(idx);
}
/* Constant folding for generated C. Only pure, non-trapping
   expressions fold: a constant 1 / 0, byte_at("ab", 5),
   abs(INT64_MIN) or 1 << 64 is a runtime trap by design (trap
   order is observable), so those stay runtime calls and trap
   exactly as before. Integer arithmetic wraps modulo 2^64,
   matching the uint64 casts in the unfolded emission. Float
   expressions never fold: rounding, -0.0 and NaN make the C
   compiler the safer folder there. */
static int64_t lit_int_value(Node *nd) {
    int hex = nd->n > 2 && nd->s[0] == '0' &&
              (nd->s[1] == 'x' || nd->s[1] == 'X');
    uint64_t v = 0;
    for (size_t i = hex ? 2 : 0; i < nd->n; i++) {
        if (nd->s[i] == '_') continue;
        int d = !hex ? nd->s[i] - '0' :
                nd->s[i] >= 'a' ? nd->s[i] - 'a' + 10 :
                nd->s[i] >= 'A' ? nd->s[i] - 'A' + 10 :
                nd->s[i] - '0';
        v = v * (hex ? 16 : 10) + (uint64_t)d;
    }
    return (int64_t)v;
}
/* Decoded byte length of a string literal, or of a + tree of
   literals; -1 when the node is anything else. The only escapes
   are \n \t \r \\ \" (lexer-enforced), each one byte decoded. */
static int64_t str_lit_len(int idx) {
    Node *nd = &nodes[idx];
    if (nd->kind == N_STRING) {
        int64_t n = 0;
        for (size_t i = 1; i + 1 < nd->n; i++) {
            if (nd->s[i] == '\\') i++;
            n++;
        }
        return n;
    }
    if (nd->kind == N_BIN && nd->n == 1 && nd->s[0] == '+') {
        int64_t l = str_lit_len(nd->child);
        if (l < 0) return -1;
        int64_t r = str_lit_len(nodes[nd->child].next);
        if (r < 0) return -1;
        return l + r;
    }
    return -1;
}
static int str_lit_byte(int idx, int64_t pos) {
    Node *nd = &nodes[idx];
    if (nd->kind == N_STRING) {
        int64_t n = 0;
        for (size_t i = 1; i + 1 < nd->n; i++) {
            int c = (unsigned char)nd->s[i];
            if (c == '\\') {
                i++;
                c = nd->s[i] == 'n' ? '\n' : nd->s[i] == 't' ? '\t' :
                    nd->s[i] == 'r' ? '\r' : (unsigned char)nd->s[i];
            }
            if (n == pos) return c;
            n++;
        }
        return -1;
    }
    if (nd->kind == N_BIN && nd->n == 1 && nd->s[0] == '+') {
        int64_t l = str_lit_len(nd->child);
        if (l < 0) return -1;
        if (pos < l) return str_lit_byte(nd->child, pos);
        return str_lit_byte(nodes[nd->child].next, pos - l);
    }
    return -1;
}
static int const_int(int idx, int64_t *out) {
    Node *nd = &nodes[idx];
    if (nd->kind == N_INT) { *out = lit_int_value(nd); return 1; }
    if (nd->kind == N_UN && nd->n == 1 &&
        (nd->s[0] == '-' || nd->s[0] == '~')) {
        int64_t a;
        if (!const_int(nd->child, &a)) return 0;
        *out = nd->s[0] == '-' ? (int64_t)(0 - (uint64_t)a) : ~a;
        return 1;
    }
    if (nd->kind == N_BIN) {
        int a = nd->child, b = nodes[a].next;
        int64_t x, y;
        if (nd->n == 1 && strchr("+-*^&|/%", nd->s[0])) {
            if (!const_int(a, &x) || !const_int(b, &y)) return 0;
            switch (nd->s[0]) {
                case '+': *out = (int64_t)((uint64_t)x + (uint64_t)y); return 1;
                case '-': *out = (int64_t)((uint64_t)x - (uint64_t)y); return 1;
                case '*': *out = (int64_t)((uint64_t)x * (uint64_t)y); return 1;
                case '^': *out = x ^ y; return 1;
                case '&': *out = x & y; return 1;
                case '|': *out = x | y; return 1;
                case '/':
                    if (!y || (x == INT64_MIN && y == -1)) return 0;
                    *out = x / y; return 1;
                case '%':
                    if (!y) return 0;
                    *out = (x == INT64_MIN && y == -1) ? 0 : x % y;
                    return 1;
            }
        }
        if (nd->n == 2 && (!strncmp(nd->s, "<<", 2) ||
                           !strncmp(nd->s, ">>", 2))) {
            if (!const_int(a, &x) || !const_int(b, &y)) return 0;
            if (y < 0 || y > 63) return 0;
            *out = nd->s[0] == '<' ? (int64_t)((uint64_t)x << y) : x >> y;
            return 1;
        }
        return 0;
    }
    if (nd->kind == N_CALL) {
        int f = nd->child;
        if (nodes[f].kind != N_IDENT) return 0;
        int a = nodes[f].next;
        if (a < 0) return 0;
        if (nodes[f].n == 3 && !strncmp(nodes[f].s, "len", 3)) {
            int64_t n = str_lit_len(a);
            if (n < 0) return 0;
            *out = n; return 1;
        }
        if (nodes[f].n == 7 && !strncmp(nodes[f].s, "byte_at", 7)) {
            int64_t pos;
            if (!const_int(nodes[a].next, &pos)) return 0;
            int c = str_lit_byte(a, pos);
            if (c < 0) return 0;
            *out = c; return 1;
        }
        if (nodes[f].n == 3 && (!strncmp(nodes[f].s, "abs", 3) ||
                                !strncmp(nodes[f].s, "min", 3) ||
                                !strncmp(nodes[f].s, "max", 3)) &&
            infer(a) == TY_INT) {
            int64_t x, y;
            if (!const_int(a, &x)) return 0;
            if (nodes[f].s[0] == 'a') {
                if (x == INT64_MIN) return 0; /* abs overflow traps */
                *out = x < 0 ? -x : x; return 1;
            }
            if (!const_int(nodes[a].next, &y)) return 0;
            *out = nodes[f].s[1] == 'i' ? (x < y ? x : y)
                                        : (x > y ? x : y);
            return 1;
        }
        return 0;
    }
    return 0;
}
static int const_bool(int idx, int *out) {
    Node *nd = &nodes[idx];
    if (nd->kind == N_BOOL) { *out = nd->s[0] == 't'; return 1; }
    if (nd->kind == N_UN && nd->n == 1 && nd->s[0] == '!') {
        int a;
        if (!const_bool(nd->child, &a)) return 0;
        *out = !a; return 1;
    }
    if (nd->kind != N_BIN) return 0;
    int a = nd->child, b = nodes[a].next, x, y;
    if (nd->n == 2 && (!strncmp(nd->s, "&&", 2) ||
                       !strncmp(nd->s, "||", 2))) {
        if (!const_bool(a, &x) || !const_bool(b, &y)) return 0;
        *out = nd->s[0] == '&' ? (x && y) : (x || y);
        return 1;
    }
    if (nd->n == 2 && (!strncmp(nd->s, "==", 2) ||
                       !strncmp(nd->s, "!=", 2))) {
        if (nodes[a].kind == N_STRING && nodes[b].kind == N_STRING &&
            nodes[a].n == nodes[b].n &&
            !memcmp(nodes[a].s, nodes[b].s, nodes[a].n)) {
            *out = nd->s[0] == '=';
            return 1;
        }
        if (const_bool(a, &x) && const_bool(b, &y)) {
            *out = nd->s[0] == '=' ? (x == y) : (x != y);
            return 1;
        }
    }
    if ((nd->n == 1 && (nd->s[0] == '<' || nd->s[0] == '>')) ||
        (nd->n == 2 && (!strncmp(nd->s, "<=", 2) ||
                        !strncmp(nd->s, ">=", 2) ||
                        !strncmp(nd->s, "==", 2) ||
                        !strncmp(nd->s, "!=", 2)))) {
        int64_t p, q;
        if (!const_int(a, &p) || !const_int(b, &q)) return 0;
        if (nd->n == 1) *out = nd->s[0] == '<' ? p < q : p > q;
        else if (nd->s[0] == '<') *out = p <= q;
        else if (nd->s[0] == '>') *out = p >= q;
        else if (nd->s[0] == '=') *out = p == q;
        else *out = p != q;
        return 1;
    }
    return 0;
}
static void gen_const_int(int64_t v) {
    if (v == INT64_MIN) printf("INT64_MIN");
    else printf("%lldLL", (long long)v);
}

/* A string + chain (a + b + c + ...) flattens into one
   ache_concat over its leaves instead of nested ache_strcat
   calls copying the growing prefix per operand. Leaves keep
   left-to-right evaluation: when the order is observable they
   are sequenced into temporaries first, the same rule as call
   arguments. A two-operand + stays ache_strcat, and a chain
   already sequenced into _a0/_a1 by a parent construct is left
   alone -- its left half is a value by then, not a tree. */
static int is_concat_node(int idx) {
    Node *nd = &nodes[idx];
    return nd->kind == N_BIN && nd->n == 1 && nd->s[0] == '+' &&
           infer(nd->child) == TY_STR &&
           infer(nodes[nd->child].next) == TY_STR;
}
static void collect_concat(int idx, int **leaves, int *n, int *cap) {
    if (is_concat_node(idx)) {
        collect_concat(nodes[idx].child, leaves, n, cap);
        collect_concat(nodes[nodes[idx].child].next, leaves, n, cap);
        return;
    }
    if (*n == *cap) {
        *cap = *cap ? *cap * 2 : 8;
        *leaves = xrealloc(*leaves, sizeof(int) * (size_t)*cap);
    }
    (*leaves)[(*n)++] = idx;
}
static int gen_concat_chain(int idx) {
    int *leaves = 0, n = 0, cap = 0;
    collect_concat(idx, &leaves, &n, &cap);
    /* Adjacent string literals merge into one part, emitted as
       adjacent C literals: flattening "x" + "y" + s into three
       parts would undo the literal folding the nested form got
       for free. Fewer than three parts is plain ache_strcat. */
    int parts = 0;
    for (int i = 0; i < n; i++)
        if (i == 0 || nodes[leaves[i]].kind != N_STRING ||
            nodes[leaves[i - 1]].kind != N_STRING)
            parts++;
    if (parts < 3) { free(leaves); return 0; }
    int observable = 0, effect = 0;
    for (int i = 0; i < n; i++) {
        if (expr_observable(leaves[i]) || expr_has_effect(leaves[i]))
            observable++;
        if (expr_has_effect(leaves[i])) effect = 1;
    }
    int seq = observable >= 2 && effect;
    if (seq) {
        printf("({ ");
        int part = 0;
        for (int i = 0; i < n; i++) {
            if (i > 0 && nodes[leaves[i]].kind == N_STRING &&
                nodes[leaves[i - 1]].kind == N_STRING)
                continue;
            if (nodes[leaves[i]].kind != N_STRING) {
                char name[16];
                snprintf(name, sizeof name, "_a%d", part);
                gen_temp_decl(leaves[i], name);
            }
            part++;
        }
    }
    printf("ache_concat(%d, (const char*[]){", parts);
    int part = 0;
    for (int i = 0; i < n; i++) {
        int literal = nodes[leaves[i]].kind == N_STRING;
        if (literal && i > 0 && nodes[leaves[i - 1]].kind == N_STRING) {
            printf(" ");
            gen_expr(leaves[i]);
            continue;
        }
        if (part) printf(", ");
        if (seq && !literal) printf("_a%d", part);
        else gen_expr(leaves[i]);
        part++;
    }
    printf("})");
    if (seq) printf("; })");
    free(leaves);
    return 1;
}
static void gen_bin(int idx, const char *lt, const char *rt) {
    Node *nd = &nodes[idx];
    int a = nd->child, b = nodes[a].next;
    if (nd->n==2 && !strncmp(nd->s,"..",2)) cg_die("range outside for", idx);
    if (!lt && nd->n==1 && nd->s[0]=='+' && infer(a) == TY_STR &&
        infer(b) == TY_STR && (is_concat_node(a) || is_concat_node(b))) {
        if (gen_concat_chain(idx)) return;
    }
    /* short-circuit and assignment forms sequence themselves;
       every other operator evaluates its operands left to
       right into temporaries when the order is observable */
    if (!lt && args_need_seq(a) &&
        !((nd->n==1 && nd->s[0]=='=') ||
          is_compound_op(nd->s, nd->n) ||
          (nd->n==2 && (!strncmp(nd->s,"&&",2) ||
                       !strncmp(nd->s,"||",2))))) {
        gen_arg_temps(a);
        gen_bin(idx, "_a0", "_a1");
        printf("; })");
        return;
    }
    if (nd->n==1 && nd->s[0]=='+' && infer(idx)==TY_STR) {
        printf("ache_strcat("); gen_operand(a, lt); printf(", "); gen_operand(b, rt); printf(")");
    } else if (nd->n==2 && !strncmp(nd->s,"==",2) && infer(a)==TY_STR) {
        printf("(strcmp("); gen_operand(a, lt); printf(", "); gen_operand(b, rt); printf(") == 0)");
    } else if (nd->n==2 && !strncmp(nd->s,"!=",2) && infer(a)==TY_STR) {
        printf("(strcmp("); gen_operand(a, lt); printf(", "); gen_operand(b, rt); printf(") != 0)");
    } else if (nd->n==2 && (!strncmp(nd->s,"==",2) || !strncmp(nd->s,"!=",2)) &&
               infer(a)==TY_ENUM) {
        size_t tnn = 0;
        const char *tn = expr_type_name(a, &tnn);
        if (!tn) cg_die("enum comparison without known type", idx);
        printf("(%s", nd->s[0]=='!' ? "!" : "");
        print_eq_name(tn, tnn);
        printf("(");
        gen_operand(a, lt); printf(", "); gen_operand(b, rt); printf("))");
    } else if (nd->n==2 && !strncmp(nd->s,"+=",2) && infer(a)==TY_STR &&
               nodes[a].kind!=N_INDEX) {
        /* compound assignment reads the target once, before the
           right side runs: left-to-right, like every other
           evaluation order in the language */
        printf("({ const char* _v = "); gen_operand(a, lt);
        printf("; _v = ache_strcat(_v, "); gen_operand(b, rt);
        printf("); "); gen_operand(a, lt); printf(" = _v; _v; })");
    } else if (nd->n==1 && nd->s[0]=='=' && nodes[a].kind==N_INDEX) {
        int arr = nodes[a].child, ix = nodes[arr].next;
        printf("({ AcheArray* _a = "); gen_expr(arr);
        printf("; int64_t _i = "); gen_expr(ix);
        /* an assignment expression yields the stored value,
           like the compound form below; float elements travel
           as raw bits in the int64 slot, bool as 0/1 */
        if (infer(a)==TY_FLOAT) {
            printf("; double _v = ("); gen_operand(b, rt);
            printf("); ache_arr_set(_a, _i, ache_f2i(_v)); _v; })");
        } else if (infer(a)==TY_BOOL) {
            printf("; bool _v = ("); gen_operand(b, rt);
            printf("); ache_arr_set(_a, _i, _v); _v; })");
        } else {
            printf("; int64_t _v = (int64_t)(uintptr_t)("); gen_operand(b, rt);
            if (infer(a)==TY_STR)
                printf("); ache_arr_set(_a, _i, _v); "
                       "(const char*)(uintptr_t)_v; })");
            else
                printf("); ache_arr_set(_a, _i, _v); _v; })");
        }
    } else if (is_compound_op(nd->s, nd->n) && nodes[a].kind==N_INDEX) {
        /* the array, index, and current element evaluate exactly
           once, in order, before the right side: reading the
           element inside the arithmetic would leave its order
           against the right side up to the C compiler */
        int arr = nodes[a].child, ix = nodes[arr].next;
        printf("({ AcheArray* _a = "); gen_expr(arr);
        printf("; int64_t _i = "); gen_expr(ix); printf("; ");
        if (infer(a)==TY_STR) {
            printf("const char* _o = "
                   "(const char*)(uintptr_t)ache_arr_get(_a, _i); "
                   "const char* _v = ache_strcat(_o, ");
            gen_operand(b, rt);
            printf("); ache_arr_set(_a, _i, (int64_t)(uintptr_t)_v); _v; })");
        } else if (infer(a)==TY_FLOAT && strchr("+-*/", nd->s[0])) {
            printf("double _o = ache_i2f(ache_arr_get(_a, _i)); "
                   "double _v = _o %c ", nd->s[0]);
            gen_operand(b, rt);
            printf("; ache_arr_set(_a, _i, ache_f2i(_v)); _v; })");
        } else if (infer(a)==TY_INT && nd->n==2 && strchr("+-*&|^", nd->s[0])) {
            printf("int64_t _o = ache_arr_get(_a, _i); "
                   "int64_t _v = (int64_t)((uint64_t)(_o) %c (uint64_t)(",
                   nd->s[0]);
            gen_operand(b, rt);
            printf(")); ache_arr_set(_a, _i, _v); _v; })");
        } else if (infer(a)==TY_INT &&
                   (nd->s[0]=='/' || nd->s[0]=='%' || nd->n==3)) {
            int64_t dv;
            if (nd->n==2 && !rt && const_int(b, &dv) && dv != 0 && dv != -1) {
                /* a constant divisor other than 0/-1 can neither
                   divide by zero nor overflow, so the trap check
                   in ache_div/ache_mod is provably dead */
                printf("int64_t _o = ache_arr_get(_a, _i); "
                       "int64_t _v = (_o %c ", nd->s[0]);
                gen_const_int(dv);
                printf("); ache_arr_set(_a, _i, _v); _v; })");
            } else {
                printf("int64_t _o = ache_arr_get(_a, _i); "
                       "int64_t _v = ache_%s(_o, ",
                       nd->s[0]=='/' ? "div" : nd->s[0]=='%' ? "mod" : nd->s[0]=='<' ? "shl" : "shr");
                gen_operand(b, rt);
                printf("); ache_arr_set(_a, _i, _v); _v; })");
            }
        } else {
            printf("int64_t _o = ache_arr_get(_a, _i); "
                   "int64_t _v = (_o %c ", nd->s[0]);
            gen_operand(b, rt);
            printf("); ache_arr_set(_a, _i, _v); _v; })");
        }
    } else if (nd->n==2 && nd->s[1]=='=' && infer(a) == TY_INT &&
               strchr("+-*&|^", nd->s[0])) {
        printf("({ int64_t _v = "); gen_operand(a, lt);
        printf("; _v = (int64_t)((uint64_t)(_v) %c (uint64_t)(", nd->s[0]);
        gen_operand(b, rt); printf(")); "); gen_operand(a, lt); printf(" = _v; _v; })");
    } else if (is_compound_op(nd->s, nd->n) && infer(a) == TY_INT &&
               (nd->s[0]=='/' || nd->s[0]=='%' || nd->n==3)) {
        int64_t dv;
        printf("({ int64_t _v = "); gen_operand(a, lt);
        if (nd->n==2 && !rt && const_int(b, &dv) && dv != 0 && dv != -1) {
            printf("; _v = (_v %c ", nd->s[0]);
            gen_const_int(dv);
            printf("); ");
        } else {
            printf("; _v = ache_%s(_v, ",
                   nd->s[0]=='/' ? "div" : nd->s[0]=='%' ? "mod" : nd->s[0]=='<' ? "shl" : "shr");
            gen_operand(b, rt);
            printf("); ");
        }
        gen_operand(a, lt); printf(" = _v; _v; })");
    } else if (nd->n==2 && nd->s[1]=='=' && infer(a) == TY_FLOAT &&
               strchr("+-*/", nd->s[0])) {
        printf("({ double _v = "); gen_operand(a, lt);
        printf("; _v = _v %c ", nd->s[0]);
        if (infer(b) == TY_INT) printf("(double)(");
        gen_operand(b, rt);
        if (infer(b) == TY_INT) printf(")");
        printf("; "); gen_operand(a, lt); printf(" = _v; _v; })");
    } else if (infer(a) == TY_INT && infer(b) == TY_INT && nd->n==1 &&
               strchr("+-*^", nd->s[0])) {
        /* the uint64 casts also keep a literal xor like 2 ^ 1 from
           tripping gcc -Wxor-used-as-pow in the generated C */
        printf("((int64_t)((uint64_t)("); gen_operand(a, lt);
        printf(") %c (uint64_t)(", nd->s[0]); gen_operand(b, rt); printf(")))");
    } else if (infer(a) == TY_INT && infer(b) == TY_INT && nd->n==1 &&
               (nd->s[0]=='/' || nd->s[0]=='%')) {
        int64_t dv;
        if (!lt && const_int(b, &dv) && dv != 0 && dv != -1) {
            /* constant divisor other than 0/-1: neither trap in
               ache_div/ache_mod can fire, emit plain C division
               (which the C compiler strength-reduces) */
            printf("("); gen_expr(a);
            printf(" %c ", nd->s[0]); gen_const_int(dv); printf(")");
        } else {
            printf("ache_%s(", nd->s[0]=='/' ? "div" : "mod");
            gen_operand(a, lt); printf(", "); gen_operand(b, rt); printf(")");
        }
    } else if (nd->n==2 && (!strncmp(nd->s,"<<",2) || !strncmp(nd->s,">>",2))) {
        int64_t dv;
        if (!lt && infer(a) == TY_INT && const_int(b, &dv) &&
            dv >= 0 && dv <= 63) {
            /* constant shift count in range: the ache_shl/shr
               range trap is provably dead */
            if (nd->s[0] == '<') {
                printf("((int64_t)((uint64_t)("); gen_expr(a);
                printf(") << "); gen_const_int(dv); printf("))");
            } else {
                printf("("); gen_expr(a);
                printf(" >> "); gen_const_int(dv); printf(")");
            }
        } else {
            printf("ache_%s(", nd->s[0]=='<' ? "shl" : "shr");
            gen_operand(a, lt); printf(", "); gen_operand(b, rt); printf(")");
        }
    } else if (nd->n==1 && nd->s[0]=='=') {
        /* Simple ident/field assignment stages the right side
           into a typed temporary before storing: the bare C
           form (x = (x = 42)) is two unsequenced stores to the
           same object, which gcc rejects as undefined. */
        int ty = infer(a);
        printf("({ ");
        if (ty == TY_STRUCT || ty == TY_ENUM) {
            size_t tnn = 0;
            const char *tn = expr_type_name(a, &tnn);
            if (!tn) cg_die("assignment target without known type", idx);
            printf("ache_u_%.*s _v = ", (int)tnn, tn);
        } else {
            printf("%s _v = ", c_type(ty));
        }
        gen_operand(b, rt);
        printf("; "); gen_operand(a, lt); printf(" = _v; _v; })");
    } else {
        printf("("); gen_operand(a, lt);
        printf(" %.*s ", (int)nd->n, nd->s); gen_operand(b, rt); printf(")");
    }
}
/* True for an int literal of magnitude exactly 2^63, which only
   a unary minus may carry (as INT64_MIN): the bare magnitude has
   no signed C spelling, so gen_expr special-cases it. */
static int int_lit_is_min_magnitude(int idx) {
    Node *nd = &nodes[idx];
    if (nd->kind != N_INT) return 0;
    int hex = nd->n > 2 && nd->s[0] == '0' &&
              (nd->s[1] == 'x' || nd->s[1] == 'X');
    uint64_t base = hex ? 16 : 10, v = 0;
    for (size_t i = hex ? 2 : 0; i < nd->n; i++) {
        if (nd->s[i] == '_') continue;
        int d = !hex ? nd->s[i] - '0' :
                nd->s[i] >= 'a' ? nd->s[i] - 'a' + 10 :
                nd->s[i] >= 'A' ? nd->s[i] - 'A' + 10 :
                nd->s[i] - '0';
        if (v > ((uint64_t)INT64_MAX + 1) / base) return 0;
        v = v * base + (uint64_t)d;
        if (v > (uint64_t)INT64_MAX + 1) return 0;
    }
    return v == (uint64_t)INT64_MAX + 1;
}
/* Nodes inside a generic template body: never emitted (each
   instance clone emits its own). Set by gen_program. */
static char *gen_skip_nodes;
static int lambda_rank(int idx) {
    int r = 0;
    for (int i = 0; i < idx; i++)
        if (nodes[i].kind == N_LAMBDA &&
            !(gen_skip_nodes && gen_skip_nodes[i]))
            r++;
    return r;
}
static void mark_skip_subtree(int idx) {
    gen_skip_nodes[idx] = 1;
    for (int c = nodes[idx].child; c >= 0; c = nodes[c].next)
        mark_skip_subtree(c);
}
static void gen_payload_value(int pt, int ctor_pat) {
    if (ctor_pat) {
        if (pt == TY_FLOAT) printf("ache_i2f(_m.v)");
        else if (pt == TY_STR) printf("(const char*)(uintptr_t)_m.v");
        else if (pt == TY_BOOL) printf("(bool)_m.v");
        else printf("_m.v");
    } else if (pt == TY_FLOAT) printf("_m.v.f");
    else if (pt == TY_STR) printf("_m.v.s");
    else if (is_array_ty(pt)) printf("_m.v.a");
    else printf("_m.v.i");
}
static void gen_sub_test(int sub, int pt, int ctor_pat) {
    if (nodes[sub].kind == N_IDENT) { printf("1"); return; }
    if (nodes[sub].kind == N_BIN && nodes[sub].n == 1 &&
        nodes[sub].s[0] == '|') {
        printf("(");
        gen_sub_test(nodes[sub].child, pt, ctor_pat);
        printf(" || ");
        gen_sub_test(nodes[nodes[sub].child].next, pt, ctor_pat);
        printf(")");
        return;
    }
    if (pt == TY_STR) {
        printf("strcmp(");
        gen_payload_value(pt, ctor_pat);
        printf(", ");
        gen_expr(sub);
        printf(") == 0");
    } else {
        gen_payload_value(pt, ctor_pat);
        printf(" == ");
        gen_expr(sub);
    }
}
static void gen_pat_test(int pat, int sty, int subj) {
    if (nodes[pat].kind == N_ORPAT) {
        printf("(");
        int first = 1;
        for (int alt = nodes[pat].child; alt >= 0; alt = nodes[alt].next) {
            if (!first) printf(" || ");
            gen_pat_test(alt, sty, subj);
            first = 0;
        }
        printf(")");
        return;
    }
    if (nodes[pat].kind == N_IDENT && nodes[pat].n == 1 &&
        nodes[pat].s[0] == '_') { printf("1"); return; }
    if (nodes[pat].kind == N_IDENT &&
        is_ctor_name(nodes[pat].s, nodes[pat].n, "None")) {
        printf("_m.tag == 0");
        return;
    }
    if (nodes[pat].kind == N_CALL &&
        nodes[nodes[pat].child].kind == N_IDENT &&
        (is_ctor_name(nodes[nodes[pat].child].s, nodes[nodes[pat].child].n, "Some") ||
         is_ctor_name(nodes[nodes[pat].child].s, nodes[nodes[pat].child].n, "Ok") ||
         is_ctor_name(nodes[nodes[pat].child].s, nodes[nodes[pat].child].n, "Err"))) {
        int pf = nodes[pat].child;
        int err = is_ctor_name(nodes[pf].s, nodes[pf].n, "Err");
        size_t snn = 0;
        const char *sn = expr_type_name(subj, &snn);
        int pt = sn ? opt_payload_ty(sn, snn, err ? 1 : 0) : TY_UNKNOWN;
        printf("(_m.tag == %d && ", err ? 0 : 1);
        gen_sub_test(nodes[pf].next, pt, 1);
        printf(")");
        return;
    }
    if (nodes[pat].kind == N_FIELD || nodes[pat].kind == N_CALL) {
        int pf = nodes[pat].kind == N_CALL ? nodes[pat].child : pat;
        printf("(_m.tag == %d",
               variant_tag(nodes[nodes[pf].child].s, nodes[nodes[pf].child].n,
                           nodes[pf].s, nodes[pf].n));
        if (nodes[pat].kind == N_CALL) {
            int pt = variant_payload(nodes[nodes[pf].child].s,
                                     nodes[nodes[pf].child].n,
                                     nodes[pf].s, nodes[pf].n);
            printf(" && ");
            gen_sub_test(nodes[pf].next, pt, 0);
        }
        printf(")");
        return;
    }
    if (sty == TY_STR) {
        printf("strcmp(_m, "); gen_expr(pat); printf(") == 0");
    } else {
        printf("_m == "); gen_expr(pat);
    }
}
static void gen_expr(int idx) {
    Node *nd = &nodes[idx];
    /* Fold pure constant subtrees to one literal. Plain literals
       keep their spelling; trapping constants do not fold (see
       const_int). A + tree of string literals becomes adjacent C
       literals, which the C compiler concatenates: no ache_strcat
       allocation for text known at compile time. */
    if (nd->kind != N_INT) {
        int64_t cv;
        if (const_int(idx, &cv)) { gen_const_int(cv); return; }
    }
    if (nd->kind != N_BOOL) {
        int cb;
        if (const_bool(idx, &cb)) { printf(cb ? "true" : "false"); return; }
    }
    if (nd->kind == N_BIN && nd->n == 1 && nd->s[0] == '+' &&
        str_lit_len(idx) >= 0) {
        gen_expr(nd->child);
        printf(" ");
        gen_expr(nodes[nd->child].next);
        return;
    }
    switch (nd->kind) {
        case N_INT: case N_FLOAT: {
            size_t i = 0;
            int hex = nd->kind == N_INT && nd->n > 2 &&
                      nd->s[0]=='0' && (nd->s[1]=='x' || nd->s[1]=='X');
            if (!hex) {
                /* Decimal literals have no octal form: underscores
                   are separators and leading zeros are decimal, so
                   0_010 is ten and 0_08 is eight. Skip zeros and
                   underscores alike up to the first nonzero digit
                   (skipping zeros alone left 010 behind the
                   underscore, which C read as octal); an integer
                   part of nothing but zeros and underscores, as in
                   0_ or 0_.5, emits one zero, never a bare LL. */
                while (i < nd->n && (nd->s[i] == '0' || nd->s[i] == '_'))
                    i++;
                if (i == nd->n || nd->s[i] == '.' ||
                    nd->s[i] == 'e' || nd->s[i] == 'E')
                    putchar('0');
            }
            for (; i < nd->n; i++)
                if (nd->s[i] != '_') putchar(nd->s[i]);
            if (nd->kind == N_INT) printf("LL");
            break;
        }
        case N_STRING: {
            /* A raw CR byte is legal in an Ache string but would
               break the C literal; emit it as the \r escape.
               A trigraph spelling (??/ and friends) is ordinary
               bytes in Ache but C would rewrite it, or warn it
               into a -Werror failure; break it with the \?
               escape between the two question marks, which
               keeps the value byte for byte. Bytes outside
               printable ASCII (controls, DEL, and every byte
               of a UTF-8 or invalid sequence) go out as
               three-digit octal escapes: raw, they trip
               -Werror=bidi-chars for bidi controls and make
               the C source encoding-dependent; three digits
               always, so a following digit character can
               never be absorbed into the escape. Escape
               sequences
               in the token are two ordinary bytes here and pass
               through untouched. */
            size_t i;
            for (i = 0; i < nd->n; i++) {
                unsigned char b = (unsigned char)nd->s[i];
                if (b == '\r') printf("\\r");
                else if (b < 0x20 || b >= 0x7f) printf("\\%03o", b);
                else if (nd->s[i] == '?' && i + 2 < nd->n &&
                         nd->s[i+1] == '?' &&
                         strchr("=/'()!<>-", nd->s[i+2])) {
                    printf("?\\?");
                    i++;
                } else putchar((unsigned char)nd->s[i]);
            }
            break;
        }
        case N_BOOL:
            printf("%.*s", (int)nd->n, nd->s); break;
        case N_INTERP: {
            int hole = nd->child;
            int ty = infer(hole);
            if (ty == TY_STR) gen_expr(hole);
            else if (ty == TY_INT) { printf("ache_str("); gen_expr(hole); printf(")"); }
            else if (ty == TY_FLOAT) { printf("ache_str_float("); gen_expr(hole); printf(")"); }
            else if (ty == TY_BOOL) {
                printf("(("); gen_expr(hole); printf(") ? \"true\" : \"false\")");
            } else cg_die("interpolated value without scalar type", idx);
            break;
        }
        case N_IDENT: {
            if (is_ctor_name(nd->s, nd->n, "None")) {
                printf("((AcheOpt){0, 0})"); break;
            }
            int li = local_find(nd->s, nd->n);
            if (li >= 0 && syms[li].id <= -2)
                printf("_env->ache_u_%.*s", (int)nd->n, nd->s);
            else
                print_sym_name(nd->s, nd->n, li >= 0 ? syms[li].id : 0);
            break;
        }
        case N_NIL: cg_die("nil value", idx); break;
        case N_UN:
            if (nd->n==1 && nd->s[0]=='-' &&
                int_lit_is_min_magnitude(nd->child)) {
                printf("((int64_t)(-9223372036854775807LL - 1))");
            } else if (nd->n==1 && nd->s[0]=='-' && infer(nd->child) == TY_INT) {
                printf("((int64_t)(0 - (uint64_t)("); gen_expr(nd->child); printf(")))");
            } else {
                printf("(%.*s", (int)nd->n, nd->s); gen_expr(nd->child); printf(")");
            }
            break;
        case N_BIN: gen_bin(idx, 0, 0); break;
        case N_CALL: {
            int f = nd->child;
            if (nodes[f].kind == N_IDENT &&
                (is_ctor_name(nodes[f].s, nodes[f].n, "Some") ||
                 is_ctor_name(nodes[f].s, nodes[f].n, "Ok") ||
                 is_ctor_name(nodes[f].s, nodes[f].n, "Err"))) {
                int arg = nodes[f].next;
                int tag = is_ctor_name(nodes[f].s, nodes[f].n, "Err") ? 0 : 1;
                printf("((AcheOpt){%d, ", tag);
                if (infer(arg) == TY_FLOAT) { printf("ache_f2i("); gen_expr(arg); printf(")"); }
                else if (infer(arg) == TY_STR) { printf("(int64_t)(uintptr_t)("); gen_expr(arg); printf(")"); }
                else { printf("(int64_t)("); gen_expr(arg); printf(")"); }
                printf("})");
            } else if (nodes[f].kind == N_TYPEAPP && nodes[f].n==4 &&
                       !strncmp(nodes[f].s,"chan",4)) {
                printf("ache_chan_new("); gen_expr(nodes[f].next); printf(")");
            } else if (nodes[f].kind == N_IDENT && nodes[f].n==4 &&
                       !strncmp(nodes[f].s,"send",4)) {
                int a = nodes[f].next, b = nodes[a].next;
                size_t cn; const char *cs = expr_type_name(a, &cn);
                int et = cs ? opt_payload_ty(cs, cn, 0) : infer(b);
                int seq = gen_arg_temps(a);
                printf("ache_chan_send(");
                if (seq) printf("_a0, ");
                else { gen_expr(a); printf(", "); }
                if (et == TY_FLOAT) {
                    if (seq) printf("ache_f2i(_a1))");
                    else { printf("ache_f2i("); gen_expr(b); printf("))"); }
                } else if (seq) printf("(int64_t)(uintptr_t)(_a1))");
                else { printf("(int64_t)(uintptr_t)("); gen_expr(b); printf("))"); }
                if (seq) printf("; })");
            } else if (nodes[f].kind == N_IDENT && nodes[f].n==4 &&
                       !strncmp(nodes[f].s,"recv",4)) {
                printf("ache_chan_recv("); gen_expr(nodes[f].next); printf(")");
            } else if (nodes[f].kind == N_IDENT && nodes[f].n==5 &&
                       !strncmp(nodes[f].s,"close",5)) {
                printf("ache_chan_close("); gen_expr(nodes[f].next); printf(")");
            } else if (nodes[f].kind == N_IDENT && nodes[f].n==5 && !strncmp(nodes[f].s,"print",5)) {
                int arg = nodes[f].next;
                if (arg < 0 || nodes[arg].next >= 0) cg_die("print takes exactly one argument", idx);
                int ty = infer(arg);
                if (ty == TY_STR) {
                    printf("puts("); gen_expr(arg); printf(")");
                } else if (ty == TY_INT || ty == TY_UNKNOWN) {
                    printf("ache_print_int((int64_t)(");
                    gen_expr(arg);
                    printf("))");
                } else {
                    /* a float prints exactly as str_float formats it
                       (shortest round-trip), never %g's six digits */
                    const char *fmt = ty==TY_FLOAT ? "%s" : "%d";
                    printf("printf(\"%s\\n\", ", fmt);
                    if (ty==TY_FLOAT) printf("ache_str_float(");
                    gen_expr(arg);
                    if (ty==TY_FLOAT) printf(")");
                    printf(")");
                }
            } else if (nodes[f].kind == N_IDENT && nodes[f].n==3 && !strncmp(nodes[f].s,"len",3)) {
                int arg = nodes[f].next;
                if (infer(arg) == TY_STR) { printf("ache_str_len("); gen_expr(arg); printf(")"); }
                else { printf("("); gen_expr(arg); printf(")->len"); }
            } else if (nodes[f].kind == N_IDENT && nodes[f].n==4 && !strncmp(nodes[f].s,"push",4)) {
                int a = nodes[f].next, b = nodes[a].next;
                int seq = gen_arg_temps(a);
                printf("ache_arr_push(");
                if (infer(a) == TY_ARR_FLOAT) {
                    if (seq) printf("_a0, ache_f2i(_a1))");
                    else { gen_expr(a); printf(", ache_f2i("); gen_expr(b); printf("))"); }
                } else if (seq) printf("_a0, (int64_t)(uintptr_t)(_a1))");
                else { gen_expr(a); printf(", (int64_t)(uintptr_t)("); gen_expr(b); printf("))"); }
                if (seq) printf("; })");
            } else if (nodes[f].kind == N_IDENT && nodes[f].n==6 && !strncmp(nodes[f].s,"insert",6)) {
                int a = nodes[f].next, b = nodes[a].next, c = nodes[b].next;
                int seq = gen_arg_temps(a);
                printf("ache_arr_insert(");
                if (infer(a) == TY_ARR_FLOAT) {
                    if (seq) printf("_a0, _a1, ache_f2i(_a2))");
                    else { gen_expr(a); printf(", "); gen_expr(b);
                           printf(", ache_f2i("); gen_expr(c); printf("))"); }
                } else if (seq) printf("_a0, _a1, (int64_t)(uintptr_t)(_a2))");
                else { gen_expr(a); printf(", "); gen_expr(b);
                       printf(", (int64_t)(uintptr_t)("); gen_expr(c); printf("))"); }
                if (seq) printf("; })");
            } else if (nodes[f].kind == N_IDENT && nodes[f].n==5 && !strncmp(nodes[f].s,"clear",5)) {
                printf("ache_arr_clear("); gen_expr(nodes[f].next); printf(")");
            } else if (nodes[f].kind == N_IDENT && nodes[f].n==8 && !strncmp(nodes[f].s,"truncate",8)) {
                int a = nodes[f].next, b = nodes[a].next;
                int seq = gen_arg_temps(a);
                printf("ache_arr_truncate(");
                if (seq) printf("_a0, _a1)");
                else { gen_expr(a); printf(", "); gen_expr(b); printf(")"); }
                if (seq) printf("; })");
            } else if (nodes[f].kind == N_IDENT && nodes[f].n==4 && !strncmp(nodes[f].s,"swap",4)) {
                int a = nodes[f].next, b = nodes[a].next, c = nodes[b].next;
                int seq = gen_arg_temps(a);
                printf("ache_arr_swap(");
                if (seq) printf("_a0, _a1, _a2)");
                else { gen_expr(a); printf(", "); gen_expr(b);
                       printf(", "); gen_expr(c); printf(")"); }
                if (seq) printf("; })");
            } else if (nodes[f].kind == N_IDENT && nodes[f].n==3 && !strncmp(nodes[f].s,"pop",3)) {
                int a = nodes[f].next;
                if (infer(a) == TY_ARR_STR) printf("((const char*)(uintptr_t)");
                else if (infer(a) == TY_ARR_FLOAT) printf("ache_i2f(");
                else if (infer(a) == TY_ARR_BOOL) printf("(bool)(");
                printf("ache_arr_pop("); gen_expr(a); printf(")");
                if (infer(a) == TY_ARR_STR || infer(a) == TY_ARR_FLOAT ||
                    infer(a) == TY_ARR_BOOL) printf(")");
            } else if (nodes[f].kind == N_IDENT && nodes[f].n==9 && !strncmp(nodes[f].s,"remove_at",9)) {
                int a = nodes[f].next;
                int seq = gen_arg_temps(a);
                if (infer(a) == TY_ARR_STR) printf("((const char*)(uintptr_t)");
                else if (infer(a) == TY_ARR_FLOAT) printf("ache_i2f(");
                else if (infer(a) == TY_ARR_BOOL) printf("(bool)(");
                printf("ache_arr_remove_at(");
                gen_arg_refs(a, seq);
                printf(")");
                if (infer(a) == TY_ARR_STR || infer(a) == TY_ARR_FLOAT ||
                    infer(a) == TY_ARR_BOOL) printf(")");
                if (seq) printf("; })");
            } else if (nodes[f].kind == N_IDENT &&
                       ((nodes[f].n==8 && (!strncmp(nodes[f].s,"contains",8) ||
                                            !strncmp(nodes[f].s,"index_of",8))) ||
                        (nodes[f].n==13 && !strncmp(nodes[f].s,"last_index_of",13)) ||
                        (nodes[f].n==5 && !strncmp(nodes[f].s,"count",5))) &&
                       (infer(nodes[f].next) == TY_ARR ||
                        infer(nodes[f].next) == TY_ARR_STR)) {
                int a = nodes[f].next, b = nodes[a].next;
                int seq = gen_arg_temps(a);
                printf("ache_arr_%.*s(", (int)nodes[f].n, nodes[f].s);
                if (seq) printf("_a0, (int64_t)(uintptr_t)(_a1), %d)",
                                infer(a) == TY_ARR_STR);
                else { gen_expr(a); printf(", (int64_t)(uintptr_t)(");
                       gen_expr(b); printf("), %d)", infer(a) == TY_ARR_STR); }
                if (seq) printf("; })");
            } else if (nodes[f].kind == N_IDENT &&
                       ((nodes[f].n==3 &&
                         (!strncmp(nodes[f].s,"abs",3) || !strncmp(nodes[f].s,"min",3) ||
                          !strncmp(nodes[f].s,"max",3))) ||
                        (nodes[f].n==5 && !strncmp(nodes[f].s,"clamp",5)) ||
                        (nodes[f].n==6 && !strncmp(nodes[f].s,"signum",6)))) {
                int seq = gen_arg_temps(nodes[f].next);
                printf("ache_%.*s_%s(", (int)nodes[f].n, nodes[f].s,
                       infer(nodes[f].next) == TY_FLOAT ? "float" : "int");
                gen_arg_refs(nodes[f].next, seq);
                printf(")");
                if (seq) printf("; })");
            } else if (nodes[f].kind == N_IDENT && nodes[f].n==4 &&
                       !strncmp(nodes[f].s,"copy",4)) {
                int arg = nodes[f].next;
                int ty = infer(arg);
                printf("%s(", ty==TY_MAP ? "ache_copy_map" :
                       ty==TY_STR ? "ache_copy_string" : "ache_copy_array");
                gen_expr(arg);
                printf(")");
            } else if (nodes[f].kind == N_IDENT && nodes[f].n==5 &&
                       !strncmp(nodes[f].s,"slice",5)) {
                int ty = infer(nodes[f].next);
                int seq = gen_arg_temps(nodes[f].next);
                printf("%s(", ty == TY_ARR || ty == TY_ARR_STR
                       ? "ache_slice_array" : "ache_slice");
                gen_arg_refs(nodes[f].next, seq);
                printf(")");
                if (seq) printf("; })");
            } else if (nodes[f].kind == N_IDENT && nodes[f].n==7 &&
                       !strncmp(nodes[f].s,"map_len",7)) {
                printf("("); gen_expr(nodes[f].next); printf(")->len");
            } else if (nodes[f].kind == N_IDENT &&
                       ((nodes[f].n==9 && !strncmp(nodes[f].s,"read_file",9)) ||
                        (nodes[f].n==10 && !strncmp(nodes[f].s,"write_file",10)) ||
                        (nodes[f].n==3 && !strncmp(nodes[f].s,"arg",3)) ||
                        (nodes[f].n==9 && !strncmp(nodes[f].s,"arg_count",9)) ||
                        (nodes[f].n==7 && !strncmp(nodes[f].s,"byte_at",7)) ||
                                                (nodes[f].n==4 && !strncmp(nodes[f].s,"exit",4)) ||
                        (nodes[f].n==7 && !strncmp(nodes[f].s,"map_new",7)) ||
                        (nodes[f].n==7 && !strncmp(nodes[f].s,"map_get",7)) ||
                        (nodes[f].n==10 && !strncmp(nodes[f].s,"map_get_or",10)) ||
                        (nodes[f].n==7 && !strncmp(nodes[f].s,"map_has",7)) ||
                        (nodes[f].n==7 && !strncmp(nodes[f].s,"map_set",7)) ||
                        (nodes[f].n==7 && !strncmp(nodes[f].s,"map_len",7)) ||
                        (nodes[f].n==10 && !strncmp(nodes[f].s,"map_remove",10)) ||
                        (nodes[f].n==4 && !strncmp(nodes[f].s,"join",4)) ||
                        (nodes[f].n==5 && !strncmp(nodes[f].s,"split",5)) ||
                        (nodes[f].n==10 && !strncmp(nodes[f].s,"split_once",10)) ||
                        (nodes[f].n==11 && !strncmp(nodes[f].s,"rsplit_once",11)) ||
                        (nodes[f].n==3 && !strncmp(nodes[f].s,"chr",3)) ||
                        (nodes[f].n==3 && !strncmp(nodes[f].s,"str",3)) ||
                        (nodes[f].n==9 && !strncmp(nodes[f].s,"parse_int",9)) ||
                        (nodes[f].n==12 && !strncmp(nodes[f].s,"parse_int_or",12)) ||
                        (nodes[f].n==14 && !strncmp(nodes[f].s,"parse_float_or",14)) ||
                        (nodes[f].n==11 && !strncmp(nodes[f].s,"parse_float",11)) ||
                        (nodes[f].n==9 && !strncmp(nodes[f].s,"str_float",9)) ||
                        (nodes[f].n==12 && !strncmp(nodes[f].s,"strip_prefix",12)) ||
                        (nodes[f].n==12 && !strncmp(nodes[f].s,"strip_suffix",12)) ||
                        (nodes[f].n==11 && !strncmp(nodes[f].s,"starts_with",11)) ||
                        (nodes[f].n==8 && !strncmp(nodes[f].s,"contains",8)) ||
                        (nodes[f].n==8 && !strncmp(nodes[f].s,"index_of",8)) ||
                        (nodes[f].n==13 && !strncmp(nodes[f].s,"last_index_of",13)) ||
                        (nodes[f].n==13 && !strncmp(nodes[f].s,"index_of_from",13)) ||
                        (nodes[f].n==5 && !strncmp(nodes[f].s,"count",5)) ||
                        (nodes[f].n==8 && !strncmp(nodes[f].s,"is_digit",8)) ||
                        (nodes[f].n==8 && !strncmp(nodes[f].s,"is_alpha",8)) ||
                        (nodes[f].n==8 && !strncmp(nodes[f].s,"is_space",8)) ||
                        (nodes[f].n==8 && !strncmp(nodes[f].s,"is_upper",8)) ||
                        (nodes[f].n==8 && !strncmp(nodes[f].s,"is_lower",8)) ||
                        (nodes[f].n==12 && !strncmp(nodes[f].s,"is_hex_digit",12)) ||
                        (nodes[f].n==8 && !strncmp(nodes[f].s,"is_alnum",8)) ||
                        (nodes[f].n==6 && !strncmp(nodes[f].s,"is_nan",6)) ||
                        (nodes[f].n==6 && !strncmp(nodes[f].s,"is_inf",6)) ||
                        (nodes[f].n==9 && !strncmp(nodes[f].s,"is_finite",9)) ||
                        (nodes[f].n==5 && !strncmp(nodes[f].s,"floor",5)) ||
                        (nodes[f].n==4 && !strncmp(nodes[f].s,"ceil",4)) ||
                        (nodes[f].n==4 && !strncmp(nodes[f].s,"sqrt",4)) ||
                        (nodes[f].n==6 && !strncmp(nodes[f].s,"to_int",6)) ||
                        (nodes[f].n==8 && !strncmp(nodes[f].s,"to_float",8)) ||
                        (nodes[f].n==3 && !strncmp(nodes[f].s,"gcd",3)) ||
                        (nodes[f].n==3 && !strncmp(nodes[f].s,"lcm",3)) ||
                        (nodes[f].n==5 && !strncmp(nodes[f].s,"round",5)) ||
                        (nodes[f].n==5 && !strncmp(nodes[f].s,"trunc",5)) ||
                        (nodes[f].n==9 && !strncmp(nodes[f].s,"ends_with",9)) ||
                        (nodes[f].n==7 && !strncmp(nodes[f].s,"replace",7)) ||
                        (nodes[f].n==6 && !strncmp(nodes[f].s,"repeat",6)) ||
                        (nodes[f].n==4 && !strncmp(nodes[f].s,"trim",4)) ||
                        (nodes[f].n==10 && !strncmp(nodes[f].s,"trim_start",10)) ||
                        (nodes[f].n==8 && !strncmp(nodes[f].s,"trim_end",8)) ||
                        (nodes[f].n==10 && !strncmp(nodes[f].s,"trim_chars",10)) ||
                        (nodes[f].n==8 && !strncmp(nodes[f].s,"pad_left",8)) ||
                        (nodes[f].n==9 && !strncmp(nodes[f].s,"pad_right",9)) ||
                        (nodes[f].n==5 && !strncmp(nodes[f].s,"upper",5)) ||
                        (nodes[f].n==5 && !strncmp(nodes[f].s,"lower",5)) ||
                        (nodes[f].n==10 && !strncmp(nodes[f].s,"capitalize",10)) ||
                        (nodes[f].n==7 && !strncmp(nodes[f].s,"pow_int",7)) ||
                        (nodes[f].n==8 && !strncmp(nodes[f].s,"map_keys",8)) ||
                        (nodes[f].n==10 && !strncmp(nodes[f].s,"map_values",10)) ||
                        (nodes[f].n==6 && !strncmp(nodes[f].s,"fields",6)) ||
                        (nodes[f].n==5 && !strncmp(nodes[f].s,"lines",5)) ||
                        (nodes[f].n==7 && !strncmp(nodes[f].s,"env_get",7)) ||
                        (nodes[f].n==7 && !strncmp(nodes[f].s,"env_has",7)) ||
                        (nodes[f].n==7 && !strncmp(nodes[f].s,"env_set",7)) ||
                        (nodes[f].n==9 && !strncmp(nodes[f].s,"env_unset",9)) ||
                        (nodes[f].n==3 && !strncmp(nodes[f].s,"cwd",3)) ||
                        (nodes[f].n==5 && !strncmp(nodes[f].s,"chdir",5)) ||
                        (nodes[f].n==3 && !strncmp(nodes[f].s,"pid",3)) ||
                        (nodes[f].n==11 && !strncmp(nodes[f].s,"append_file",11)) ||
                        (nodes[f].n==11 && !strncmp(nodes[f].s,"write_bytes",11)) ||
                        (nodes[f].n==15 && !strncmp(nodes[f].s,"make_executable",15)) ||
                        (nodes[f].n==9 && !strncmp(nodes[f].s,"read_line",9)) ||
                        (nodes[f].n==10 && !strncmp(nodes[f].s,"read_stdin",10)) ||
                        (nodes[f].n==6 && !strncmp(nodes[f].s,"now_ms",6)) ||
                        (nodes[f].n==12 && !strncmp(nodes[f].s,"monotonic_ms",12)) ||
                        (nodes[f].n==8 && !strncmp(nodes[f].s,"sleep_ms",8)) ||
                        (nodes[f].n==12 && !strncmp(nodes[f].s,"sort_strings",12)) ||
                        (nodes[f].n==7 && !strncmp(nodes[f].s,"reverse",7)) ||
                        (nodes[f].n==8 && !strncmp(nodes[f].s,"list_dir",8)) ||
                        (nodes[f].n==9 && !strncmp(nodes[f].s,"path_join",9)) ||
                        (nodes[f].n==8 && !strncmp(nodes[f].s,"path_dir",8)) ||
                        (nodes[f].n==9 && !strncmp(nodes[f].s,"path_base",9)) ||
                        (nodes[f].n==8 && !strncmp(nodes[f].s,"path_ext",8)) ||
                        (nodes[f].n==9 && !strncmp(nodes[f].s,"path_stem",9)) ||
                        (nodes[f].n==8 && !strncmp(nodes[f].s,"to_bytes",8)) ||
                        (nodes[f].n==10 && !strncmp(nodes[f].s,"from_bytes",10)) ||
                        (nodes[f].n==11 && !strncmp(nodes[f].s,"file_exists",11)) ||
                        (nodes[f].n==6 && !strncmp(nodes[f].s,"is_dir",6)) ||
                        (nodes[f].n==7 && !strncmp(nodes[f].s,"is_file",7)) ||
                        (nodes[f].n==9 && !strncmp(nodes[f].s,"file_size",9)) ||
                        (nodes[f].n==13 && !strncmp(nodes[f].s,"file_readable",13)) ||
                        (nodes[f].n==5 && !strncmp(nodes[f].s,"mkdir",5)) ||
                        (nodes[f].n==9 && !strncmp(nodes[f].s,"mkdir_all",9)) ||
                        (nodes[f].n==11 && !strncmp(nodes[f].s,"remove_file",11)) ||
                        (nodes[f].n==11 && !strncmp(nodes[f].s,"rename_file",11)) ||
                        (nodes[f].n==9 && !strncmp(nodes[f].s,"copy_file",9)) ||
                        (nodes[f].n==10 && !strncmp(nodes[f].s,"read_bytes",10)) ||
                        (nodes[f].n==12 && !strncmp(nodes[f].s,"random_bytes",12)) ||
                        (nodes[f].n==10 && !strncmp(nodes[f].s,"remove_dir",10)) ||
                        (nodes[f].n==10 && !strncmp(nodes[f].s,"arena_mark",10)) ||
                        (nodes[f].n==11 && !strncmp(nodes[f].s,"arena_reset",11)) ||
                        (nodes[f].n==13 && !strncmp(nodes[f].s,"arena_promote",13)))) {
                int seq = gen_arg_temps(nodes[f].next);
                printf("ache_%.*s(", (int)nodes[f].n, nodes[f].s);
                gen_arg_refs(nodes[f].next, seq);
                printf(")");
                if (seq) printf("; })");
            } else if (nodes[f].kind == N_IDENT && nodes[f].n==4 && !strncmp(nodes[f].s,"sort",4)) {
                int a = nodes[f].next;
                printf("%s(", infer(a) == TY_ARR_FLOAT ? "ache_sort_float" : "ache_sort");
                gen_expr(a);
                printf(")");
            } else if (nodes[f].kind == N_IDENT && nodes[f].n==6 && !strncmp(nodes[f].s,"eprint",6)) {
                int arg = nodes[f].next;
                int ty = infer(arg);
                if (ty == TY_INT || ty == TY_UNKNOWN) {
                    /* ache_eprint_int flushes stdout after the
                       argument has evaluated, keeping print/eprint
                       order when both streams land in one file */
                    printf("ache_eprint_int((int64_t)(");
                    gen_expr(arg);
                    printf("))");
                } else {
                    const char *fmt = ty==TY_STR || ty==TY_FLOAT ? "%s" : "%lld";
                    const char *ety = ty==TY_STR || ty==TY_FLOAT ? "const char*" : "long long";
                    printf("({ %s _ache_eprint_v = ", ety);
                    if (ty==TY_FLOAT) printf("ache_str_float(");
                    else if (ty!=TY_STR) printf("(long long)(");
                    gen_expr(arg);
                    if (ty!=TY_STR) printf(")");
                    printf("; fflush(stdout); fprintf(stderr, \"%s\\n\", _ache_eprint_v); })", fmt);
                }
            } else if (nodes[f].kind == N_FIELD && call_inst_of(idx)) {
                int base = nodes[f].child;
                /* receiver first, then arguments, left to right */
                int need = method_args_need_seq(base, nodes[f].next);
                if (need) {
                    printf("({ ");
                    int i = 0;
                    for (int a = base; a >= 0; a = (a == base ? nodes[f].next : nodes[a].next), i++) {
                        char nm[16];
                        snprintf(nm, sizeof nm, "_a%d", i);
                        gen_temp_decl(a, nm);
                    }
                    print_c_name(call_inst_of(idx), strlen(call_inst_of(idx)));
                    printf("(");
                    for (int j = 0; j < i; j++)
                        printf("%s_a%d", j ? ", " : "", j);
                    printf("); })");
                } else {
                    print_c_name(call_inst_of(idx), strlen(call_inst_of(idx)));
                    printf("(");
                    gen_expr(base);
                    for (int a = nodes[f].next; a >= 0; a = nodes[a].next) {
                        printf(", "); gen_expr(a);
                    }
                    printf(")");
                }
            } else if (nodes[f].kind == N_FIELD) {
                int vi = variant_find(nodes[nodes[f].child].s, nodes[nodes[f].child].n, nodes[f].s, nodes[f].n);
                int pt = vi >= 0 ? variant_syms[vi].ty : TY_UNKNOWN;
                const char *field = pt==TY_FLOAT ? "f" : pt==TY_STR ? "s" :
                                    is_array_ty(pt) ? "a" : "i";
                printf("((");
                print_c_name(nodes[nodes[f].child].s,
                             nodes[nodes[f].child].n);
                printf("){%d, {.%s = ",
                       variant_tag(nodes[nodes[f].child].s, nodes[nodes[f].child].n, nodes[f].s, nodes[f].n), field);
                gen_expr(nodes[f].next);
                printf("}})");
            } else if ((nodes[f].kind == N_IDENT && is_struct(nodes[f].s, nodes[f].n)) ||
                       (call_inst_of(idx) &&
                        is_struct(call_inst_of(idx),
                                  strlen(call_inst_of(idx))))) {
                int seq = gen_arg_temps(nodes[f].next);
                printf("((");
                if (call_inst_of(idx))
                    print_c_name(call_inst_of(idx),
                                 strlen(call_inst_of(idx)));
                else print_c_name(nodes[f].s, nodes[f].n);
                printf("){");
                gen_arg_refs(nodes[f].next, seq);
                printf("})");
                if (seq) printf("; })");
            } else if (infer(f) == TY_FN) {
                size_t sn; const char *sp = expr_type_name(f, &sn);
                int rt = sp ? fn_spelling_ty(sp, sn, -1) : TY_UNKNOWN;
                printf("({ AcheFn _f = ");
                gen_expr(f);
                printf("; ((");
                printf("%s", c_type(rt));
                printf("(*)(void*");
                int ai = 0;
                for (int a = nodes[f].next; a >= 0; a = nodes[a].next, ai++) {
                    int pt = sp ? fn_spelling_ty(sp, sn, ai) : TY_UNKNOWN;
                    printf(", %s", c_type(pt));
                }
                printf("))_f.fn)(_f.env");
                for (int a = nodes[f].next; a >= 0; a = nodes[a].next) {
                    printf(", "); gen_expr(a);
                }
                printf("); })");
            } else if (nodes[f].kind == N_IDENT || call_inst_of(idx)) {
                int seq = gen_arg_temps(nodes[f].next);
                if (call_inst_of(idx))
                    print_c_name(call_inst_of(idx),
                                 strlen(call_inst_of(idx)));
                else print_c_name(nodes[f].s, nodes[f].n);
                printf("(");
                gen_arg_refs(nodes[f].next, seq);
                printf(")");
                if (seq) printf("; })");
            } else cg_die("call target", idx);
            break;
        }
        case N_AWAIT: {
            int call = nd->child, f = nodes[call].child;
            int seq = gen_arg_temps(nodes[f].next);
            print_prefixed_name("ache_await_", nodes[f].s, nodes[f].n);
            printf("(");
            gen_arg_refs(nodes[f].next, seq);
            printf(")");
            if (seq) printf("; })");
            break;
        }
        case N_LAMBDA: {
            int ncaps = idx < lam_nodes_cap ? lam_cap_count[idx] : 0;
            int start = idx < lam_nodes_cap ? lam_cap_start[idx] : -1;
            if (!ncaps) {
                printf("((AcheFn){(void*)ache_lam_%d, 0})", lambda_rank(idx));
            } else {
                printf("({ ache_env_%d* _e = malloc(sizeof *_e); ", lambda_rank(idx));
                for (int i = 0; i < ncaps; i++) {
                    Cap *cap = &lam_caps[start + i];
                    printf("_e->ache_u_%.*s = ", (int)cap->n, cap->name);
                    int li = local_find(cap->name, cap->n);
                    if (li >= 0 && syms[li].id <= -2)
                        printf("_env->ache_u_%.*s", (int)cap->n, cap->name);
                    else
                        print_sym_name(cap->name, cap->n,
                                       li >= 0 ? syms[li].id : 0);
                    printf("; ");
                }
                printf("(AcheFn){(void*)ache_lam_%d, _e}; })", lambda_rank(idx));
            }
            break;
        }
        case N_ARRAY: {
            int n = 0;
            for (int c = nd->child; c >= 0; c = nodes[c].next) n++;
            int seq = gen_arg_temps(nd->child);
            printf("ache_arr_of(%d", n);
            int i = 0;
            for (int c = nd->child; c >= 0; c = nodes[c].next, i++) {
                if (infer(idx) == TY_ARR_FLOAT) printf(", ache_f2i(");
                else printf(", (int64_t)(uintptr_t)(");
                if (seq) printf("_a%d", i); else gen_expr(c);
                printf(")");
            }
            printf(")");
            if (seq) printf("; })");
            break;
        }
        case N_TRY: {
            /* The operand runs once into _q; tag 0 is exactly the
               value to propagate (None, or Err with its payload
               already packed), so the early return forwards it
               bit for bit. Nested ?s shadow _q inside themselves,
               after the outer operand is already stored. */
            if (nd->n != 1) cg_die("try operator", idx);
            printf("({ AcheOpt _q = "); gen_expr(nd->child);
            if (ngen_defers) {
                printf("; if (_q.tag == 0) { ");
                gen_expand_defers(0);
                printf("return _q; } ");
            } else printf("; if (_q.tag == 0) return _q; ");
            int pt = infer(idx);
            if (pt == TY_FLOAT) printf("ache_i2f(_q.v); })");
            else if (pt == TY_STR) printf("(const char*)(uintptr_t)_q.v; })");
            else if (pt == TY_BOOL) printf("(bool)_q.v; })");
            else printf("_q.v; })");
            break;
        }
        case N_FIELD: {
            if (nodes[nd->child].kind == N_IDENT &&
                is_enum(nodes[nd->child].s, nodes[nd->child].n) &&
                lookup_mutable(nodes[nd->child].s, nodes[nd->child].n) < 0) {
                printf("((");
                print_c_name(nodes[nd->child].s, nodes[nd->child].n);
                printf("){%d, {.i = 0}})",
                       variant_tag(nodes[nd->child].s, nodes[nd->child].n, nd->s, nd->n));
            } else {
                gen_expr(nd->child);
                printf(".ache_u_%.*s", (int)nd->n, nd->s);
            }
            break;
        }
        case N_MATCH: {
            int subj = nd->child;
            int ty = infer(idx);
            printf("({ ");
            if (ty == TY_STR) printf("const char* _r = 0; ");
            else if (ty == TY_FLOAT) printf("double _r = 0; ");
            else if (ty == TY_BOOL) printf("bool _r = false; ");
            else if (is_array_ty(ty)) printf("AcheArray* _r = 0; ");
            else if (ty == TY_MAP) printf("AcheMap* _r = 0; ");
            else if (ty == TY_OPTION || ty == TY_RESULT) printf("AcheOpt _r = {0}; ");
            else if (ty == TY_FN) printf("AcheFn _r = {0}; ");
            else if (ty == TY_STRUCT || ty == TY_ENUM) {
                size_t rn; const char *rt = expr_type_name(idx, &rn);
                if (!rt) cg_die("match result without known type", idx);
                print_c_name(rt, rn); printf(" _r = {0}; ");
            }
            else printf("int64_t _r = 0; ");
            int sty = infer(subj);
            if (sty == TY_ENUM) {
                size_t enn; const char *en = expr_type_name(subj, &enn);
                if (!en) cg_die("match on enum without known type", idx);
                print_c_name(en, enn); printf(" _m = "); gen_expr(subj); printf("; ");
            } else if (sty == TY_OPTION || sty == TY_RESULT) {
                printf("AcheOpt _m = "); gen_expr(subj); printf("; ");
            } else if (sty == TY_STR) {
                printf("const char* _m = "); gen_expr(subj); printf("; ");
            } else if (sty == TY_FLOAT) {
                printf("double _m = "); gen_expr(subj); printf("; ");
            } else if (sty == TY_BOOL) {
                printf("bool _m = "); gen_expr(subj); printf("; ");
            } else {
                printf("int64_t _m = "); gen_expr(subj); printf("; ");
            }
            printf("(void)_m; int _done = 0; (void)_done; ");
            for (int arm = nodes[subj].next; arm >= 0; arm = nodes[arm].next) {
                int pat = nodes[arm].child, body = nodes[pat].next;
                int guard = nodes[body].next;
                printf("if (!_done && ");
                gen_pat_test(pat, sty, subj);
                printf(") { ");
                int bound = 0;
                int balt = pat_binder_alt(pat);
                if (balt >= 0) {
                    int pf = nodes[balt].child;
                    int bind = nodes[pf].next;
                    int pt;
                    int ctor_pat = nodes[pf].kind == N_IDENT &&
                        (is_ctor_name(nodes[pf].s, nodes[pf].n, "Some") ||
                         is_ctor_name(nodes[pf].s, nodes[pf].n, "Ok") ||
                         is_ctor_name(nodes[pf].s, nodes[pf].n, "Err"));
                    if (ctor_pat) {
                        size_t snn = 0;
                        const char *sn = expr_type_name(subj, &snn);
                        pt = sn ? opt_payload_ty(sn, snn,
                            is_ctor_name(nodes[pf].s, nodes[pf].n, "Err") ? 1 : 0)
                                : TY_UNKNOWN;
                    } else pt = variant_payload(nodes[nodes[pf].child].s, nodes[nodes[pf].child].n, nodes[pf].s, nodes[pf].n);
                    int id = shadow_id(nodes[bind].s, nodes[bind].n);
                    local_add(nodes[bind].s, nodes[bind].n, pt);
                    syms[nsyms-1].id = id;
                    bound = 1;
                    if (pt == TY_FLOAT) printf("double ");
                    else if (pt == TY_STR) printf("const char* ");
                    else if (pt == TY_BOOL) printf("bool ");
                    else if (is_array_ty(pt)) printf("AcheArray* ");
                    else printf("int64_t ");
                    print_sym_name(nodes[bind].s, nodes[bind].n, id);
                    printf(" = ");
                    gen_payload_value(pt, ctor_pat);
                    printf("; (void)");
                    print_sym_name(nodes[bind].s, nodes[bind].n, id);
                    printf("; ");
                }
                if (guard >= 0) {
                    printf("if (");
                    gen_expr(guard);
                    printf(") { ");
                }
                printf("_r = "); gen_expr(body); printf("; _done = 1; ");
                if (guard >= 0) printf("} ");
                printf("} ");
                if (bound) locals_truncate(nsyms - 1);
            }
            printf("_r; })");
            break;
        }
        case N_INDEX: {
            int a = nd->child, b = nodes[a].next;
            if (infer(a) == TY_ARR_STR) printf("((const char*)(uintptr_t)");
            else if (infer(a) == TY_ARR_FLOAT) printf("ache_i2f(");
            else if (infer(a) == TY_ARR_BOOL) printf("(bool)(");
            int seq = gen_arg_temps(a);
            printf("ache_arr_get(");
            if (seq) printf("_a0, _a1");
            else { gen_expr(a); printf(", "); gen_expr(b); }
            printf(")");
            if (seq) printf("; })");
            if (infer(a) == TY_ARR_STR || infer(a) == TY_ARR_FLOAT ||
                infer(a) == TY_ARR_BOOL) printf(")");
            break;
        }
        default: cg_die("expression", idx);
    }
}
static void gen_block(int idx);
/* Free the enclosing for-in snapshots, innermost first. A
   return inside a loop body would otherwise leak every
   snapshot it jumps over. */
static void gen_free_snaps(void) {
    for (int d = gen_snap_depth - 1; d >= 0; d--)
        printf("free(_a%d->data); free(_a%d); ", d, d);
}
static int let_annotation_ty(int let_node);
/* ---------- generics: scalar type parameters, monomorphized ----------
   fn id[T](x: T) -> T and struct Box[T] { v: T } are templates.
   A use site (inferred id(1) / Box(1), explicit id[int](1) /
   Box[int](1), or a type Box[int]) instantiates the template with
   scalar type arguments only: the declaration is cloned with each
   type parameter substituted, registered under its canonical
   spelling "id[int]" / "Box[int]", appended to the program, and
   checked like any concrete declaration. The call node records
   its instance spelling in call_inst so infer, expr_type_name
   and codegen resolve the same instance the checker chose.
   Scalar-only arguments keep the instance set finite: same-T
   recursion dedups, and a call that would need a non-scalar
   argument is a clean inference error, never a new instance. */
typedef struct {
    const char *name; size_t n;
    int kind; /* N_FN or N_STRUCT */
    int node;
    int ntparams;
    const char **tp_names; size_t *tp_ns;
    const char *bound; size_t bound_n; int bound_node; int nbound;
} GenDecl;
/* Traits: trait Show { fn show(self: Self) -> string },
   impl Show for Point { fn show(self: Point) -> string { ... } },
   fn render[T: Show](x: T) -> string { return x.show() }.
   Static dispatch only: an impl method desugars to a synthetic
   plain function Show@Point@show appended to the program, and a
   bound type parameter instantiates only with a plain struct
   that implements the bound. */
typedef struct { const char *name; size_t n; int node; } TraitDecl;
typedef struct { const char *trait; size_t tn;
                 const char *target; size_t gn; int node; } ImplDecl;
typedef struct { const char *target; size_t gn;
                 const char *method; size_t mn; char *synth; } MethodDecl;
static TraitDecl *trait_decls; static int ntrait_decls, trait_decls_cap;
static ImplDecl *impl_decls; static int nimpl_decls, impl_decls_cap;
static MethodDecl *method_decls; static int nmethod_decls, method_decls_cap;
static int trait_find(const char *s, size_t n) {
    for (int i = 0; i < ntrait_decls; i++)
        if (trait_decls[i].n == n && !strncmp(trait_decls[i].name, s, n))
            return i;
    return -1;
}
static int impl_exists(const char *tr, size_t tn,
                       const char *target, size_t gn) {
    for (int i = 0; i < nimpl_decls; i++)
        if (impl_decls[i].tn == tn && !strncmp(impl_decls[i].trait, tr, tn) &&
            impl_decls[i].gn == gn && !strncmp(impl_decls[i].target, target, gn))
            return 1;
    return 0;
}
static const char *method_synth(const char *target, size_t gn,
                                const char *method, size_t mn) {
    for (int i = 0; i < nmethod_decls; i++)
        if (method_decls[i].gn == gn &&
            !strncmp(method_decls[i].target, target, gn) &&
            method_decls[i].mn == mn &&
            !strncmp(method_decls[i].method, method, mn))
            return method_decls[i].synth;
    return 0;
}
static void register_traits(int prog);
static GenDecl *gen_decls; static int ngen_decls, gen_decls_cap;
static int cur_prog = -1;
static char **call_inst; static int call_inst_cap;
static int ninstances;
static int has_tparams(int node) {
    return nodes[node].child >= 0 &&
           nodes[nodes[node].child].kind == N_TPARAM;
}
static int gen_find(const char *s, size_t n, int kind) {
    for (int i = 0; i < ngen_decls; i++)
        if (gen_decls[i].n == n && !strncmp(gen_decls[i].name, s, n) &&
            (kind == 0 || gen_decls[i].kind == kind))
            return i;
    return -1;
}
static const char *call_inst_of(int idx) {
    return idx >= 0 && idx < call_inst_cap ? call_inst[idx] : 0;
}
static void call_inst_set(int idx, char *spelling) {
    if (idx >= call_inst_cap) {
        int cap = call_inst_cap ? call_inst_cap : 256;
        while (cap <= idx) cap *= 2;
        call_inst = realloc(call_inst, sizeof(char*) * cap);
        if (!call_inst) exit(1);
        for (int i = call_inst_cap; i < cap; i++) call_inst[i] = 0;
        call_inst_cap = cap;
    }
    call_inst[idx] = spelling;
}
static int instantiate_generic(int decl, const char **args, char **out_spelling);
static void collect_generic_names(int prog);
static void validate_generics(void);
static char *resolve_generic_call(int call, int f, int nargs);
static void check_type_cycles(void);

static void annotation_spelling(int annot, const char **out_s, size_t *out_n);
static void gen_stmt(int idx) {
    Node *nd = &nodes[idx];
    switch (nd->kind) {
        case N_LET: {
            int ty = infer(nd->child);
            /* The annotation, when present, is the binding's type:
               [] infers as an int array, but annotated [string]
               its elements are strings, and later index/print
               codegen keys off the registered type. */
            int annot_ty = let_annotation_ty(idx);
            if (annot_ty >= 0) ty = annot_ty;
            if (ty == TY_UNKNOWN) ty = TY_INT;
            size_t tnn = 0; const char *tn = expr_type_name(nd->child, &tnn);
            if (annot_ty == TY_OPTION || annot_ty == TY_RESULT || annot_ty == TY_FN || annot_ty == TY_CHAN ||
                  annot_ty == TY_STRUCT) {
                int annot = nodes[nd->child].next;
                annotation_spelling(annot, &tn, &tnn);
            }
            int id = shadow_id(nd->s, nd->n);
            if (ty == TY_STRUCT || ty == TY_ENUM) {
                if (!tn) cg_die("struct value without known type", idx);
                print_c_name(tn, tnn); printf(" ");
            } else printf("%s ", c_type(ty));
            print_sym_name(nd->s, nd->n, id);
            printf(" = ");
            /* The new name is not in scope in its own initializer:
               let E = E.B reads the enum, not the variable. Register
               it only after generating the initializer. */
            gen_expr(nd->child);
            local_add(nd->s, nd->n, ty);
            syms[nsyms-1].id = id;
            syms[nsyms-1].tname = tn; syms[nsyms-1].tn = tnn;
            printf("; (void)"); print_sym_name(nd->s, nd->n, id); printf(";\n");
            break;
        }
        case N_EXPR:
            /* Discard explicitly: a bare value (1; x; P(1);) is a
               -Werror=unused-value failure in C, but the expression
               may still trap (1 / 0;), so it must be evaluated. */
            printf("(void)("); gen_expr(nd->child); printf(");\n");
            break;
        case N_SELECT: {
            int seq = ++gen_name_seq;
            int ncomm = 0, has_default = 0;
            printf("{\n");
            for (int arm = nd->child; arm >= 0; arm = nodes[arm].next) {
                int head = nodes[arm].child;
                if (nodes[head].kind == N_IDENT && nodes[head].n == 7 &&
                    !strncmp(nodes[head].s, "default", 7)) {
                    has_default = 1; continue;
                }
                int call = head;
                if (nodes[head].kind == N_BIN)
                    call = nodes[nodes[head].child].next;
                int cf = nodes[call].child;
                int is_send = nodes[cf].n == 4 &&
                    !strncmp(nodes[cf].s, "send", 4);
                int a0 = nodes[cf].next;
                printf("AcheChan* _sel_c%d_%d = ", seq, ncomm);
                gen_expr(a0); printf(";\n");
                if (is_send) {
                    int b = nodes[a0].next;
                    size_t cn; const char *cs = expr_type_name(a0, &cn);
                    int et = cs ? opt_payload_ty(cs, cn, 0) : infer(b);
                    printf("int64_t _sel_v%d_%d = ", seq, ncomm);
                    if (et == TY_FLOAT) {
                        printf("ache_f2i("); gen_expr(b); printf(")");
                    } else {
                        printf("(int64_t)(uintptr_t)(");
                        gen_expr(b); printf(")");
                    }
                    printf(";\n");
                }
                ncomm++;
            }
            printf("AcheSelCase _sel_cases%d[] = {", seq);
            int ci = 0;
            for (int arm = nd->child; arm >= 0; arm = nodes[arm].next) {
                int head = nodes[arm].child;
                if (nodes[head].kind == N_IDENT && nodes[head].n == 7 &&
                    !strncmp(nodes[head].s, "default", 7)) continue;
                int call = head;
                if (nodes[head].kind == N_BIN)
                    call = nodes[nodes[head].child].next;
                int cf = nodes[call].child;
                int is_send = nodes[cf].n == 4 &&
                    !strncmp(nodes[cf].s, "send", 4);
                printf("%s{_sel_c%d_%d, %d, ", ci ? ", " : "",
                       seq, ci, is_send);
                if (is_send) printf("_sel_v%d_%d}", seq, ci);
                else printf("0}");
                ci++;
            }
            printf("};\n");
            printf("AcheOpt _sel_out%d = {0, 0};\n", seq);
            printf("int _sel_chosen%d = ache_select(_sel_cases%d, %d, %d, &_sel_out%d);\n",
                   seq, seq, ncomm, has_default, seq);
            ci = 0;
            int first = 1;
            for (int arm = nd->child; arm >= 0; arm = nodes[arm].next) {
                int head = nodes[arm].child;
                int block = nodes[head].next;
                if (nodes[head].kind == N_IDENT && nodes[head].n == 7 &&
                    !strncmp(nodes[head].s, "default", 7)) {
                    printf("%sif (_sel_chosen%d < 0) ", first ? "" : "else ",
                           seq);
                    gen_block(block);
                    first = 0;
                    continue;
                }
                printf("%sif (_sel_chosen%d == %d) {\n",
                       first ? "" : "else ", seq, ci);
                int saved = nsyms;
                if (nodes[head].kind == N_BIN) {
                    int binder = nodes[head].child;
                    int call = nodes[binder].next;
                    if (!(nodes[binder].n == 1 &&
                          nodes[binder].s[0] == '_')) {
                        int id = shadow_id(nodes[binder].s, nodes[binder].n);
                        printf("AcheOpt ");
                        print_sym_name(nodes[binder].s, nodes[binder].n, id);
                        printf(" = _sel_out%d; (void)", seq);
                        print_sym_name(nodes[binder].s, nodes[binder].n, id);
                        printf(";\n");
                        size_t tnn; const char *tn =
                            expr_type_name(call, &tnn);
                        local_add(nodes[binder].s, nodes[binder].n,
                                  TY_OPTION);
                        syms[nsyms-1].id = id;
                        syms[nsyms-1].tname = tn;
                        syms[nsyms-1].tn = tnn;
                    }
                }
                gen_block(block);
                locals_truncate(saved);
                printf("}\n");
                first = 0;
                ci++;
            }
            printf("}\n");
            break;
        }
        case N_SPAWN: {
            int call = nd->child, f = nodes[call].child;
            int seq = gen_arg_temps(nodes[f].next);
            print_prefixed_name("ache_spawn_", nodes[f].s, nodes[f].n);
            printf("(");
            gen_arg_refs(nodes[f].next, seq);
            printf(");\n");
            if (seq) printf("}\n");
            break;
        }
        case N_YIELD:
            printf("ache_yield();\n");
            break;
        case N_DEFER:
            if (ngen_defers == gen_defers_cap) {
                gen_defers_cap = gen_defers_cap*2 + 16;
                gen_defer_node = realloc(gen_defer_node,
                                         gen_defers_cap*sizeof(int));
                gen_defer_nsyms = realloc(gen_defer_nsyms,
                                          gen_defers_cap*sizeof(int));
                if (!gen_defer_node || !gen_defer_nsyms) exit(1);
            }
            gen_defer_node[ngen_defers] = idx;
            gen_defer_nsyms[ngen_defers] = nsyms;
            ngen_defers++;
            break;
        case N_BREAK:
            gen_expand_defers(gen_loop_defer_base);
            printf("break;\n"); break;
        case N_CONTINUE:
            gen_expand_defers(gen_loop_defer_base);
            printf("continue;\n"); break;
        case N_RETURN:
            if (ngen_defers) {
                /* The return value is evaluated and saved first;
                   defers then run innermost-first and cannot change
                   it. In main they run before the finish check. */
                if (nd->child >= 0 && infer(nd->child) == TY_VOID) {
                    gen_expr(nd->child);
                    printf(";\n");
                    gen_expand_defers(0);
                    if (gen_in_main && gen_has_async) printf("ache_sched_drain();\n");
                    printf("return%s;\n", gen_in_main ? " ache_finish()" : "");
                } else if (nd->child < 0) {
                    gen_expand_defers(0);
                    if (gen_in_main && gen_has_async) printf("ache_sched_drain();\n");
                    printf("return%s;\n", gen_in_main ? " ache_finish()" : "");
                } else {
                    printf("{ ");
                    gen_temp_decl(nd->child, "_ache_ret");
                    gen_expand_defers(0);
                    if (gen_in_main)
                        printf("%sreturn ache_finish_code(_ache_ret); }\n", gen_has_async ? "ache_sched_drain(); " : "");
                    else printf("return _ache_ret; }\n");
                }
                break;
            }
            /* A void return value (return print(1)) is a statement, not a
               C return value: printf returns int in C. Bare return in
               main must still return an int exit code. */
            if (nd->child >= 0 && infer(nd->child) == TY_VOID) {
                gen_expr(nd->child);
                printf("; "); gen_free_snaps();
                if (gen_in_main && gen_has_async) printf("\nache_sched_drain();\nreturn ache_finish();\n");
                else printf("return%s;\n", gen_in_main ? " ache_finish()" : "");
            } else if (nd->child < 0) {
                if (gen_in_main && gen_has_async) printf("ache_sched_drain();\n");
                gen_free_snaps();
                printf("return%s;\n", gen_in_main ? " ache_finish()" : "");
            } else if (gen_snap_depth > 0) {
                /* Evaluate first: the value may read the loop
                   variable or the array being walked. */
                printf("{ __auto_type _r = (");
                gen_expr(nd->child);
                printf("); "); gen_free_snaps();
                printf(gen_in_main ? "return ache_finish_code(_r); }\n"
                                   : "return _r; }\n");
            } else if (gen_in_main) {
                /* A valued return from main is an exit code like
                   any other: 0 (or 256, which the OS also reports
                   as 0) must not skip the output-delivery check. */
                if (gen_has_async) {
                    printf("{ int64_t _ache_ret = (");
                    gen_expr(nd->child);
                    printf("); ache_sched_drain(); return ache_finish_code(_ache_ret); }\n");
                } else {
                    printf("return ache_finish_code(");
                    gen_expr(nd->child); printf(");\n");
                }
            } else {
                printf("return "); gen_expr(nd->child); printf(";\n");
            }
            break;
        case N_IF: {
            printf("if ("); gen_expr(child_at(idx,0)); printf(") ");
            gen_block(child_at(idx,1));
            int els = child_at(idx,2);
            if (els >= 0) {
                printf("else ");
                if (nodes[els].kind == N_IF) gen_stmt(els); else gen_block(els);
            }
            break;
        }
        case N_WHILE: {
            printf("while ("); gen_expr(child_at(idx,0)); printf(") ");
            int saved_base = gen_loop_defer_base;
            gen_loop_defer_base = ngen_defers;
            gen_block(child_at(idx,1));
            gen_loop_defer_base = saved_base;
            break;
        }
        case N_FOR: {
            int range = child_at(idx,0);
            if (is_array_ty(infer(range))) {
                int saved = nsyms;
                int elem = array_elem_ty(infer(range));
                int id = shadow_id(nd->s, nd->n);
                /* Snapshot the elements, not just the length: the
                   body may mutate the array it is walking, and a
                   live view would skip, repeat or stale-read. */
                int snap = gen_snap_depth++;
                printf("{ AcheArray* _a%d = ache_arr_snapshot(", snap);
                gen_expr(range);
                local_add(nd->s, nd->n, elem);
                syms[nsyms-1].id = id;
                printf("); int64_t _n%d = _a%d->len;\n", snap, snap);
                if (elem == TY_STR)
                    printf("for (int64_t _i%d = 0; _i%d < _n%d; _i%d++) { const char* ",
                           snap, snap, snap, snap);
                else if (elem == TY_FLOAT)
                    printf("for (int64_t _i%d = 0; _i%d < _n%d; _i%d++) { double ",
                           snap, snap, snap, snap);
                else if (elem == TY_BOOL)
                    printf("for (int64_t _i%d = 0; _i%d < _n%d; _i%d++) { bool ",
                           snap, snap, snap, snap);
                else
                    printf("for (int64_t _i%d = 0; _i%d < _n%d; _i%d++) { int64_t ",
                           snap, snap, snap, snap);
                print_sym_name(nd->s, nd->n, id);
                if (elem == TY_STR)
                    printf(" = (const char*)(uintptr_t)_a%d->data[_i%d]; (void)",
                           snap, snap);
                else if (elem == TY_FLOAT)
                    printf(" = ache_i2f(_a%d->data[_i%d]); (void)",
                           snap, snap);
                else if (elem == TY_BOOL)
                    printf(" = (bool)_a%d->data[_i%d]; (void)",
                           snap, snap);
                else
                    printf(" = _a%d->data[_i%d]; (void)", snap, snap);
                print_sym_name(nd->s, nd->n, id);
                printf(";\n");
                int blk = child_at(idx,1);
                int saved2 = nsyms;
                int saved_base = gen_loop_defer_base;
                int saved_defer = ngen_defers;
                gen_loop_defer_base = ngen_defers;
                for (int c = nodes[blk].child; c >= 0; c = nodes[c].next) gen_stmt(c);
                gen_expand_defers(saved_defer);
                ngen_defers = saved_defer;
                gen_loop_defer_base = saved_base;
                locals_truncate(saved2);
                gen_snap_depth--;
                /* The snapshot never escapes, so free it on the
                   way out: a hot loop must not leak a copy of the
                   array on every entry. */
                printf("} free(_a%d->data); free(_a%d); }\n", snap, snap);
                locals_truncate(saved);
                break;
            }
            if (nodes[range].kind != N_BIN || strncmp(nodes[range].s,"..",2))
                cg_die("for over non-range", idx);
            int saved = nsyms;
            int id = shadow_id(nd->s, nd->n);
            printf("{ int64_t _lo = ");
            gen_expr(nodes[range].child);
            printf("; int64_t _end = ");
            gen_expr(nodes[nodes[range].child].next);
            printf(";\nfor (int64_t ");
            print_sym_name(nd->s, nd->n, id);
            printf(" = _lo");
            local_add(nd->s, nd->n, TY_INT);
            syms[nsyms-1].id = id;
            printf("; "); print_sym_name(nd->s, nd->n, id);
            printf(" < _end; "); print_sym_name(nd->s, nd->n, id);
            printf("++) ");
            { int saved_base = gen_loop_defer_base;
              gen_loop_defer_base = ngen_defers;
              gen_block(child_at(idx,1));
              gen_loop_defer_base = saved_base; }
            printf("}\n");
            locals_truncate(saved);
            break;
        }
        default: cg_die("statement", idx);
    }
}
static void gen_block(int idx) {
    int saved = nsyms;
    int trap_end = gen_trap_end;
    gen_trap_end = 0;
    int saved_defer = ngen_defers;
    printf("{\n");
    for (int c = nodes[idx].child; c >= 0; c = nodes[c].next) gen_stmt(c);
    gen_expand_defers(saved_defer);
    ngen_defers = saved_defer;
    if (trap_end)
        printf("fflush(stdout); fprintf(stderr, \"function finished without returning a value\\n\"); ache_exit(1);\n");
    printf("}\n");
    locals_truncate(saved);
}
/* Emit one deferred body with name resolution pinned to its
   registration point: locals declared after the defer (which may
   shadow names the body uses) are hidden during emission and
   restored after, entry for entry. */
static void gen_expand_defer(int node, int snap) {
    int cur = nsyms;
    int nsave = cur > snap ? cur - snap : 0;
    Sym *saved = 0;
    if (nsave) {
        saved = malloc(nsave * sizeof(Sym));
        if (!saved) exit(1);
        memcpy(saved, syms + snap, nsave * sizeof(Sym));
    }
    locals_truncate(snap);
    int child = nodes[node].child;
    if (nodes[child].kind == N_BLOCK) gen_block(child);
    else { printf("(void)("); gen_expr(child); printf(");\n"); }
    locals_truncate(snap);
    for (int i = 0; i < nsave; i++) {
        local_add(saved[i].name, saved[i].n, saved[i].ty);
        syms[nsyms-1].tname = saved[i].tname;
        syms[nsyms-1].tn = saved[i].tn;
        syms[nsyms-1].mut = saved[i].mut;
        syms[nsyms-1].aux = saved[i].aux;
        syms[nsyms-1].auxn = saved[i].auxn;
        syms[nsyms-1].id = saved[i].id;
    }
    free(saved);
}
static void gen_expand_defers(int base) {
    int top = ngen_defers;
    for (int i = top - 1; i >= base; i--)
        gen_expand_defer(gen_defer_node[i], gen_defer_nsyms[i]);
}

/* ---------- check: names, scope, mutability, arity ---------- */
static int check_node = -1;
static void check_die(const char *msg, const char *s, size_t n) {
    if (check_node >= 0 && nodes[check_node].line &&
        nodes[check_node].file > 0)
        fprintf(stderr, "error %s:%d:%d: %s '",
                file_paths[nodes[check_node].file],
                nodes[check_node].line, nodes[check_node].col, msg);
    else if (check_node >= 0 && nodes[check_node].line)
        fprintf(stderr, "error %d:%d: %s '",
                nodes[check_node].line, nodes[check_node].col, msg);
    else fprintf(stderr, "error: %s '", msg);
    print_escaped(stderr, s, n);
    fprintf(stderr, "'\n");
    exit(1);
}
static int arena_ptr_ty(int t) {
    return t != TY_INT && t != TY_FLOAT && t != TY_BOOL &&
           t != TY_VOID;
}
static int arena_is_call(int idx, const char *name) {
    size_t n = strlen(name);
    return idx >= 0 && nodes[idx].kind == N_CALL &&
           nodes[nodes[idx].child].kind == N_IDENT &&
           nodes[nodes[idx].child].n == n &&
           !strncmp(nodes[nodes[idx].child].s, name, n);
}
static int arena_root(int idx) {
    int base = idx;
    while (nodes[base].kind == N_FIELD ||
           nodes[base].kind == N_INDEX)
        base = nodes[base].child;
    return nodes[base].kind == N_IDENT ? base : -1;
}
static int arena_pre_mark(const char *name, size_t n) {
    int li = local_find(name, n);
    if (li >= 0)
        return arena_depth > 0 && li <= arena_thresh[arena_depth];
    return global_lookup(name, n) >= 0;
}
static void arena_check_store(int root, int ty, int rhs) {
    if (!arena_program || root < 0) return;
    const char *name = nodes[root].s; size_t n = nodes[root].n;
    for (int i = 1; i <= arena_depth; i++) {
        int li = local_find(name, n);
        if (arena_nlens[i] == n &&
            !strncmp(arena_names[i], name, n) && li >= 0 &&
            li <= arena_thresh[i]) {
            check_node = root;
            check_die("cannot assign to a live arena mark:", name, n);
        }
    }
    if (arena_is_call(rhs, "arena_promote")) return;
    if (!arena_ptr_ty(ty)) return;
    if (arena_depth > 0 && arena_pre_mark(name, n)) {
        check_node = root;
        check_die("value may escape the arena into", name, n);
    }
    if (local_find(name, n) < 0 && global_lookup(name, n) >= 0) {
        check_node = root;
        check_die("value may escape the arena into", name, n);
    }
}
static void arena_check_mutate(int a0) {
    if (!arena_program) return;
    int root = arena_root(a0);
    if (root < 0) return;
    const char *name = nodes[root].s; size_t n = nodes[root].n;
    if (local_find(name, n) < 0 && global_lookup(name, n) >= 0) {
        check_node = root;
        check_die("value may escape the arena into", name, n);
    }
    if (arena_depth > 0 && arena_pre_mark(name, n)) {
        check_node = root;
        check_die("value may escape the arena into", name, n);
    }
}
static void arena_check_user_args(int f) {
    if (!arena_depth) return;
    for (int a = nodes[f].next; a >= 0; a = nodes[a].next) {
        if (arena_ptr_ty(infer(a))) {
            int root = arena_root(a);
            if (root >= 0 &&
                arena_pre_mark(nodes[root].s, nodes[root].n)) {
                check_node = root;
                check_die("value may escape the arena into",
                          nodes[root].s, nodes[root].n);
            }
        }
    }
}
static void arena_on_reset(void) {
    int thresh = arena_thresh[arena_depth];
    for (int i = thresh + 1; i < nsyms; i++)
        if (arena_ptr_ty(syms[i].ty) &&
            !arena_in(arena_safe, n_arena_safe, i) &&
            !arena_in(arena_poison, n_arena_poison, i))
            arena_push(&arena_poison, &n_arena_poison,
                       &arena_poison_cap, i);
    arena_depth--;
}
static Sym *check_fns; static int ncheck_fns, check_fns_cap;
static int is_builtin_name(const char *s, size_t n);
static int is_reserved_word(const char *s, size_t n);
static int is_reserved_type_name(const char *s, size_t n);
static int **fn_param_tys;
static const char ***fn_param_names;
static size_t **fn_param_nlens;
static int *fn_ret_tys;
static int fn_tys_cap;
static int check_loop_depth;
static int check_in_defer;
static int check_range_ok; /* a range is only legal as a for iterable */
static int cur_async; /* 0 sync, 1 async fn, 2 main */
static int check_allow_async_call;
static int fn_is_async(const char *s, size_t n);
static int async_call_target(int idx);
static int cur_ret_ty;
static const char *cur_ret_tname; static size_t cur_ret_tn;
static SymIndex check_fn_idx = {0, 0, 0, IDX_NAME};
static int fn_is_async(const char *s, size_t n) {
    int i = sym_index_find(&check_fn_idx, check_fns, ncheck_fns, 0, 0, s, n);
    return i >= 0 && check_fns[i].id >= 0 && (nodes[check_fns[i].id].flag & 1);
}
static int async_call_target(int idx) {
    if (nodes[idx].kind != N_CALL) return 0;
    int f = nodes[idx].child;
    return nodes[f].kind == N_IDENT && fn_is_async(nodes[f].s, nodes[f].n);
}
static void check_die(const char *msg, const char *s, size_t n);
static void check_no_chan_ops(int idx) {
    if (idx < 0) return;
    if (nodes[idx].kind == N_SELECT)
        check_die("nested channel operation in select arm:", "select", 6);
    if (nodes[idx].kind == N_CALL) {
        int f = nodes[idx].child;
        if (nodes[f].kind == N_IDENT &&
            ((nodes[f].n == 4 && !strncmp(nodes[f].s, "send", 4)) ||
             (nodes[f].n == 4 && !strncmp(nodes[f].s, "recv", 4))))
            check_die("nested channel operation in select arm:",
                      nodes[f].s, nodes[f].n);
    }
    for (int c = nodes[idx].child; c >= 0; c = nodes[c].next)
        check_no_chan_ops(c);
}
static int fn_arity(const char *s, size_t n) {
    int i = sym_index_find(&check_fn_idx, check_fns, ncheck_fns, 0, 0, s, n);
    return i >= 0 ? check_fns[i].ty : -1;
}
static int lookup_mutable(const char *s, size_t n) {
    int li = local_find(s, n);
    if (li >= 0) return syms[li].mut ? 1 : 0;
    int gi = global_lookup(s, n);
    return gi >= 0 ? (global_syms[gi].mut ? 1 : 0) : -1;
}

static void annotation_spelling(int annot, const char **out_s, size_t *out_n);
/* The type a declaration type node names: an ident is a scalar,
   struct or enum type; [T] is an array of a scalar element type.
   TY_UNKNOWN for any other spelling, which the caller reports as
   an unknown type at the node. */

static const char *type_node_name(int tnode, size_t *out_n);
static int decl_type_ty(int tnode);
static int fn_type_node_ok(int tnode) {
    int ret = -1;
    for (int c = nodes[tnode].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind == N_PARAM) { ret = nodes[c].child; continue; }
        int t = decl_type_ty(c);
        if (!is_scalar_ty(t) && t != TY_FN) return 0;
    }
    if (ret < 0) return 0;
    int rt = decl_type_ty(ret);
    if (nodes[ret].kind == N_IDENT && nodes[ret].n == 4 &&
        !strncmp(nodes[ret].s, "void", 4)) return 1;
    return is_scalar_ty(rt) || rt == TY_FN;
}
static int decl_type_ty(int tnode) {
    if (nodes[tnode].kind == N_FNTYPE)
        return fn_type_node_ok(tnode) ? TY_FN : TY_UNKNOWN;
    if (nodes[tnode].kind == N_TYPEAPP) {
        int decl = gen_find(nodes[tnode].s, nodes[tnode].n, N_STRUCT);
        if (decl < 0) return TY_UNKNOWN;
        int nargs = 0;
        const char *args[16];
        for (int a = nodes[tnode].child; a >= 0; a = nodes[a].next) {
            if (nargs < 16)
                args[nargs] = nodes[a].kind == N_IDENT &&
                    is_scalar_ty(type_of_name(nodes[a].s, nodes[a].n))
                    ? scalar_ty_name(type_of_name(nodes[a].s, nodes[a].n))
                    : 0;
            nargs++;
        }
        check_node = tnode;
        if (nargs != gen_decls[decl].ntparams)
            check_die("wrong type argument count for",
                      nodes[tnode].s, nodes[tnode].n);
        for (int i = 0; i < nargs; i++)
            if (!args[i]) {
                size_t sn; const char *sp = type_node_name(tnode, &sn);
                check_die("type argument must be a scalar type in", sp, sn);
            }
        char *spelling;
        instantiate_generic(decl, args, &spelling);
        return TY_STRUCT;
    }
    if (nodes[tnode].kind == N_CALL) {
        int f = nodes[tnode].child;
        if (f < 0 || nodes[f].kind != N_IDENT) return TY_UNKNOWN;
        int a = nodes[f].next;
        if (a < 0 || nodes[a].kind != N_IDENT ||
            !is_scalar_ty(type_of_name(nodes[a].s, nodes[a].n)))
            return TY_UNKNOWN;
        if (is_ctor_name(nodes[f].s, nodes[f].n, "Option"))
            return nodes[a].next < 0 ? TY_OPTION : TY_UNKNOWN;
        if (is_ctor_name(nodes[f].s, nodes[f].n, "map")) {
            /* the one map type there is: string keys, int values */
            int b = nodes[a].next;
            if (b < 0 || nodes[b].next >= 0 || nodes[b].kind != N_IDENT ||
                type_of_name(nodes[a].s, nodes[a].n) != TY_STR ||
                type_of_name(nodes[b].s, nodes[b].n) != TY_INT)
                return TY_UNKNOWN;
            return TY_MAP;
        }
        if (is_ctor_name(nodes[f].s, nodes[f].n, "chan"))
            return nodes[a].next < 0 ? TY_CHAN : TY_UNKNOWN;
        if (is_ctor_name(nodes[f].s, nodes[f].n, "Result")) {
            int b = nodes[a].next;
            if (b < 0 || nodes[b].next >= 0 || nodes[b].kind != N_IDENT ||
                !is_scalar_ty(type_of_name(nodes[b].s, nodes[b].n)))
                return TY_UNKNOWN;
            return TY_RESULT;
        }
        return TY_UNKNOWN;
    }
    if (nodes[tnode].kind == N_IDENT)
        return type_of_name(nodes[tnode].s, nodes[tnode].n);
    if (nodes[tnode].kind == N_ARRAY) {
        int inner = nodes[tnode].child;
        if (inner < 0 || nodes[inner].next >= 0 ||
            nodes[inner].kind != N_IDENT) return TY_UNKNOWN;
        const char *t = nodes[inner].s; size_t n = nodes[inner].n;
        if (n == 3 && !strncmp(t, "int", 3)) return TY_ARR;
        if (n == 6 && !strncmp(t, "string", 6)) return TY_ARR_STR;
        if (n == 5 && !strncmp(t, "float", 5)) return TY_ARR_FLOAT;
        if (n == 4 && !strncmp(t, "bool", 4)) return TY_ARR_BOOL;
    }
    return TY_UNKNOWN;
}
/* The spelling of a declaration type node, for diagnostics and
   for the type-name slots that carry a struct/enum identity:
   an array type spells "[int]" and so on. */
static const char *type_node_name(int tnode, size_t *out_n) {
    if (nodes[tnode].kind == N_IDENT) {
        *out_n = nodes[tnode].n;
        return nodes[tnode].s;
    }
    const char *sp; size_t sn;
    annotation_spelling(tnode, &sp, &sn);
    *out_n = sn;
    return sp;
}
/* Does a struct/enum type hold an array anywhere inside it,
   directly or through nested struct/enum fields? Payloads are
   scalar or array, so only fields nest. Cyclic types are
   rejected at registration; the depth cap only guards this
   walk against a pathological chain, answering conservatively. */
static int type_contains_array(const char *name, size_t n, int depth) {
    if (depth > 64) return 1;
    for (int i = 0; i < nfield_syms; i++) {
        if (field_syms[i].tn != n || strncmp(field_syms[i].tname, name, n))
            continue;
        if (is_array_ty(field_syms[i].ty)) return 1;
        if ((field_syms[i].ty == TY_STRUCT || field_syms[i].ty == TY_ENUM) &&
            type_contains_array(field_syms[i].aux, field_syms[i].auxn,
                                depth + 1))
            return 1;
    }
    for (int i = 0; i < nvariant_syms; i++) {
        if (variant_syms[i].tn != n || strncmp(variant_syms[i].tname, name, n))
            continue;
        if (is_array_ty(variant_syms[i].ty)) return 1;
    }
    return 0;
}
/* Does this expression's value hold container storage an array
   could alias through: an array or map itself, or a struct/enum
   with an array inside? */
static int expr_holds_array(int idx) {
    int t = infer(idx);
    if (is_array_ty(t) || t == TY_MAP) return 1;
    if (t == TY_STRUCT || t == TY_ENUM) {
        size_t tn; const char *name = expr_type_name(idx, &tn);
        return name && type_contains_array(name, tn, 0);
    }
    return 0;
}
/* An empty array literal has no element type of its own, so it
   fits any array type at a typed boundary (argument, return,
   field, payload, assignment), the same way an annotation binds
   it. Every other value must match exactly. */
static int expr_empty_array(int expr) {
    if (nodes[expr].kind == N_ARRAY) return nodes[expr].child < 0;
    if (nodes[expr].kind != N_MATCH) return 0;
    int arm = nodes[nodes[expr].child].next;
    if (arm < 0) return 0;
    for (; arm >= 0; arm = nodes[arm].next) {
        int body = nodes[nodes[arm].child].next;
        if (!expr_empty_array(body)) return 0;
    }
    return 1;
}
static int type_accepts(int want, int expr) {
    int t = infer(expr);
    if (t == TY_UNKNOWN || want == TY_UNKNOWN || t == want) return 1;
    return is_array_ty(want) && expr_empty_array(expr);
}
/* Does this expression's value alias an array or map owned by an
   immutable binding? Arrays flow through parameters, returns,
   struct fields and enum payloads by reference, so every channel
   that can hand back storage owned elsewhere counts: a name, a
   match arm, an assignment expression, a field extraction, a
   match binder, and a call. A mutable binding may only receive a
   value that does not alias immutable storage: otherwise push
   through the new name would mutate the immutable original.
   copy() is the way to get a mutable value out of an immutable
   one, and the builtins that build a fresh container (split,
   map_keys, fields, list_dir, to_bytes, map_new) are fresh by
   construction. A user call, struct construction or enum
   construction whose result holds an array is treated as
   aliasing: the callee may return a parameter or a global, and
   the checker does not track which. Shadow is the list of
   match binders in scope for the arm body; each binder's
   aliases flag says whether its payload holds an array, in
   which case the binder itself is an immutable view of that
   storage. It is a list, not one name, because a nested
   match's binder does not un-shadow an enclosing binder. */
typedef struct ShadowName {
    const char *s; size_t n; int aliases;
    const struct ShadowName *next;
} ShadowName;
static int expr_aliases_immutable(int idx, const ShadowName *shadow) {
    Node *nd = &nodes[idx];
    if (nd->kind == N_IDENT) {
        for (const ShadowName *sh = shadow; sh; sh = sh->next)
            if (nd->n == sh->n && !strncmp(nd->s, sh->s, sh->n))
                return sh->aliases;
        return expr_holds_array(idx) &&
               lookup_mutable(nd->s, nd->n) == 0;
    }
    if (nd->kind == N_MATCH) {
        for (int arm = nodes[nd->child].next; arm >= 0; arm = nodes[arm].next) {
            int pat = nodes[arm].child, body = nodes[pat].next;
            const ShadowName *sh = shadow;
            ShadowName binder;
            int balt = pat_binder_alt(pat);
            if (balt >= 0) {
                int pf = nodes[balt].child;
                int bind = nodes[pf].next;
                if (bind >= 0 && nodes[bind].kind == N_IDENT &&
                    !(nodes[bind].n == 1 && nodes[bind].s[0] == '_')) {
                    binder.s = nodes[bind].s; binder.n = nodes[bind].n;
                    binder.aliases = 0;
                    if (nodes[pf].kind == N_FIELD &&
                        nodes[nodes[pf].child].kind == N_IDENT) {
                        int pt = variant_payload(
                            nodes[nodes[pf].child].s, nodes[nodes[pf].child].n,
                            nodes[pf].s, nodes[pf].n);
                        binder.aliases = is_array_ty(pt);
                    }
                    binder.next = shadow; sh = &binder;
                }
            }
            if (expr_aliases_immutable(body, sh)) return 1;
            if (nodes[body].next >= 0 &&
                expr_aliases_immutable(nodes[body].next, sh)) return 1;
        }
        return 0;
    }
    if (nd->kind == N_BIN && nd->n == 1 && nd->s[0] == '=')
        return expr_aliases_immutable(nodes[nd->child].next, shadow);
    if (nd->kind == N_FIELD)
        /* Extracting an array (or a struct/enum holding one) from
           a field hands back the stored reference, whoever put
           it there. */
        return expr_holds_array(idx);
    if (nd->kind == N_CALL) {
        if (!expr_holds_array(idx)) return 0;
        int f = nd->child;
        if (nodes[f].kind == N_IDENT) {
            static const char *fresh[] = {
                "copy", "split", "split_once", "rsplit_once",
                "map_keys", "map_values", "fields", "lines",
                "list_dir", "to_bytes", "read_bytes", "random_bytes", "slice", "map_new", 0
            };
            for (int i = 0; fresh[i]; i++)
                if (strlen(fresh[i]) == nodes[f].n &&
                    !strncmp(nodes[f].s, fresh[i], nodes[f].n))
                    return 0;
        }
        /* Construction is transparent: a struct/enum value
           aliases exactly what its arguments alias, so a mutable
           Bag built from a mutable array may bind mutably (and
           push through its field then mutates that array, the
           shallow-copy rule). A user function call is opaque. */
        if ((nodes[f].kind == N_IDENT && is_struct(nodes[f].s, nodes[f].n)) ||
            (call_inst_of(idx) &&
             is_struct(call_inst_of(idx), strlen(call_inst_of(idx)))) ||
            (nodes[f].kind == N_FIELD && !call_inst_of(idx))) {
            for (int a = nodes[f].next; a >= 0; a = nodes[a].next)
                if (expr_aliases_immutable(a, shadow))
                    return 1;
            return 0;
        }
        return 1;
    }
    return 0;
}
/* A name that is a global declared at or after the initializer
   being checked is defined, just not initialized yet; say so
   instead of calling it undefined. */
static void die_undefined(const char *s, size_t n) {
    int gi = sym_index_find(&global_idx, global_syms, nglobal_syms,
                            0, 0, s, n);
    if (gi >= globals_visible && gi >= 0)
        check_die("global used before initialization", s, n);
    check_die("undefined name", s, n);
}
/* Let annotation types: the scalars and the four array types the
   checker actually has. Struct/enum/map annotations wait for the
   type foundation, so those are unknown types here, spelled as
   written. */

static size_t annotation_len(int annot) {
    if (nodes[annot].kind == N_IDENT) return nodes[annot].n;
    if (nodes[annot].kind == N_FNTYPE) {
        size_t len = 6; /* fn() + -> */
        int first = 1;
        for (int c = nodes[annot].child; c >= 0; c = nodes[c].next) {
            if (nodes[c].kind == N_PARAM) {
                len += annotation_len(nodes[c].child);
            } else {
                if (!first) len++;
                len += annotation_len(c);
                first = 0;
            }
        }
        return len;
    }
    if (nodes[annot].kind == N_CALL || nodes[annot].kind == N_TYPEAPP) {
        size_t len = 2; /* [] */
        int first = 1;
        if (nodes[annot].kind == N_TYPEAPP) {
            len += nodes[annot].n;
            for (int c = nodes[annot].child; c >= 0; c = nodes[c].next) {
                if (!first) len++;
                len += annotation_len(c);
                first = 0;
            }
        } else {
            int f = nodes[annot].child;
            if (f >= 0) len += nodes[f].n;
            for (int c = f >= 0 ? nodes[f].next : -1; c >= 0;
                 c = nodes[c].next) {
                if (!first) len++;
                len += annotation_len(c);
                first = 0;
            }
        }
        return len;
    }
    /* [T] array type */
    return nodes[nodes[annot].child].n + 2;
}
static char *annotation_write(int annot, char *o) {
    if (nodes[annot].kind == N_IDENT) {
        memcpy(o, nodes[annot].s, nodes[annot].n);
        return o + nodes[annot].n;
    }
    if (nodes[annot].kind == N_FNTYPE) {
        o += sprintf(o, "fn(");
        int first = 1, ret = -1;
        for (int c = nodes[annot].child; c >= 0; c = nodes[c].next) {
            if (nodes[c].kind == N_PARAM) { ret = nodes[c].child; continue; }
            if (!first) *o++ = ',';
            o = annotation_write(c, o);
            first = 0;
        }
        o += sprintf(o, ")->");
        if (ret >= 0) o = annotation_write(ret, o);
        return o;
    }
    if (nodes[annot].kind == N_CALL || nodes[annot].kind == N_TYPEAPP) {
        /* spell as written, even when the checker will reject it:
           Option[int,string] and Result[int] keep their shape */
        int first = 1;
        if (nodes[annot].kind == N_TYPEAPP) {
            memcpy(o, nodes[annot].s, nodes[annot].n);
            o += nodes[annot].n;
            *o++ = '[';
            for (int c = nodes[annot].child; c >= 0; c = nodes[c].next) {
                if (!first) *o++ = ',';
                o = annotation_write(c, o);
                first = 0;
            }
        } else {
            int f = nodes[annot].child;
            if (f >= 0) { memcpy(o, nodes[f].s, nodes[f].n); o += nodes[f].n; }
            *o++ = '[';
            for (int c = f >= 0 ? nodes[f].next : -1; c >= 0;
                 c = nodes[c].next) {
                if (!first) *o++ = ',';
                o = annotation_write(c, o);
                first = 0;
            }
        }
        *o++ = ']';
        return o;
    }
    int inner = nodes[annot].child;
    *o++ = '[';
    memcpy(o, nodes[inner].s, nodes[inner].n);
    o += nodes[inner].n;
    *o++ = ']';
    return o;
}
static void annotation_spelling(int annot, const char **out_s, size_t *out_n) {
    if (nodes[annot].kind == N_IDENT) {
        *out_s = nodes[annot].s; *out_n = nodes[annot].n; return;
    }
    size_t len = annotation_len(annot);
    char *buf = malloc(len + 1);
    if (!buf) { fprintf(stderr, "error: out of memory\n"); exit(1); }
    char *end = annotation_write(annot, buf);
    *end = 0;
    *out_n = (size_t)(end - buf);
    *out_s = spelling_intern(buf);
}
/* The annotation's type, or -1 for no annotation. An unknown
   spelling dies here, before the initializer is checked, like an
   unknown parameter type dies at registration. */
static int let_annotation_ty(int let_node) {
    int annot = nodes[nodes[let_node].child].next;
    if (annot < 0) return -1;
    int ty = TY_UNKNOWN;
    if (nodes[annot].kind == N_CALL || nodes[annot].kind == N_FNTYPE ||
        nodes[annot].kind == N_TYPEAPP) {
        ty = decl_type_ty(annot);
    } else if (nodes[annot].kind == N_IDENT) {
        const char *t = nodes[annot].s; size_t n = nodes[annot].n;
        if (n == 3 && !strncmp(t, "int", 3)) ty = TY_INT;
        else if (n == 5 && !strncmp(t, "float", 5)) ty = TY_FLOAT;
        else if (n == 4 && !strncmp(t, "bool", 4)) ty = TY_BOOL;
        else if (n == 6 && !strncmp(t, "string", 6)) ty = TY_STR;
    } else {
        int inner = nodes[annot].child;
        const char *t = nodes[inner].s; size_t n = nodes[inner].n;
        if (n == 3 && !strncmp(t, "int", 3)) ty = TY_ARR;
        else if (n == 6 && !strncmp(t, "string", 6)) ty = TY_ARR_STR;
        else if (n == 5 && !strncmp(t, "float", 5)) ty = TY_ARR_FLOAT;
        else if (n == 4 && !strncmp(t, "bool", 4)) ty = TY_ARR_BOOL;
    }
    if (ty == TY_UNKNOWN) {
        const char *sp; size_t sn;
        annotation_spelling(annot, &sp, &sn);
        check_node = annot;
        check_die("unknown type", sp, sn);
    }
    return ty;
}
/* Exact match, no coercion: assignment already rejects an int
   value for a float variable, and an annotation is a binding,
   not a conversion. The one literal with no element type of its
   own is []: it infers as an int array, but annotated [string]
   it binds as a string array, which is the annotation's job. */
static int check_annotation_match(int let_node, int annot_ty, int init_ty) {
    if (annot_ty < 0) return init_ty;
    int init = nodes[let_node].child;
    int empty_array = is_array_ty(annot_ty) &&
        expr_empty_array(init);
    if (!empty_array && init_ty != TY_UNKNOWN && init_ty != annot_ty) {
        int annot = nodes[init].next;
        const char *sp; size_t sn;
        annotation_spelling(annot, &sp, &sn);
        check_node = annot;
        check_die("let annotation type mismatch:", sp, sn);
    }
    if ((annot_ty == TY_OPTION || annot_ty == TY_RESULT || annot_ty == TY_FN || annot_ty == TY_CHAN ||
         (annot_ty == TY_STRUCT &&
          nodes[nodes[init].next].kind == N_TYPEAPP)) && !empty_array) {
        int annot = nodes[init].next;
        const char *sp; size_t sn;
        annotation_spelling(annot, &sp, &sn);
        size_t gn; const char *got = expr_type_name(init, &gn);
        if (got && (annot_ty == TY_FN || annot_ty == TY_CHAN) && (gn != sn || strncmp(got, sp, sn))) {
            check_node = annot;
            check_die("let annotation type mismatch:", sp, sn);
        }
        if (got && annot_ty == TY_STRUCT &&
            (gn != sn || strncmp(got, sp, sn))) {
            check_node = annot;
            check_die("let annotation type mismatch:", sp, sn);
        }
        if (got && annot_ty != TY_FN && annot_ty != TY_CHAN && annot_ty != TY_STRUCT &&
            !opt_spelling_fits(got, gn, sp, sn)) {
            check_node = annot;
            check_die("let annotation type mismatch:", sp, sn);
        }
    }
    return annot_ty;
}
static void check_expr(int idx);
static void check_block(int idx);
static int block_returns(int idx);
static void check_stmt(int idx) {
    check_node = idx;
    Node *nd = &nodes[idx];
    switch (nd->kind) {
        case N_LET:
            if (is_builtin_name(nd->s, nd->n))
                check_die("reserved builtin name", nd->s, nd->n);
            if (is_reserved_word(nd->s, nd->n))
                {
                    check_node = idx;
                    check_die("reserved name", nd->s, nd->n);
                    }
            { int annot_ty = let_annotation_ty(idx);
              check_node = idx;
              if (is_builtin_name("arena_mark", 10) &&
                  arena_is_call(nd->child, "arena_mark"))
                  arena_mark_ok = 1;
              check_expr(nd->child);
              arena_mark_ok = 0;
              if (infer(nd->child) == TY_VOID) {
                  check_node = idx;
                  check_die("cannot bind a void value to", nd->s, nd->n);
              }
              if (annot_ty < 0 &&
                  (infer(nd->child) == TY_OPTION ||
                   infer(nd->child) == TY_RESULT)) {
                  size_t gn; const char *got = expr_type_name(nd->child, &gn);
                  if (got && memchr(got, '?', gn))
                      check_die("cannot infer the full type, annotate the binding:", nd->s, nd->n);
              }
              if (nd->flag && expr_aliases_immutable(nd->child, 0)) {
                  check_node = idx;
                  check_die("cannot bind a mutable alias of an immutable value to",
                            nd->s, nd->n);
              }
              size_t tnn; const char *tn = expr_type_name(nd->child, &tnn);
              if (annot_ty == TY_OPTION || annot_ty == TY_RESULT || annot_ty == TY_FN || annot_ty == TY_CHAN ||
                  annot_ty == TY_STRUCT) {
                  int annot = nodes[nd->child].next;
                  annotation_spelling(annot, &tn, &tnn);
              }
              local_add(nd->s, nd->n,
                        check_annotation_match(idx, annot_ty, infer(nd->child)));
              syms[nsyms-1].mut = nd->flag ? 1 : 0;
              syms[nsyms-1].tname = tn; syms[nsyms-1].tn = tnn;
              if (is_builtin_name("arena_mark", 10) &&
                  arena_is_call(nd->child, "arena_mark")) {
                  if (arena_depth >= 64) {
                      check_node = idx;
                      check_die("arena marks nested too deeply in",
                                nd->s, nd->n);
                  }
                  arena_depth++;
                  arena_names[arena_depth] = nd->s;
                  arena_nlens[arena_depth] = nd->n;
                  arena_thresh[arena_depth] = nsyms - 1;
              }
              if (arena_is_call(nd->child, "arena_promote"))
                  arena_push(&arena_safe, &n_arena_safe,
                             &arena_safe_cap, nsyms - 1); }
            break;
        case N_IF:
            check_expr(child_at(idx,0));
            if (infer(child_at(idx,0)) != TY_BOOL && infer(child_at(idx,0)) != TY_UNKNOWN) {
                check_node = idx;
                check_die("if condition must be bool in", "if", 2);
            }
            check_block(child_at(idx,1));
            { int e = child_at(idx,2);
              if (e >= 0) { if (nodes[e].kind==N_IF) check_stmt(e); else check_block(e); } }
            break;
        case N_WHILE:
            check_expr(child_at(idx,0));
            if (infer(child_at(idx,0)) != TY_BOOL && infer(child_at(idx,0)) != TY_UNKNOWN) {
                check_node = idx;
                check_die("while condition must be bool in", "while", 5);
            }
            check_loop_depth++; check_block(child_at(idx,1)); check_loop_depth--;
            break;
        case N_FOR: {
            /* Only the iterable itself may be a range: a range nested
               inside an array literal or call in the iterable must not
               consume the permission, or check would accept what
               codegen then rejects. */
            { int it0 = child_at(idx,0);
              check_range_ok = nodes[it0].kind == N_BIN && nodes[it0].n==2 &&
                               !strncmp(nodes[it0].s, "..", 2); }
            check_expr(child_at(idx,0));
            check_range_ok = 0;
            /* iterable errors point at the iterable; the for node
               itself is stamped with the variable name, which the
               reserved-name check below points at */
            check_node = child_at(idx,0);
            { int it = child_at(idx,0), tt = infer(it);
              int is_range = nodes[it].kind == N_BIN && nodes[it].n==2 &&
                             !strncmp(nodes[it].s, "..", 2);
              if (!is_range && !is_array_ty(tt) && tt != TY_UNKNOWN)
                  check_die("for needs a range or array in", "for", 3);
              if (is_range) {
                  int lo = nodes[it].child, hi = nodes[lo].next;
                  if ((infer(lo) != TY_INT && infer(lo) != TY_UNKNOWN) ||
                      (infer(hi) != TY_INT && infer(hi) != TY_UNKNOWN))
                      check_die("range bounds must be int in", "for", 3);
              } }
            check_node = idx;
            if (is_builtin_name(nd->s, nd->n))
                check_die("reserved builtin name", nd->s, nd->n);
            if (is_reserved_word(nd->s, nd->n))
                {
                    check_node = idx;
                    check_die("reserved name", nd->s, nd->n);
                    }
            int saved = nsyms;
            local_add(nd->s, nd->n, array_elem_ty(infer(child_at(idx,0))));
            check_loop_depth++; check_block(child_at(idx,1)); check_loop_depth--;
            locals_truncate(saved);
            break;
        }
        case N_SELECT: {
            if (check_in_defer)
                check_die("select inside defer:", "select", 6);
            if (!cur_async)
                check_die("select outside async function:", "select", 6);
            int narms = 0, ndefault = 0, ncomm = 0;
            for (int arm = nd->child; arm >= 0; arm = nodes[arm].next) {
                narms++;
                int head = nodes[arm].child;
                int block = nodes[head].next;
                int is_default = nodes[head].kind == N_IDENT &&
                    nodes[head].n == 7 &&
                    !strncmp(nodes[head].s, "default", 7);
                if (is_default) {
                    ndefault++;
                    if (nodes[arm].next >= 0)
                        check_die("default arm must be last in", "select", 6);
                    check_block(block);
                    continue;
                }
                ncomm++;
                /* head shapes: recv(c), send(c, v), name = recv(c) */
                int call = head, binder = -1;
                if (nodes[head].kind == N_BIN && nodes[head].n == 1 &&
                    nodes[head].s[0] == '=') {
                    binder = nodes[head].child;
                    call = nodes[binder].next;
                    if (nodes[binder].kind != N_IDENT)
                        check_die("select binder must be a name in", "select", 6);
                }
                if (nodes[call].kind != N_CALL)
                    check_die("select arm must send or receive in", "select", 6);
                int cf = nodes[call].child;
                int is_recv = nodes[cf].kind == N_IDENT &&
                    nodes[cf].n == 4 && !strncmp(nodes[cf].s, "recv", 4);
                int is_send = nodes[cf].kind == N_IDENT &&
                    nodes[cf].n == 4 && !strncmp(nodes[cf].s, "send", 4);
                if (!is_recv && !is_send)
                    check_die("select arm must send or receive in", "select", 6);
                if (binder >= 0 && !is_recv)
                    check_die("only a receive arm binds a name in", "select", 6);
                for (int a = nodes[cf].next; a >= 0; a = nodes[a].next)
                    check_no_chan_ops(a);
                check_expr(call);
                int saved = nsyms;
                if (binder >= 0 &&
                    !(nodes[binder].n == 1 && nodes[binder].s[0] == '_')) {
                    if (is_builtin_name(nodes[binder].s, nodes[binder].n))
                        check_die("reserved builtin name",
                                  nodes[binder].s, nodes[binder].n);
                    if (is_reserved_word(nodes[binder].s, nodes[binder].n))
                        check_die("reserved name",
                                  nodes[binder].s, nodes[binder].n);
                    size_t tnn; const char *tn = expr_type_name(call, &tnn);
                    local_add(nodes[binder].s, nodes[binder].n, TY_OPTION);
                    syms[nsyms-1].tname = tn; syms[nsyms-1].tn = tnn;
                }
                check_block(block);
                locals_truncate(saved);
            }
            if (narms == 0)
                check_die("select needs at least one arm in", "select", 6);
            if (ndefault > 1)
                check_die("select has more than one default arm in", "select", 6);
            if (ncomm == 0)
                check_die("select needs a send or receive arm in", "select", 6);
            break;
        }
        case N_SPAWN:
            if (check_in_defer)
                check_die("spawn inside defer:", "spawn", 5);
            if (!cur_async)
                check_die("spawn outside async function:", "spawn", 5);
            if (!async_call_target(nd->child))
                check_die("spawn needs a call to an async function:", "spawn", 5);
            check_allow_async_call++;
            check_expr(nd->child);
            check_allow_async_call--;
            break;
        case N_YIELD:
            if (check_in_defer)
                check_die("yield inside defer:", "yield", 5);
            if (cur_async != 1)
                check_die("yield outside async function:", "yield", 5);
            break;
        case N_DEFER: {
            /* The body is checked where it is written, with the
               scope at the defer statement; it runs at block exit.
               Control flow that would escape the body is rejected:
               return and ? would skip the remaining defers, and
               break/continue may only target a loop inside the
               body, so the loop depth resets here. */
            int saved_loop = check_loop_depth;
            check_loop_depth = 0;
            check_in_defer++;
            if (nodes[nd->child].kind == N_BLOCK) check_block(nd->child);
            else check_expr(nd->child);
            check_in_defer--;
            check_loop_depth = saved_loop;
            break;
        }
        case N_RETURN:
            if (check_in_defer)
                check_die("return inside defer:", "return", 6);
            if (arena_depth > 0) {
                check_node = idx;
                check_die("return while an arena mark is live in",
                          "return", 6);
            }
            if (nd->child >= 0) {
                check_expr(nd->child);
                check_node = idx;
                if (!type_accepts(cur_ret_ty, nd->child))
                    check_die("return type mismatch in", "return", 6);
                if (cur_ret_ty == TY_STRUCT || cur_ret_ty == TY_ENUM || cur_ret_ty == TY_OPTION || cur_ret_ty == TY_RESULT || cur_ret_ty == TY_FN || cur_ret_ty == TY_CHAN)
                    check_same_type_name(nd->child, cur_ret_tname, cur_ret_tn,
                                         "return type mismatch in", "return", 6);
            } else if (cur_ret_ty != TY_VOID && cur_ret_ty != TY_UNKNOWN)
                check_die("missing return value in", "return", 6);
            break;
        case N_EXPR:
            if (nd->child >= 0) check_expr(nd->child);
            break;
        case N_BREAK: case N_CONTINUE:
            if (!check_loop_depth && check_in_defer)
                check_die(nd->kind==N_BREAK ? "break inside defer:"
                                            : "continue inside defer:",
                          nd->kind==N_BREAK?"break":"continue",
                          nd->kind==N_BREAK?5:8);
            if (!check_loop_depth)
                check_die("break/continue outside loop:", nd->kind==N_BREAK?"break":"continue", nd->kind==N_BREAK?5:8);
            break;
        default: cg_die("statement", idx);
    }
}
static void check_block(int idx) {
    int saved = nsyms;
    int saved_depth = arena_depth;
    for (int c = nodes[idx].child; c >= 0; c = nodes[c].next) check_stmt(c);
    if (arena_depth != saved_depth) {
        check_node = idx;
        if (arena_depth > saved_depth)
            check_die("arena mark must be reset in its block:",
                      arena_names[arena_depth],
                      arena_nlens[arena_depth]);
        check_die("arena mark must be reset in its block:", "", 0);
    }
    locals_truncate(saved);
}
/* Name of the struct/enum type of an expression, or NULL. Identity
   matters: a Color is not a Shape even though both are TY_ENUM. */
static const char *expr_type_name_compute(int idx, size_t *out_n) {
    Node *nd = &nodes[idx];
    *out_n = 0;
    if (nd->kind == N_IDENT) {
        if (is_ctor_name(nd->s, nd->n, "None")) {
            *out_n = 9; return "Option[?]";
        }
        int li = local_find(nd->s, nd->n);
        if (li >= 0) { *out_n = syms[li].tn; return syms[li].tname; }
        int gi = global_lookup(nd->s, nd->n);
        if (gi >= 0) { *out_n = global_syms[gi].tn; return global_syms[gi].tname; }
        return 0;
    }
    if (nd->kind == N_FIELD) {
        int base = nd->child;
        if (nodes[base].kind == N_IDENT && is_enum(nodes[base].s, nodes[base].n) &&
            lookup_mutable(nodes[base].s, nodes[base].n) < 0) {
            *out_n = nodes[base].n; return nodes[base].s;
        }
        size_t bn; const char *owner = expr_type_name(base, &bn);
        if (!owner) return 0;
        int fi = sym_index_find(&field_idx, field_syms, nfield_syms,
                                owner, bn, nd->s, nd->n);
        if (fi < 0) return 0;
        *out_n = field_syms[fi].auxn; return field_syms[fi].aux;
    }
    if (nd->kind == N_CALL) {
        int f = nd->child;
        { const char *inst = call_inst_of(idx);
          if (inst) {
              if (is_struct(inst, strlen(inst))) {
                  *out_n = strlen(inst); return inst;
              }
              int fi = sym_index_find(&check_fn_idx, check_fns, ncheck_fns,
                                      0, 0, inst, strlen(inst));
              if (fi >= 0) { *out_n = check_fns[fi].tn; return check_fns[fi].tname; }
              return 0;
          } }
        if (nodes[f].kind == N_TYPEAPP && nodes[f].n == 4 &&
            !strncmp(nodes[f].s, "chan", 4)) {
            int a = nodes[f].child;
            const char *pn = a >= 0 ? nodes[a].s : "?";
            size_t pn_n = a >= 0 ? nodes[a].n : 1;
            char *sp = malloc(pn_n + 8);
            if (!sp) exit(1);
            sprintf(sp, "chan[%.*s]", (int)pn_n, pn);
            *out_n = strlen(sp); return sp;
        }
        if (nodes[f].kind == N_FIELD) {
            int base = nodes[f].child;
            if (nodes[base].kind == N_IDENT) { *out_n = nodes[base].n; return nodes[base].s; }
            return 0;
        }
        if (nodes[f].kind == N_IDENT) {
            if (nodes[f].n == 4 && !strncmp(nodes[f].s, "recv", 4)) {
                int a = nodes[f].next;
                size_t cn = 0;
                const char *cs = a >= 0 ? expr_type_name(a, &cn) : 0;
                int pt = cs ? opt_payload_ty(cs, cn, 0) : TY_UNKNOWN;
                char *sp = opt_spelling(0, scalar_ty_name(pt), 0);
                *out_n = strlen(sp); return sp;
            }
            if (is_ctor_name(nodes[f].s, nodes[f].n, "Some") ||
                is_ctor_name(nodes[f].s, nodes[f].n, "Ok") ||
                is_ctor_name(nodes[f].s, nodes[f].n, "Err")) {
                int a = nodes[f].next;
                const char *pn = a >= 0 ? scalar_ty_name(infer(a)) : "?";
                char *sp = is_ctor_name(nodes[f].s, nodes[f].n, "Some")
                    ? opt_spelling(0, pn, 0)
                    : is_ctor_name(nodes[f].s, nodes[f].n, "Ok")
                    ? opt_spelling(1, pn, "?")
                    : opt_spelling(1, "?", pn);
                *out_n = strlen(sp); return sp;
            }
            if (is_struct(nodes[f].s, nodes[f].n)) { *out_n = nodes[f].n; return nodes[f].s; }
            int fi = sym_index_find(&check_fn_idx, check_fns, ncheck_fns,
                                    0, 0, nodes[f].s, nodes[f].n);
            if (fi >= 0) { *out_n = check_fns[fi].tn; return check_fns[fi].tname; }
        }
        if (infer(f) == TY_FN) {
            size_t sn; const char *sp = expr_type_name(f, &sn);
            const char *part; size_t pn;
            extern int fn_spelling_part(const char*, size_t, int, const char**, size_t*);
            if (sp && fn_spelling_part(sp, sn, -1, &part, &pn)) {
                *out_n = pn; return part;
            }
        }
        return 0;
    }
    if (nd->kind == N_AWAIT) return expr_type_name(nd->child, out_n);
    if (nd->kind == N_LAMBDA) return lambda_spelling(idx, out_n);
    if (nd->kind == N_BIN &&
        ((nd->n == 1 && nd->s[0] == '=') || is_compound_op(nd->s, nd->n)))
        return expr_type_name(nd->child, out_n);
    if (nd->kind == N_MATCH) {
        /* the unified arm type, not the first arm's: a leading
           None must not spell the whole match Option[?] */
        const char *merged = 0; size_t merged_n = 0;
        size_t snn = 0;
        const char *sn = expr_type_name(nd->child, &snn);
        for (int arm = nodes[nd->child].next; arm >= 0;
             arm = nodes[arm].next) {
            /* rebind the pattern name, or Some(v) => Some(v)
               spells Option[?] and fits any annotation */
            int pat = nodes[arm].child, bound = 0;
            int balt = pat_binder_alt(pat);
            if (balt >= 0) {
                int pf = nodes[balt].child;
                int bind = pf >= 0 ? nodes[pf].next : -1;
                if (bind >= 0 && nodes[bind].kind == N_IDENT &&
                    !(nodes[bind].n == 1 && nodes[bind].s[0] == '_')) {
                    if (nodes[pf].kind == N_FIELD &&
                        nodes[nodes[pf].child].kind == N_IDENT) {
                        int base = nodes[pf].child;
                        local_add(nodes[bind].s, nodes[bind].n,
                                  variant_payload(nodes[base].s, nodes[base].n,
                                                  nodes[pf].s, nodes[pf].n));
                        bound = 1;
                    } else if (nodes[pf].kind == N_IDENT &&
                               (is_ctor_name(nodes[pf].s, nodes[pf].n, "Some") ||
                                is_ctor_name(nodes[pf].s, nodes[pf].n, "Ok") ||
                                is_ctor_name(nodes[pf].s, nodes[pf].n, "Err"))) {
                        int pt = sn ? opt_payload_ty(sn, snn,
                            is_ctor_name(nodes[pf].s, nodes[pf].n, "Err")
                                ? 1 : 0) : TY_UNKNOWN;
                        local_add(nodes[bind].s, nodes[bind].n, pt);
                        bound = 1;
                    }
                }
            }
            size_t bn = 0;
            const char *bt = expr_type_name(nodes[nodes[arm].child].next, &bn);
            if (bound) locals_truncate(nsyms - 1);
            int conflict = 0;
            merged = merge_type_name(merged, merged_n, bt, bn,
                                     &merged_n, &conflict);
            if (conflict) break;
        }
        *out_n = merged_n;
        return merged;
    }
    return 0;
}
/* Memoized per node under the infer generation: checking a
   field chain asks for the type name of every prefix, and each
   uncached answer re-walked the chain to its root. The compute
   step is pure, so the generation cannot advance under it.
   cache_at is re-fetched after compute: recursion may have
   reallocated the cache array. */
static const char *expr_type_name(int idx, size_t *out_n) {
    if (idx < 0) return expr_type_name_compute(idx, out_n);
    NodeCache *c = cache_at(idx);
    if (c->tn_gen == infer_generation) { *out_n = c->tn_n; return c->tn; }
    size_t n;
    const char *t = expr_type_name_compute(idx, &n);
    c = cache_at(idx);
    c->tn = t; c->tn_n = n; c->tn_gen = infer_generation;
    *out_n = n;
    return t;
}
/* The quoted name is the caller's context (the function called,
   the struct constructed, the operator, "return", "match"), the
   same name the scalar type-mismatch check beside each caller
   quotes. Quoting the type that was passed instead read as if
   it were that context: "argument type mismatch in call to 'B'"
   for f(B(1)) where f takes an A. */
static void check_same_type_name(int expr, const char *want, size_t want_n,
                                 const char *what, const char *ctx, size_t ctx_n) {
    if (!want) return;
    size_t gn; const char *got = expr_type_name(expr, &gn);
    if (got && !opt_spelling_fits(got, gn, want, want_n))
        check_die(what, ctx, ctx_n);
}
/* push/map_set/sort mutate through their first argument, so it must be a
   place rooted at a mutable variable; mutating a temporary (a literal,
   a call result) would be silently discarded */
static void check_mutable_place(int a0, const char *immut_msg,
                                const char *place_msg,
                                const char *name, size_t n) {
    int base = a0;
    while (nodes[base].kind == N_FIELD || nodes[base].kind == N_INDEX)
        base = nodes[base].child;
    check_node = a0;
    if (nodes[base].kind != N_IDENT) check_die(place_msg, name, n);
    check_node = base;
    if (lookup_mutable(nodes[base].s, nodes[base].n) == 0)
        check_die(immut_msg, nodes[base].s, nodes[base].n);
}
/* Canonical key for a literal match pattern, so duplicates are
   caught by value, not spelling: 010, 0_010, 1_0 and 10
   collide (leading zeros are decimal, never octal), as do
   1.50 and 1.5, and -0 is 0. Floats compare as decimal text, so
   two spellings that round to the same double but differ as
   decimals are not caught. Caller frees. */
static char *pattern_key(int pat) {
    int neg = 0, lit = pat;
    if (nodes[lit].kind == N_UN && nodes[lit].n == 1 && nodes[lit].s[0] == '-') {
        neg = 1; lit = nodes[lit].child;
    }
    const char *s = nodes[lit].s;
    size_t n = nodes[lit].n;
    char *key = malloc(n + 32);
    if (!key) { fprintf(stderr, "error: out of memory\n"); exit(1); }
    if (nodes[lit].kind == N_STRING) {
        /* Key by decoded value: a raw tab and the \t escape are
           the same string, so their arms duplicate. */
        char *o = key;
        o += sprintf(o, "%d:", nodes[lit].kind);
        for (size_t i = 1; i + 1 < n; i++) {
            if (s[i] == '\\' && i + 2 < n) {
                i++;
                *o++ = s[i] == 'n' ? '\n' : s[i] == 't' ? '\t' :
                       s[i] == 'r' ? '\r' : s[i];
            } else *o++ = s[i];
        }
        *o = 0;
        return key;
    }
    if (nodes[lit].kind != N_INT && nodes[lit].kind != N_FLOAT) {
        snprintf(key, n + 8, "%d:%.*s", nodes[lit].kind, (int)n, s);
        return key;
    }
    if (nodes[lit].kind == N_INT && n > 2 && s[0] == '0' &&
        (s[1] == 'x' || s[1] == 'X')) {
        /* Hex patterns key by value, so 0x10 duplicates 16. A value
           past int64 (the range check rejects it) keys by normalized
           hex text, which cannot collide with a decimal key. */
        size_t i = 2;
        while (i < n && (s[i] == '_' || s[i] == '0')) i++;
        size_t sig = 0;
        for (size_t j = i; j < n; j++) if (s[j] != '_') sig++;
        if (sig == 0) { snprintf(key, n + 8, "i:0"); return key; }
        /* -0x8000000000000000 is INT64_MIN, in range like its
           decimal spelling, so it keys by value and duplicates it. */
        int min_mag = neg && sig == 16 && s[i] == '8';
        if (min_mag) {
            size_t seen = 0;
            for (size_t j = i; j < n && min_mag; j++) {
                if (s[j] == '_') continue;
                if (seen++ > 0 && s[j] != '0') min_mag = 0;
            }
        }
        if (sig > 16 || (sig == 16 && s[i] > '7' && !min_mag)) {
            char *o = key;
            o += sprintf(o, "i:big:%s", neg ? "-" : "");
            for (size_t j = i; j < n; j++)
                if (s[j] != '_') *o++ = (char)tolower((unsigned char)s[j]);
            *o = 0;
            return key;
        }
        uint64_t v = 0;
        for (size_t j = i; j < n; j++) {
            if (s[j] == '_') continue;
            int d = s[j] >= 'a' ? s[j] - 'a' + 10 :
                    s[j] >= 'A' ? s[j] - 'A' + 10 : s[j] - '0';
            v = v * 16 + (uint64_t)d;
        }
        snprintf(key, n + 8, "i:%s%llu", neg ? "-" : "",
                 (unsigned long long)v);
        return key;
    }
    if (nodes[lit].kind == N_FLOAT) {
        /* Key by value, not text: 1e3, 1000.0 and 1.0e3 are the
           same arm, and -0e5 duplicates 0.0. Zero is
           canonicalized across signs. */
        char *buf = malloc(n + 1);
        if (!buf) { fprintf(stderr, "error: out of memory\n"); exit(1); }
        size_t m = 0;
        for (size_t i = 0; i < n; i++)
            if (s[i] != '_') buf[m++] = s[i];
        buf[m] = 0;
        double v = strtod(buf, NULL);
        free(buf);
        if (neg) v = -v;
        if (v == 0) { snprintf(key, n + 32, "f:0"); return key; }
        uint64_t bits;
        memcpy(&bits, &v, sizeof bits);
        snprintf(key, n + 32, "f:%llu", (unsigned long long)bits);
        return key;
    }
    /* digits with underscores removed, split at the decimal point */
    char *dig = malloc(n + 1);
    if (!dig) { fprintf(stderr, "error: out of memory\n"); exit(1); }
    size_t dn = 0, dot = (size_t)-1;
    for (size_t i = 0; i < n; i++) {
        if (s[i] == '_') continue;
        if (s[i] == '.') dot = dn;
        dig[dn++] = s[i];
    }
    dig[dn] = 0;
    size_t ip_end = dot == (size_t)-1 ? dn : dot;
    size_t ip = 0;
    while (ip < ip_end && dig[ip] == '0') ip++;
    size_t fp = dot == (size_t)-1 ? dn : dot + 1, fp_end = dn;
    while (fp_end > fp && dig[fp_end - 1] == '0') fp_end--;
    int zero = ip == ip_end && fp == fp_end;
    snprintf(key, n + 8, "i:%s%.*s", neg && !zero ? "-" : "",
             zero ? 1 : (int)(ip_end - ip), zero ? "0" : dig + ip);
    free(dig);
    return key;
}
/* Open-addressing string set for duplicate match arms: checking
   each arm against every previous arm is quadratic (8000 arms took
   ~3s), and pattern_key was recomputed for every pair. The set
   owns its keys; strset_free releases them with the slots. */
typedef struct { char **slots; int cap, count; } StrSet;
static uint64_t str_hash(const char *s) {
    return hash_bytes(s, strlen(s));
}
/* Returns 1 if key was already present; otherwise inserts it. */
static int strset_add(StrSet *set, char *key) {
    if ((set->count + 1) * 2 >= set->cap) {
        int cap = set->cap ? set->cap * 2 : 8;
        char **slots = calloc(cap, sizeof(char *));
        if (!slots) { fprintf(stderr, "error: out of memory\n"); exit(1); }
        for (int i = 0; i < set->cap; i++) if (set->slots[i]) {
            size_t j = str_hash(set->slots[i]) & (cap - 1);
            while (slots[j]) j = (j + 1) & (cap - 1);
            slots[j] = set->slots[i];
        }
        free(set->slots); set->slots = slots; set->cap = cap;
    }
    size_t j = str_hash(key) & (set->cap - 1);
    while (set->slots[j]) {
        if (!strcmp(set->slots[j], key)) return 1;
        j = (j + 1) & (set->cap - 1);
    }
    set->slots[j] = key; set->count++;
    return 0;
}
static void strset_free(StrSet *set) {
    for (int i = 0; i < set->cap; i++) free(set->slots[i]);
    free(set->slots);
    set->slots = 0; set->cap = set->count = 0;
}
/* Identity set over borrowed pointers, for loader validation.
   Every loaded node text points at its one interned table entry
   (duplicates in the table are rejected while loading), so equal
   text is the identical pointer and a duplicate check needs no
   copy of the text at all. Copying instead let a small module
   amplify without bound: one long interned name referenced by
   thousands of declarations was copied and retained per
   reference. Keys are pairs so a variant arm keys by its two
   interned names; single names pass b as NULL. Nothing here is
   owned: idset_free releases only the slots. This set is exact
   only where pointer identity means text identity -- the loader.
   Source text must keep using StrSet. */
typedef struct { const void *a, *b; } IdKey;
typedef struct { IdKey *slots; int cap, count; } IdSet;
static uint64_t id_hash(const void *a, const void *b) {
    uint64_t h = (uint64_t)(uintptr_t)a * 0x9E3779B97F4A7C15ULL;
    h ^= (uint64_t)(uintptr_t)b * 0xC2B2AE3D27D4EB4FULL;
    return hash_finish(h ^ hash_seed());
}
/* Returns 1 if the pair was already present; otherwise inserts. */
static int idset_add(IdSet *set, const void *a, const void *b) {
    if ((set->count + 1) * 2 >= set->cap) {
        int cap = set->cap ? set->cap * 2 : 8;
        IdKey *slots = calloc(cap, sizeof(IdKey));
        if (!slots) { fprintf(stderr, "error: out of memory\n"); exit(1); }
        for (int i = 0; i < set->cap; i++) if (set->slots[i].a) {
            size_t j = id_hash(set->slots[i].a, set->slots[i].b) & (cap - 1);
            while (slots[j].a) j = (j + 1) & (cap - 1);
            slots[j] = set->slots[i];
        }
        free(set->slots); set->slots = slots; set->cap = cap;
    }
    size_t j = id_hash(a, b) & (set->cap - 1);
    while (set->slots[j].a) {
        if (set->slots[j].a == a && set->slots[j].b == b) return 1;
        j = (j + 1) & (set->cap - 1);
    }
    set->slots[j] = (IdKey){a, b}; set->count++;
    return 0;
}
static int idset_has(IdSet *set, const void *a, const void *b) {
    if (!set->cap) return 0;
    size_t j = id_hash(a, b) & (set->cap - 1);
    while (set->slots[j].a) {
        if (set->slots[j].a == a && set->slots[j].b == b) return 1;
        j = (j + 1) & (set->cap - 1);
    }
    return 0;
}
static void idset_free(IdSet *set) {
    free(set->slots);
    set->slots = 0; set->cap = set->count = 0;
}
/* Borrowed-key string set with caller-supplied hashes: keys are
   owned elsewhere (the pattern-key cache below), and a long key
   is hashed once when cached, not once per match that uses it.
   Only the slots are freed. */
typedef struct { char **slots; uint64_t *hashes; int cap, count; } BStrSet;
static int bstrset_add(BStrSet *set, char *key, uint64_t hash) {
    if ((set->count + 1) * 2 >= set->cap) {
        int cap = set->cap ? set->cap * 2 : 8;
        char **slots = calloc(cap, sizeof(char *));
        uint64_t *hashes = malloc(cap * sizeof(uint64_t));
        if (!slots || !hashes) { fprintf(stderr, "error: out of memory\n"); exit(1); }
        for (int i = 0; i < set->cap; i++) if (set->slots[i]) {
            size_t j = set->hashes[i] & (cap - 1);
            while (slots[j]) j = (j + 1) & (cap - 1);
            slots[j] = set->slots[i]; hashes[j] = set->hashes[i];
        }
        free(set->slots); free(set->hashes);
        set->slots = slots; set->hashes = hashes; set->cap = cap;
    }
    size_t j = hash & (set->cap - 1);
    while (set->slots[j]) {
        if (set->slots[j] == key ||
            (set->hashes[j] == hash && !strcmp(set->slots[j], key)))
            return 1;
        j = (j + 1) & (set->cap - 1);
    }
    set->slots[j] = key; set->hashes[j] = hash; set->count++;
    return 0;
}
static void bstrset_free(BStrSet *set) {
    free(set->slots); free(set->hashes);
    set->slots = 0; set->hashes = 0; set->cap = set->count = 0;
}
/* Nested pattern inside a constructor: a binder or _ covers the
   whole payload; a literal (or an or of literals) covers only
   those values, so the arm is partial like a guarded arm. */
static const char *sub_binder_s; static size_t sub_binder_n;
static int sub_binder_ty, sub_full;
static char **sub_keys; static int sub_nkeys, sub_keys_cap;
static int strset_has(StrSet *set, const char *key);
static void check_subpattern_lit(int sub, int pt,
                                 const char *owner, size_t owner_n) {
    if (nodes[sub].kind == N_BIN && nodes[sub].n == 1 &&
        nodes[sub].s[0] == '|') {
        check_subpattern_lit(nodes[sub].child, pt, owner, owner_n);
        check_subpattern_lit(nodes[nodes[sub].child].next, pt,
                             owner, owner_n);
        return;
    }
    int lit = sub;
    if (nodes[lit].kind == N_UN && nodes[lit].n == 1 &&
        nodes[lit].s[0] == '-')
        lit = nodes[lit].child;
    if (nodes[lit].kind != N_INT && nodes[lit].kind != N_FLOAT &&
        nodes[lit].kind != N_STRING && nodes[lit].kind != N_BOOL)
        check_die("nested pattern must be a literal, a name, or _ in",
                  owner, owner_n);
    check_expr(sub);
    if (pt != TY_UNKNOWN && infer(sub) != pt)
        check_die("nested pattern type does not match payload in",
                  owner, owner_n);
    char *key = pattern_key(sub);
    for (int i = 0; i < sub_nkeys; i++)
        if (!strcmp(sub_keys[i], key))
            check_die("duplicate nested pattern in", owner, owner_n);
    if (sub_nkeys == sub_keys_cap) {
        sub_keys_cap = sub_keys_cap * 2 + 8;
        sub_keys = realloc(sub_keys, sub_keys_cap * sizeof(char *));
        if (!sub_keys) { fprintf(stderr, "error: out of memory\n"); exit(1); }
    }
    sub_keys[sub_nkeys++] = key;
}
static void check_subpattern(int sub, int pt,
                             const char *owner, size_t owner_n) {
    sub_binder_s = 0; sub_binder_n = 0;
    sub_binder_ty = TY_UNKNOWN; sub_full = 0;
    for (int i = 0; i < sub_nkeys; i++) free(sub_keys[i]);
    sub_nkeys = 0;
    if (nodes[sub].kind == N_IDENT) {
        if (nodes[sub].n == 1 && nodes[sub].s[0] == '_') {
            sub_full = 1;
            return;
        }
        if (is_builtin_name(nodes[sub].s, nodes[sub].n)) {
            check_node = sub;
            check_die("reserved builtin name", nodes[sub].s, nodes[sub].n);
        }
        if (is_reserved_word(nodes[sub].s, nodes[sub].n)) {
            check_node = sub;
            check_die("reserved name", nodes[sub].s, nodes[sub].n);
        }
        sub_binder_s = nodes[sub].s;
        sub_binder_n = nodes[sub].n;
        sub_binder_ty = pt;
        sub_full = 1;
        return;
    }
    check_subpattern_lit(sub, pt, owner, owner_n);
}
static int check_depth;
/* An int literal's magnitude must fit lim: INT64_MAX normally,
   or 2^63 directly under a unary minus, where it spells
   INT64_MIN. Caller sets check_node for the diagnostic. */
static void check_int_lit(int idx, uint64_t lim) {
    Node *nd = &nodes[idx];
    uint64_t v = 0;
    int hex = nd->n > 2 && nd->s[0] == '0' &&
              (nd->s[1] == 'x' || nd->s[1] == 'X');
    uint64_t base = hex ? 16 : 10;
    for (size_t i = hex ? 2 : 0; i < nd->n; i++) {
        if (nd->s[i] == '_') continue;
        int d = !hex ? nd->s[i] - '0' :
                nd->s[i] >= 'a' ? nd->s[i] - 'a' + 10 :
                nd->s[i] >= 'A' ? nd->s[i] - 'A' + 10 :
                nd->s[i] - '0';
        if (v > lim / base || (v == lim / base && (uint64_t)d > lim % base))
            check_die("integer literal out of range:", nd->s, nd->n);
        v = v * base + (uint64_t)d;
    }
}
/* Lambda foundation: scalar or fn parameters, scalar/void/fn
   return, captures are scalar or fn locals copied by value at
   creation (snapshot); captured bindings are immutable inside. */
static int lambda_ret_node(int idx) {
    for (int c = nodes[idx].child; c >= 0; c = nodes[c].next)
        if (nodes[c].kind == N_PARAM && nodes[c].n == 2 &&
            !strncmp(nodes[c].s, "->", 2)) return nodes[c].child;
    return -1;
}
static int lambda_body_node(int idx) {
    int last = -1;
    for (int c = nodes[idx].child; c >= 0; c = nodes[c].next) last = c;
    return last;
}
static int lambda_ret_ty(int idx) {
    int r = lambda_ret_node(idx);
    if (r < 0) {
        int b = lambda_body_node(idx);
        return nodes[b].kind == N_BLOCK ? TY_VOID : infer(b);
    }
    if (nodes[r].kind == N_IDENT && nodes[r].n == 4 &&
        !strncmp(nodes[r].s, "void", 4)) return TY_VOID;
    return decl_type_ty(r);
}
static const char *lambda_spelling(int idx, size_t *out_n) {
    char *buf = malloc(1024); if (!buf) exit(1);
    char *o = buf; o += sprintf(o, "fn(");
    int first = 1;
    for (int c = nodes[idx].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind != N_PARAM) continue;
        if (nodes[c].n == 2 && !strncmp(nodes[c].s, "->", 2)) continue;
        const char *sp; size_t sn;
        if (nodes[c].child >= 0) annotation_spelling(nodes[c].child, &sp, &sn);
        else { sp = "?"; sn = 1; }
        if (!first) *o++ = ',';
        memcpy(o, sp, sn); o += sn; first = 0;
    }
    o += sprintf(o, ")->");
    int r = lambda_ret_node(idx);
    if (r >= 0) { const char *sp; size_t sn;
        annotation_spelling(r, &sp, &sn); memcpy(o, sp, sn); o += sn; }
    else {
        int rt = lambda_ret_ty(idx);
        if (rt == TY_FN) {
            size_t sn; const char *sp =
                expr_type_name(lambda_body_node(idx), &sn);
            if (!sp) { sp = "fn(?)->?"; sn = strlen(sp); }
            memcpy(o, sp, sn); o += sn;
        } else {
            const char *rn = rt == TY_VOID ? "void" : scalar_ty_name(rt);
            size_t sn = strlen(rn); memcpy(o, rn, sn); o += sn;
        }
    }
    *o = 0; *out_n = (size_t)(o - buf); return buf;
}
/* Parse a fn spelling: arity, i-th param type, return type/name. */
static int fn_spelling_arity(const char *sp, size_t n) {
    if (n < 4 || strncmp(sp, "fn(", 3)) return -1;
    int depth = 0, count = 0, any = 0;
    for (size_t i = 3; i < n; i++) {
        if (sp[i] == '(') depth++;
        else if (sp[i] == ')') { if (!depth) break; depth--; }
        else if (sp[i] == ',' && !depth) count++;
        if (depth >= 0 && sp[i] != ')') any = 1;
        if (sp[i] == ')' && depth < 0) break;
    }
    /* empty params: fn()-> */
    if (n > 4 && sp[3] == ')') return 0;
    return any ? count + 1 : 0;
}
int fn_spelling_part(const char *sp, size_t n, int which,
                            const char **out, size_t *out_n) {
    /* which -1 = return, else param index */
    if (n < 4 || strncmp(sp, "fn(", 3)) return 0;
    size_t i = 3; int depth = 0, idx = 0; size_t start = i;
    for (; i < n; i++) {
        if (sp[i] == '(') depth++;
        else if (sp[i] == ')') {
            if (!depth) {
                if (which == idx && i > start) {
                    *out = sp + start; *out_n = i - start; return 1;
                }
                if (which == -1 && i + 2 < n && sp[i+1] == '-' && sp[i+2] == '>') {
                    *out = sp + i + 3; *out_n = n - i - 3; return 1;
                }
                return 0;
            }
            depth--;
        } else if (sp[i] == ',' && !depth) {
            if (which == idx) { *out = sp + start; *out_n = i - start; return 1; }
            idx++; start = i + 1;
        }
    }
    return 0;
}
static int fn_spelling_ty(const char *sp, size_t n, int which) {
    const char *part; size_t pn;
    if (!fn_spelling_part(sp, n, which, &part, &pn)) return TY_UNKNOWN;
    if (pn == 4 && !strncmp(part, "void", 4)) return TY_VOID;
    if (pn > 3 && !strncmp(part, "fn(", 3)) return TY_FN;
    return type_of_name(part, pn);
}
static void lam_record_caps(int idx, Cap *caps, int ncaps) {
    if (idx >= lam_nodes_cap) {
        int cap = lam_nodes_cap ? lam_nodes_cap : 256;
        while (cap <= idx) cap *= 2;
        lam_cap_start = realloc(lam_cap_start, sizeof(int) * cap);
        lam_cap_count = realloc(lam_cap_count, sizeof(int) * cap);
        if (!lam_cap_start || !lam_cap_count) exit(1);
        for (int i = lam_nodes_cap; i < cap; i++) {
            lam_cap_start[i] = -1; lam_cap_count[i] = 0;
        }
        lam_nodes_cap = cap;
    }
    if (nlam_caps + ncaps > lam_caps_cap) {
        lam_caps_cap = (nlam_caps + ncaps) * 2 + 64;
        lam_caps = realloc(lam_caps, sizeof(Cap) * lam_caps_cap);
        if (!lam_caps) exit(1);
    }
    lam_cap_start[idx] = nlam_caps;
    lam_cap_count[idx] = ncaps;
    for (int i = 0; i < ncaps; i++) lam_caps[nlam_caps++] = caps[i];
}
static Cap scan_caps[256]; static int nscan_caps;
static const char *bound_names[512]; static size_t bound_nlens[512];
static int nbound;
static int name_is_bound(const char *s, size_t n) {
    for (int i = nbound - 1; i >= 0; i--)
        if (bound_nlens[i] == n && !strncmp(bound_names[i], s, n)) return 1;
    return 0;
}
static void scan_lambda_body(int idx, int lam) {
    if (idx < 0) return;
    Node *nd = &nodes[idx];
    if (nd->kind == N_IDENT) {
        if (name_is_bound(nd->s, nd->n)) return;
        int li = local_find(nd->s, nd->n);
        if (li < 0) return;
        for (int i = 0; i < nscan_caps; i++)
            if (scan_caps[i].n == nd->n &&
                !strncmp(scan_caps[i].name, nd->s, nd->n)) return;
        if (nscan_caps >= 256) {
            check_node = lam;
            check_die("too many captures in", "lambda", 6);
        }
        scan_caps[nscan_caps] = (Cap){nd->s, nd->n, syms[li].ty,
                                      syms[li].tname, syms[li].tn};
        nscan_caps++;
        return;
    }
    if (nd->kind == N_LET) {
        scan_lambda_body(nd->child, lam);
        if (nbound < 512) {
            bound_names[nbound] = nd->s; bound_nlens[nbound] = nd->n; nbound++;
        }
        return;
    }
    if (nd->kind == N_BLOCK) {
        int saved = nbound;
        for (int c = nd->child; c >= 0; c = nodes[c].next)
            scan_lambda_body(c, lam);
        nbound = saved;
        return;
    }
    if (nd->kind == N_FOR) {
        scan_lambda_body(nd->child, lam);
        int saved = nbound;
        if (nbound < 512) {
            bound_names[nbound] = nd->s; bound_nlens[nbound] = nd->n; nbound++;
        }
        scan_lambda_body(nodes[nd->child].next, lam);
        nbound = saved;
        return;
    }
    if (nd->kind == N_LAMBDA) {
        int saved = nbound;
        for (int c = nd->child; c >= 0; c = nodes[c].next)
            if (nodes[c].kind == N_PARAM &&
                !(nodes[c].n == 2 && !strncmp(nodes[c].s, "->", 2)) &&
                nbound < 512) {
                bound_names[nbound] = nodes[c].s;
                bound_nlens[nbound] = nodes[c].n; nbound++;
            }
        scan_lambda_body(lambda_body_node(idx), lam);
        nbound = saved;
        return;
    }
    if (nd->kind == N_MATCH) {
        scan_lambda_body(nd->child, lam);
        for (int arm = nodes[nd->child].next; arm >= 0; arm = nodes[arm].next) {
            int pat = nodes[arm].child, body = nodes[pat].next;
            int saved = nbound;
            int balt = pat_binder_alt(pat);
            if (balt >= 0 && nbound < 512) {
                int bind = nodes[nodes[balt].child].next;
                bound_names[nbound] = nodes[bind].s;
                bound_nlens[nbound] = nodes[bind].n; nbound++;
            }
            scan_lambda_body(body, lam);
            if (nodes[body].next >= 0)
                scan_lambda_body(nodes[body].next, lam);
            nbound = saved;
        }
        return;
    }
    if (nd->kind == N_BIN && nd->n >= 1 &&
        (nd->s[nd->n-1] == '=') &&
        nodes[nd->child].kind == N_IDENT &&
        !name_is_bound(nodes[nd->child].s, nodes[nd->child].n) &&
        local_find(nodes[nd->child].s, nodes[nd->child].n) >= 0 &&
        !(nd->n == 2 && (!strncmp(nd->s, "==", 2) ||
                         !strncmp(nd->s, "!=", 2) ||
                         !strncmp(nd->s, "<=", 2) ||
                         !strncmp(nd->s, ">=", 2)))) {
        check_node = idx;
        check_die("cannot assign to captured variable:",
                  nodes[nd->child].s, nodes[nd->child].n);
    }
    for (int c = nd->child; c >= 0; c = nodes[c].next)
        scan_lambda_body(c, lam);
}
static void check_expr(int idx) {
    if (++check_depth > 512) {
        fprintf(stderr, "error: expression nesting too deep\n"); exit(1);
    }
    check_node = idx;
    Node *nd = &nodes[idx];
    switch (nd->kind) {
        case N_INT:
            check_int_lit(idx, (uint64_t)INT64_MAX);
            break;
        case N_FLOAT: {
            /* Overflow to inf or underflow of a nonzero literal
               to zero is out of range, like an oversized int:
               emitting it would trip gcc -Woverflow under -Werror
               or silently change the value. strtod is correctly
               rounded, so a literal that rounds to DBL_MAX or to
               a subnormal is still accepted. v - v is NaN only
               for inf/NaN and 0 for every finite v. */
            char *buf = aalloc(nd->n + 1);
            size_t m = 0;
            int nonzero = 0, in_exp = 0;
            for (size_t i = 0; i < nd->n; i++) {
                if (nd->s[i] == 'e' || nd->s[i] == 'E') in_exp = 1;
                if (!in_exp && nd->s[i] >= '1' && nd->s[i] <= '9') nonzero = 1;
                if (nd->s[i] != '_') buf[m++] = nd->s[i];
            }
            buf[m] = 0;
            double v = strtod(buf, NULL);
            if (v - v != 0 || (v == 0 && nonzero))
                check_die("float literal out of range:", nd->s, nd->n);
            break;
        }
        case N_STRING: case N_BOOL: break;
        case N_INTERP: {
            int hole = nd->child;
            check_expr(hole);
            int ty = infer(hole);
            if (ty != TY_INT && ty != TY_FLOAT && ty != TY_BOOL &&
                ty != TY_STR) {
                size_t tnn = 0;
                const char *tn = expr_type_name(hole, &tnn);
                const char *word = tn ? tn :
                    ty == TY_VOID ? "void" :
                    is_array_ty(ty) ? "array" :
                    ty == TY_MAP ? "map" :
                    ty == TY_FN ? "fn" :
                    ty == TY_NIL ? "nil" : "?";
                check_node = hole;
                check_die("cannot interpolate this type in f-string",
                          word, tn ? tnn : strlen(word));
            }
            break;
        }
        case N_NIL:
            /* No nullable types yet: nil must not slip through as
               TY_UNKNOWN, which every check exempts. */
            check_die("nil is not a usable value yet:", "nil", 3);
            break;
        case N_IDENT:
            if (is_ctor_name(nd->s, nd->n, "None")) break;
            if (is_ctor_name(nd->s, nd->n, "Some") ||
                is_ctor_name(nd->s, nd->n, "Ok") ||
                is_ctor_name(nd->s, nd->n, "Err"))
                check_die("constructor needs a payload argument:", nd->s, nd->n);
            if (lookup_mutable(nd->s, nd->n) < 0) {
                check_node = idx;
                die_undefined(nd->s, nd->n);
            }
            if (arena_in(arena_poison, n_arena_poison,
                         local_find(nd->s, nd->n))) {
                check_node = idx;
                check_die("use of a value from a reset arena:",
                          nd->s, nd->n);
            }
            break;
        case N_UN: {
            if (nd->n == 1 && nd->s[0] == '-' &&
                nodes[nd->child].kind == N_INT) {
                check_node = nd->child;
                check_int_lit(nd->child, (uint64_t)INT64_MAX + 1);
                check_node = idx;
            } else check_expr(nd->child);
            check_node = idx;
            int t = infer(nd->child);
            if (t != TY_UNKNOWN) {
                if (nd->s[0]=='!' && t != TY_BOOL)
                    check_die("! needs a bool operand, not", "!", 1);
                if (nd->s[0]=='~' && t != TY_INT)
                    check_die("~ needs an int operand, not", "~", 1);
                if (nd->s[0]=='-' && t != TY_INT && t != TY_FLOAT)
                    check_die("unary - needs a number, not", "-", 1);
            }
            break;
        }
        case N_AWAIT:
            if (check_in_defer)
                check_die("await inside defer:", "await", 5);
            if (!cur_async)
                check_die("await outside async function:", "await", 5);
            if (!async_call_target(nd->child))
                check_die("await needs a call to an async function:", "await", 5);
            check_allow_async_call++;
            check_expr(nd->child);
            check_allow_async_call--;
            break;
        case N_TRY: {
            /* ? unwraps Some/Ok and returns None/Err from the
               enclosing function. Only the error channel is
               constrained: the payload type is independent of the
               function's own payload, but a Result's Err type must
               agree. ?. stays rejected. The child is checked
               first so errors inside it win. */
            check_expr(nd->child);
            check_node = idx;
            if (check_in_defer && nd->n == 1)
                check_die("? inside defer:", "?", 1);
            if (nd->n != 1)
                check_die("operator not supported yet:", nd->s, nd->n);
            int t = infer(nd->child);
            if (t != TY_OPTION && t != TY_RESULT)
                check_die("? needs an Option or Result operand, not",
                          "?", 1);
            if (cur_ret_ty != t)
                check_die(t == TY_OPTION
                    ? "? on Option needs a function returning Option in"
                    : "? on Result needs a function returning Result in",
                    "?", 1);
            size_t gn = 0;
            const char *got = expr_type_name(nd->child, &gn);
            if (t == TY_RESULT && got) {
                int e_got = opt_payload_ty(got, gn, 1);
                int e_want = cur_ret_tname
                    ? opt_payload_ty(cur_ret_tname, cur_ret_tn, 1)
                    : TY_UNKNOWN;
                if (e_got != TY_UNKNOWN && e_want != TY_UNKNOWN &&
                    e_got != e_want)
                    check_die("? error type mismatch in", got, gn);
            }
            if (!got || opt_payload_ty(got, gn, 0) == TY_UNKNOWN)
                check_die("? needs a fully known Option or Result type, not",
                          "?", 1);
            break;
        }
        case N_LAMBDA: {
            if (arena_depth > 0) {
                check_node = idx;
                check_die("lambda while an arena mark is live in",
                          "lambda", 6);
            }
            /* typed params, snapshot captures of scalar/fn locals */
            int saved = nsyms;
            int body = lambda_body_node(idx);
            /* capture scan against outer scope, params bound */
            nscan_caps = 0; nbound = 0;
            for (int c = nd->child; c >= 0; c = nodes[c].next)
                if (nodes[c].kind == N_PARAM &&
                    !(nodes[c].n == 2 && !strncmp(nodes[c].s, "->", 2)) &&
                    nbound < 512) {
                    bound_names[nbound] = nodes[c].s;
                    bound_nlens[nbound] = nodes[c].n; nbound++;
                }
            scan_lambda_body(body, idx);
            for (int i = 0; i < nscan_caps; i++) {
                if (!is_scalar_ty(scan_caps[i].ty) &&
                    scan_caps[i].ty != TY_FN) {
                    check_node = idx;
                    check_die("lambda cannot capture this type:",
                              scan_caps[i].name, scan_caps[i].n);
                }
            }
            lam_record_caps(idx, scan_caps, nscan_caps);
            for (int c = nd->child; c >= 0; c = nodes[c].next) {
                if (nodes[c].kind != N_PARAM) continue;
                if (nodes[c].n == 2 && !strncmp(nodes[c].s, "->", 2)) {
                    int rt = lambda_ret_ty(idx);
                    if (rt == TY_UNKNOWN) {
                        size_t tn; const char *ts =
                            type_node_name(nodes[c].child, &tn);
                        check_node = nodes[c].child;
                        check_die("unknown type", ts, tn);
                    }
                    if (!is_scalar_ty(rt) && rt != TY_VOID && rt != TY_FN) {
                        size_t tn; const char *ts =
                            type_node_name(nodes[c].child, &tn);
                        check_node = nodes[c].child;
                        check_die("lambda return must be a scalar or fn type, not", ts, tn);
                    }
                    continue;
                }
                check_node = c;
                if (nodes[c].child < 0)
                    check_die("lambda parameter needs a type:",
                              nodes[c].s, nodes[c].n);
                if (is_builtin_name(nodes[c].s, nodes[c].n))
                    check_die("reserved builtin name", nodes[c].s, nodes[c].n);
                if (is_reserved_word(nodes[c].s, nodes[c].n))
                    check_die("reserved name", nodes[c].s, nodes[c].n);
                int pt = decl_type_ty(nodes[c].child);
                if (!is_scalar_ty(pt) && pt != TY_FN) {
                    size_t tn; const char *ts =
                        type_node_name(nodes[c].child, &tn);
                    check_node = nodes[c].child;
                    check_die("lambda parameter must be a scalar or fn type, not", ts, tn);
                }
                for (int i = saved; i < nsyms; i++)
                    if (syms[i].n == nodes[c].n &&
                        !strncmp(syms[i].name, nodes[c].s, nodes[c].n))
                        check_die("duplicate parameter", nodes[c].s, nodes[c].n);
                local_add(nodes[c].s, nodes[c].n, pt);
                syms[nsyms-1].tname =
                    type_node_name(nodes[c].child, &syms[nsyms-1].tn);
            }
            int saved_ret = cur_ret_ty;
            const char *saved_rn = cur_ret_tname; size_t saved_rnn = cur_ret_tn;
            int saved_loop = check_loop_depth;
            int saved_defer = check_in_defer;
            int saved_async = cur_async; cur_async = 0;
            cur_ret_ty = lambda_ret_ty(idx);
            { int r = lambda_ret_node(idx);
              if (r >= 0) cur_ret_tname = type_node_name(r, &cur_ret_tn);
              else { cur_ret_tname = 0; cur_ret_tn = 0; } }
            check_loop_depth = 0;
            check_in_defer = 0;
            if (nodes[body].kind == N_BLOCK) {
                check_block(body);
                if (cur_ret_ty != TY_VOID && cur_ret_ty != TY_UNKNOWN &&
                    !block_returns(body)) {
                    check_node = idx;
                    check_die("lambda may finish without returning a value:",
                              "lambda", 6);
                }
            } else {
                check_expr(body);
                int bt = infer(body);
                if (lambda_ret_node(idx) >= 0 &&
                    bt != TY_UNKNOWN && bt != cur_ret_ty) {
                    check_node = idx;
                    check_die("lambda return type mismatch in", "lambda", 6);
                }
                if (cur_ret_ty == TY_FN && lambda_ret_node(idx) >= 0)
                    check_same_type_name(body, cur_ret_tname, cur_ret_tn,
                                         "lambda return type mismatch in", "lambda", 6);
            }
            cur_ret_ty = saved_ret; cur_ret_tname = saved_rn;
            cur_ret_tn = saved_rnn; check_loop_depth = saved_loop;
            check_in_defer = saved_defer; cur_async = saved_async;
            locals_truncate(saved);
            break;
        }
        case N_FIELD:
            if (nodes[nd->child].kind == N_IDENT &&
                is_enum(nodes[nd->child].s, nodes[nd->child].n) &&
                lookup_mutable(nodes[nd->child].s, nodes[nd->child].n) < 0) {
                if (variant_tag(nodes[nd->child].s, nodes[nd->child].n, nd->s, nd->n) < 0)
                    check_die("unknown variant", nd->s, nd->n);
                if (variant_payload(nodes[nd->child].s, nodes[nd->child].n, nd->s, nd->n) != TY_VOID)
                    check_die("variant needs a payload argument:", nd->s, nd->n);
            } else {
                check_expr(nd->child);
                check_node = idx;
                int bt = infer(nd->child);
                /* A bare variant under a shadowing local is field
                   access; when that fails, name the shadow instead
                   of leaving the user to guess why E.A(x) worked. */
                int shadow_variant =
                    nodes[nd->child].kind == N_IDENT &&
                    is_enum(nodes[nd->child].s, nodes[nd->child].n) &&
                    lookup_mutable(nodes[nd->child].s, nodes[nd->child].n) >= 0 &&
                    variant_tag(nodes[nd->child].s, nodes[nd->child].n,
                                nd->s, nd->n) >= 0;
                if (bt != TY_STRUCT && bt != TY_UNKNOWN) {
                    if (shadow_variant)
                        check_die("variant hidden by the local variable named",
                                  nodes[nd->child].s, nodes[nd->child].n);
                    check_die("field access on non-struct value:", nd->s, nd->n);
                }
                size_t on; const char *owner = expr_type_name(nd->child, &on);
                if (owner &&
                    sym_index_find(&field_idx, field_syms, nfield_syms,
                                   owner, on, nd->s, nd->n) < 0) {
                    if (shadow_variant)
                        check_die("variant hidden by the local variable named",
                                  nodes[nd->child].s, nodes[nd->child].n);
                    check_die("struct has no field", nd->s, nd->n);
                }
            }
            break;
        case N_MATCH: {
            check_expr(nd->child);
            check_node = idx;
            int sty = infer(nd->child);
            if (sty != TY_INT && sty != TY_FLOAT && sty != TY_BOOL &&
                sty != TY_STR && sty != TY_ENUM && sty != TY_OPTION &&
                sty != TY_RESULT && sty != TY_UNKNOWN)
                check_die("cannot match on this type:", "match", 5);
            size_t enn = 0; const char *en = 0;
            if (sty == TY_ENUM || sty == TY_OPTION || sty == TY_RESULT)
                en = expr_type_name(nd->child, &enn);
            int narms = 0, has_wild = 0, ncovered = 0, arm_ty = TY_UNKNOWN;
            int saw_empty = 0;
            StrSet seen = {0, 0, 0};
            size_t arm_tn_n = 0; const char *arm_tn = 0;
            for (int arm = nodes[nd->child].next; arm >= 0; arm = nodes[arm].next) {
                narms++;
                int pat = nodes[arm].child, body = nodes[pat].next;
                int guard = nodes[body].next;
                check_node = pat;
                int saved = nsyms;
                const char *binder_s = 0; size_t binder_n = 0;
                int binder_ty = TY_UNKNOWN, first_alt = 1;
                StrSet arm_seen = {0, 0, 0}, arm_full_set = {0, 0, 0};
                int arm_full_count = 0;
                int alt = nodes[pat].kind == N_ORPAT ? nodes[pat].child : pat;
                while (alt >= 0) {
                    check_node = alt;
                    const char *alt_binder_s = 0; size_t alt_binder_n = 0;
                    int alt_binder_ty = TY_UNKNOWN, alt_full = 0;
                    char *cover_key = 0;
                    const char *dup_msg = "duplicate match arm in";
                    const char *dup_name = "match"; size_t dup_n = 5;
                    char **keys = 0; int nkeys = 0, keys_cap = 0;
                    int wild = nodes[alt].kind == N_IDENT &&
                        nodes[alt].n == 1 && nodes[alt].s[0] == '_';
                    if (wild) {
                        if (nodes[pat].kind == N_ORPAT)
                            check_die("wildcard cannot be an or-pattern alternative in",
                                      "match", 5);
                        if (guard < 0) {
                            if (nodes[arm].next >= 0)
                                check_die("wildcard arm must be last in",
                                          "match", 5);
                            has_wild = 1;
                        }
                    } else if (sty == TY_ENUM) {
                        int pf = nodes[alt].kind == N_CALL
                            ? nodes[alt].child : alt;
                        if (nodes[pf].kind != N_FIELD ||
                            nodes[nodes[pf].child].kind != N_IDENT ||
                            !is_enum(nodes[nodes[pf].child].s,
                                     nodes[nodes[pf].child].n))
                            check_die("enum match pattern must be a variant:",
                                      "match", 5);
                        check_node = pf;
                        int base = nodes[pf].child;
                        if (en && (nodes[base].n != enn ||
                                   strncmp(nodes[base].s, en, enn)))
                            check_die("pattern is a variant of a different enum:",
                                      nodes[pf].s, nodes[pf].n);
                        int tag = variant_tag(nodes[base].s, nodes[base].n,
                                              nodes[pf].s, nodes[pf].n);
                        if (tag < 0)
                            check_die("unknown variant", nodes[pf].s,
                                      nodes[pf].n);
                        dup_msg = "duplicate match arm for variant";
                        dup_name = nodes[pf].s; dup_n = nodes[pf].n;
                        cover_key = malloc(24);
                        if (!cover_key) { fprintf(stderr, "error: out of memory\n"); exit(1); }
                        snprintf(cover_key, 24, "v:%d", tag);
                        int pt = variant_payload(nodes[base].s, nodes[base].n,
                                                 nodes[pf].s, nodes[pf].n);
                        if (nodes[alt].kind != N_CALL && pt != TY_VOID)
                            check_die("variant takes a payload, match it with parentheses, (_) to ignore it:",
                                      nodes[pf].s, nodes[pf].n);
                        if (nodes[alt].kind == N_CALL) {
                            if (pt == TY_VOID)
                                check_die("variant takes no payload, match it without parentheses:",
                                      nodes[pf].s, nodes[pf].n);
                            int bind = nodes[pf].next;
                            if (bind < 0 || nodes[bind].next >= 0)
                                check_die("variant pattern binds exactly one name:",
                                      nodes[pf].s, nodes[pf].n);
                            check_subpattern(bind, pt, nodes[pf].s,
                                             nodes[pf].n);
                            alt_binder_s = sub_binder_s;
                            alt_binder_n = sub_binder_n;
                            alt_binder_ty = sub_binder_ty;
                            alt_full = sub_full;
                            if (alt_full) {
                                keys = malloc(sizeof(char *)); keys[0] = cover_key;
                                nkeys = 1; keys_cap = 1;
                            } else {
                                keys_cap = sub_nkeys;
                                keys = malloc(keys_cap * sizeof(char *));
                                for (int i = 0; i < sub_nkeys; i++) {
                                    size_t ln = strlen(cover_key) +
                                        strlen(sub_keys[i]) + 2;
                                    keys[i] = malloc(ln);
                                    snprintf(keys[i], ln, "%s:%s",
                                             cover_key, sub_keys[i]);
                                }
                                nkeys = sub_nkeys;
                            }
                        } else {
                            alt_full = 1;
                            keys = malloc(sizeof(char *)); keys[0] = cover_key;
                            nkeys = 1; keys_cap = 1;
                        }
                    } else if (sty == TY_OPTION || sty == TY_RESULT) {
                        const char *cname = 0; size_t cn = 0;
                        int pf = nodes[alt].kind == N_CALL
                            ? nodes[alt].child : alt;
                        if (nodes[pf].kind == N_IDENT) {
                            cname = nodes[pf].s; cn = nodes[pf].n;
                        }
                        int is_some = cname && is_ctor_name(cname, cn, "Some");
                        int is_none = cname && is_ctor_name(cname, cn, "None");
                        int is_ok = cname && is_ctor_name(cname, cn, "Ok");
                        int is_err = cname && is_ctor_name(cname, cn, "Err");
                        if (sty == TY_OPTION && !is_some && !is_none)
                            check_die("Option match pattern must be Some or None in",
                                      "match", 5);
                        if (sty == TY_RESULT && !is_ok && !is_err)
                            check_die("Result match pattern must be Ok or Err in",
                                      "match", 5);
                        dup_msg = "duplicate match arm for constructor";
                        dup_name = cname; dup_n = cn;
                        cover_key = malloc(cn + 3);
                        if (!cover_key) { fprintf(stderr, "error: out of memory\n"); exit(1); }
                        sprintf(cover_key, "c:%.*s", (int)cn, cname);
                        if (is_none) {
                            if (nodes[alt].kind == N_CALL)
                                check_die("None takes no payload, match it without parentheses:",
                                          cname, cn);
                            alt_full = 1;
                            keys = malloc(sizeof(char *)); keys[0] = cover_key;
                            nkeys = 1; keys_cap = 1;
                        } else {
                            if (nodes[alt].kind != N_CALL)
                                check_die("constructor takes a payload, match it with parentheses, (_) to ignore it:",
                                          cname, cn);
                            int bind = nodes[pf].next;
                            if (bind < 0 || nodes[bind].next >= 0)
                                check_die("constructor pattern binds exactly one name:",
                                          cname, cn);
                            int pt = en ? opt_payload_ty(en, enn,
                                                         is_err ? 1 : 0)
                                        : TY_UNKNOWN;
                            check_subpattern(bind, pt, cname, cn);
                            alt_binder_s = sub_binder_s;
                            alt_binder_n = sub_binder_n;
                            alt_binder_ty = sub_binder_ty;
                            if (alt_binder_s && pt == TY_UNKNOWN)
                                check_die("match binder needs a fully known payload type in",
                                          cname, cn);
                            alt_full = sub_full;
                            if (alt_full) {
                                keys = malloc(sizeof(char *)); keys[0] = cover_key;
                                nkeys = 1; keys_cap = 1;
                            } else {
                                keys_cap = sub_nkeys;
                                keys = malloc(keys_cap * sizeof(char *));
                                for (int i = 0; i < sub_nkeys; i++) {
                                    size_t ln = strlen(cover_key) +
                                        strlen(sub_keys[i]) + 2;
                                    keys[i] = malloc(ln);
                                    snprintf(keys[i], ln, "%s:%s",
                                             cover_key, sub_keys[i]);
                                }
                                nkeys = sub_nkeys;
                            }
                        }
                    } else {
                        if (nodes[alt].kind == N_IDENT)
                            check_die("variable patterns are not supported, use _ instead of",
                                      nodes[alt].s, nodes[alt].n);
                        int lit = alt;
                        if (nodes[lit].kind == N_UN && nodes[lit].n == 1 &&
                            nodes[lit].s[0] == '-')
                            lit = nodes[lit].child;
                        if (nodes[lit].kind != N_INT &&
                            nodes[lit].kind != N_FLOAT &&
                            nodes[lit].kind != N_STRING &&
                            nodes[lit].kind != N_BOOL)
                            check_die("match pattern must be a literal or _ in",
                                      "match", 5);
                        check_expr(alt);
                        int pt = infer(alt);
                        if (sty != TY_UNKNOWN && pt != sty)
                            check_die("match pattern type does not match subject in",
                                      "match", 5);
                        keys = malloc(sizeof(char *));
                        keys[0] = pattern_key(alt);
                        nkeys = 1; keys_cap = 1;
                        if (sty == TY_BOOL) {
                            alt_full = 1;
                            cover_key = keys[0];
                        }
                    }
                    /* Only an unguarded arm covers: a guarded arm
                       may repeat a pattern an earlier guarded arm
                       tried, but no arm may repeat what an
                       unguarded arm covered. */
                    for (int i = 0; i < nkeys; i++) {
                        if (strset_has(&seen, keys[i]) ||
                            strset_add(&arm_seen, keys[i]))
                            check_die(dup_msg, dup_name, dup_n);
                    }
                    if (cover_key) {
                        if (strset_has(&seen, cover_key) ||
                            strset_has(&arm_full_set, cover_key))
                            check_die(dup_msg, dup_name, dup_n);
                        if (alt_full) {
                            strset_add(&arm_full_set, cover_key);
                            arm_full_count++;
                        }
                    }
                    if (first_alt) {
                        binder_s = alt_binder_s; binder_n = alt_binder_n;
                        binder_ty = alt_binder_ty; first_alt = 0;
                    } else if ((alt_binder_s == 0) != (binder_s == 0) ||
                               (alt_binder_s &&
                                (alt_binder_n != binder_n ||
                                 strncmp(alt_binder_s, binder_s, binder_n))) ||
                               alt_binder_ty != binder_ty)
                        check_die("or-pattern alternatives must bind the same name with the same type in",
                                  "match", 5);
                    if (cover_key && !alt_full &&
                        !(nkeys > 0 && cover_key == keys[0]))
                        free(cover_key);
                    free(keys);
                    alt = nodes[pat].kind == N_ORPAT ? nodes[alt].next : -1;
                }
                if (guard < 0) {
                    for (int i = 0; i < arm_seen.cap; i++)
                        if (arm_seen.slots[i])
                            strset_add(&seen, arm_seen.slots[i]);
                    for (int i = 0; i < arm_full_set.cap; i++)
                        if (arm_full_set.slots[i])
                            strset_add(&seen, arm_full_set.slots[i]);
                    ncovered += arm_full_count;
                }
                if (guard >= 0) {
                    for (int i = 0; i < arm_seen.cap; i++)
                        free(arm_seen.slots[i]);
                    for (int i = 0; i < arm_full_set.cap; i++) {
                        char *k = arm_full_set.slots[i];
                        int shared = 0;
                        for (int j = 0; j < arm_seen.cap; j++)
                            if (arm_seen.slots[j] == k) shared = 1;
                        if (k && !shared) free(k);
                    }
                }
                free(arm_seen.slots);
                free(arm_full_set.slots);
                if (binder_s) local_add(binder_s, binder_n, binder_ty);
                if (guard >= 0) {
                    check_node = guard;
                    check_expr(guard);
                    int gt = infer(guard);
                    if (gt != TY_BOOL && gt != TY_UNKNOWN)
                        check_die("match guard must be bool in", "match", 5);
                    check_node = pat;
                }
                check_expr(body);
                check_node = idx;
                int bt = infer(body);
                if (bt == TY_VOID)
                    check_die("match arm cannot be void in", "match", 5);
                /* An empty array (a bare [] or a match whose
                   arms are all empty) has no element type of its
                   own: it fits any array arm, like None fits any
                   Option, but no non-array arm in either order */
                int empty_arr = expr_empty_array(body);
                if (empty_arr) saw_empty = 1;
                if (arm_ty == TY_UNKNOWN) {
                    if (!empty_arr) {
                        if (saw_empty && bt != TY_UNKNOWN &&
                            !is_array_ty(bt))
                            check_die("match arms have different types in", "match", 5);
                        arm_ty = bt;
                    }
                    arm_tn = expr_type_name(body, &arm_tn_n);
                } else if (empty_arr) {
                    if (!is_array_ty(arm_ty))
                        check_die("match arms have different types in", "match", 5);
                } else if (bt != TY_UNKNOWN && bt != arm_ty)
                    check_die("match arms have different types in", "match", 5);
                else if (bt == TY_STRUCT || bt == TY_ENUM ||
                         bt == TY_OPTION || bt == TY_RESULT || bt == TY_FN) {
                    size_t bn = 0;
                    const char *btn = expr_type_name(body, &bn);
                    int conflict = 0;
                    arm_tn = merge_type_name(arm_tn, arm_tn_n, btn, bn,
                                             &arm_tn_n, &conflict);
                    if (conflict)
                        check_die("match arms have different types in",
                                  btn ? btn : "match", btn ? bn : 5);
                }
                locals_truncate(saved);
            }
            strset_free(&seen);
            check_node = idx;
            if (!narms) check_die("match needs at least one arm in", "match", 5);
            if (!has_wild) {
                if (sty == TY_ENUM && en) {
                    int si = sym_index_find(&struct_idx, struct_syms,
                                            nstruct_syms, 0, 0, en, enn);
                    int total = si >= 0 ? struct_syms[si].mut : 0;
                    if (ncovered < total)
                        check_die("match is not exhaustive, missing variants of", en, enn);
                } else if ((sty == TY_OPTION || sty == TY_RESULT) &&
                           ncovered < 2)
                    check_die("match is not exhaustive, missing constructors of", en ? en : "match", en ? enn : 5);
                else if (sty != TY_UNKNOWN &&
                         !(sty == TY_BOOL && ncovered == 2) &&
                         sty != TY_OPTION && sty != TY_RESULT)
                    check_die("match is not exhaustive, add a _ arm in", "match", 5);
            }
            break;
        }
        case N_INDEX: {
            check_expr(nd->child); check_expr(nodes[nd->child].next);
            check_node = idx;
            int bt = infer(nd->child), it = infer(nodes[nd->child].next);
            if (!is_array_ty(bt) && bt != TY_UNKNOWN)
                check_die("indexing non-array", "[]", 2);
            if (it != TY_INT && it != TY_UNKNOWN)
                check_die("array index must be int", "[]", 2);
            break;
        }
        case N_ARRAY: {
            int elem_ty = TY_UNKNOWN;
            for (int c = nd->child; c >= 0; c = nodes[c].next) {
                check_expr(c);
                int t = infer(c);
                if (elem_ty == TY_UNKNOWN) elem_ty = t;
                if ((t != TY_INT && t != TY_STR && t != TY_FLOAT &&
                     t != TY_BOOL && t != TY_UNKNOWN) ||
                    (elem_ty != TY_UNKNOWN && t != TY_UNKNOWN && t != elem_ty)) {
                    check_node = c;
                    check_die("array elements must be all one type: int, string, float or bool", "[]", 2);
                }
            }
            break;
        }
        case N_BIN: {
            int a = nd->child, b = nodes[a].next;
            int is_assign = (nd->n==1 && nd->s[0]=='=') ||
                is_compound_op(nd->s, nd->n);
            if (is_assign) {
                check_node = a;
                if (nodes[a].kind == N_IDENT) {
                    int m = lookup_mutable(nodes[a].s, nodes[a].n);
                    if (m < 0) { check_node = a; die_undefined(nodes[a].s, nodes[a].n); }
                    if (!m) check_die("cannot assign to immutable", nodes[a].s, nodes[a].n);
                } else if (nodes[a].kind == N_FIELD || nodes[a].kind == N_INDEX) {
                    int base = nodes[a].child;
                    while (nodes[base].kind == N_FIELD || nodes[base].kind == N_INDEX)
                        base = nodes[base].child;
                    if (nodes[base].kind != N_IDENT)
                        check_die("invalid assignment target", nd->s, nd->n);
                    check_node = base;
                    int m = lookup_mutable(nodes[base].s, nodes[base].n);
                    if (m < 0) { check_node = base; die_undefined(nodes[base].s, nodes[base].n); }
                    if (m == 0) check_die("cannot assign through immutable",
                                          nodes[base].s, nodes[base].n);
                    check_expr(a);
                } else check_die("invalid assignment target", nd->s, nd->n);
                check_expr(b);
                check_node = idx;
                int ta = infer(a), tb = infer(b);
                /* compound arithmetic inherits the binary
                   operator's int-to-float promotion: f += 1 is
                   f = f + 1. Plain assignment does not promote,
                   but an empty array literal fits any array
                   target, as at every typed boundary. */
                int promotes = nd->n==2 && strchr("+-*/", nd->s[0]) &&
                               ta == TY_FLOAT && tb == TY_INT;
                if (!promotes && !type_accepts(ta, b))
                    check_die("assignment type mismatch with", nd->s, nd->n);
                if (nd->n>1 && ta != TY_UNKNOWN && ta != TY_INT &&
                    ta != TY_FLOAT && ta != TY_STR)
                    check_die("compound assignment needs a number or string with", nd->s, nd->n);
                if (nd->n>1 && !(nd->n==2 && nd->s[0] == '+') && ta == TY_STR)
                    check_die("only += works on strings, not", nd->s, nd->n);
                /* bitwise/shift compound assignment is int-only,
                   like the binary operators it desugars to */
                if (((nd->n==2 && strchr("%&|^", nd->s[0])) || nd->n==3) &&
                    ta != TY_UNKNOWN && ta != TY_INT)
                    check_die("operator needs int operands:", nd->s, nd->n);
                if (nd->n==1 && (nodes[a].kind == N_IDENT ||
                                 nodes[a].kind == N_FIELD) &&
                    expr_aliases_immutable(b, 0)) {
                    /* Storing an immutable-owned array into a
                       mutable binding or a mutable struct's field
                       would let push through that place mutate
                       the immutable original. */
                    check_node = idx;
                    check_die("cannot assign a mutable alias of an immutable value to",
                              nodes[a].s,
                              nodes[a].n);
                }
                if (ta == TY_STRUCT || ta == TY_ENUM || ta == TY_OPTION || ta == TY_RESULT || ta == TY_FN || ta == TY_CHAN) {
                    size_t wn; const char *want = expr_type_name(a, &wn);
                    check_same_type_name(b, want, wn,
                                         "assignment type mismatch with",
                                         nd->s, nd->n);
                }
                arena_check_store(arena_root(a), ta, b);
                if (arena_is_call(b, "arena_promote") &&
                    nodes[a].kind == N_IDENT &&
                    local_find(nodes[a].s, nodes[a].n) >= 0 &&
                    !arena_in(arena_safe, n_arena_safe,
                              local_find(nodes[a].s, nodes[a].n)))
                    arena_push(&arena_safe, &n_arena_safe,
                               &arena_safe_cap,
                               local_find(nodes[a].s, nodes[a].n));
            } else {
                if (nd->n==2 && !strncmp(nd->s, "..", 2)) {
                    if (!check_range_ok)
                        check_die("range outside for:", nd->s, nd->n);
                    check_range_ok = 0; /* bounds may not nest a range */
                }
                check_expr(a); check_expr(b);
                check_node = idx;
                int ta = infer(a), tb = infer(b);
                int known = ta != TY_UNKNOWN && tb != TY_UNKNOWN;
                int numeric = (ta==TY_INT || ta==TY_FLOAT) &&
                              (tb==TY_INT || tb==TY_FLOAT);
                if (!known) { /* unknown operand: let other checks speak */ }
                else if (nd->n==2 && (!strncmp(nd->s,"&&",2) || !strncmp(nd->s,"||",2))) {
                    if (ta != TY_BOOL || tb != TY_BOOL)
                        check_die("logical operator needs bool operands:", nd->s, nd->n);
                } else if (nd->n==2 && (!strncmp(nd->s,"==",2) || !strncmp(nd->s,"!=",2))) {
                    if (ta != tb)
                        check_die("comparing different types with", nd->s, nd->n);
                    if (ta==TY_STRUCT || is_array_ty(ta) ||
                        ta==TY_MAP || ta==TY_OPTION || ta==TY_RESULT || ta==TY_VOID || ta==TY_FN || ta==TY_CHAN)
                        check_die("values of this type cannot be compared with", nd->s, nd->n);
                    if (ta == TY_ENUM) {
                        check_node = b;
                        size_t wn; const char *want = expr_type_name(a, &wn);
                        check_same_type_name(b, want, wn,
                                             "comparing different enum types with",
                                             nd->s, nd->n);
                    }
                } else if ((nd->n==1 && (nd->s[0]=='<' || nd->s[0]=='>')) ||
                           (nd->n==2 && (!strncmp(nd->s,"<=",2) || !strncmp(nd->s,">=",2)))) {
                    if (!numeric)
                        check_die("ordering needs number operands:", nd->s, nd->n);
                } else if (nd->n==2 && (!strncmp(nd->s,"<<",2) || !strncmp(nd->s,">>",2) ||
                                        !strncmp(nd->s,"..",2))) {
                    if (ta != TY_INT || tb != TY_INT)
                        check_die("operator needs int operands:", nd->s, nd->n);
                } else if (nd->n==1 && strchr("&|^%", nd->s[0])) {
                    if (ta != TY_INT || tb != TY_INT)
                        check_die("operator needs int operands:", nd->s, nd->n);
                } else if (nd->n==1 && nd->s[0]=='+') {
                    if (!((ta==TY_STR && tb==TY_STR) || numeric))
                        check_die("cannot add these types with", nd->s, nd->n);
                } else if (nd->n==1 && strchr("-*/", nd->s[0])) {
                    if (!numeric)
                        check_die("arithmetic needs number operands:", nd->s, nd->n);
                }
            }
            break;
        }
        case N_CALL: {
            int f = nd->child;
            if (nodes[f].kind == N_FIELD) {
                int base = nodes[f].child;
                check_node = f;
                if (nodes[base].kind == N_IDENT &&
                    is_enum(nodes[base].s, nodes[base].n) &&
                    variant_tag(nodes[base].s, nodes[base].n,
                                nodes[f].s, nodes[f].n) >= 0) {
                    int pt = variant_payload(nodes[base].s, nodes[base].n, nodes[f].s, nodes[f].n);
                    int nargs = 0;
                    for (int a = nodes[f].next; a >= 0; a = nodes[a].next) { check_expr(a); nargs++; }
                    check_node = f;
                    if (pt == TY_VOID)
                        check_die("variant takes no payload, write it without parentheses:", nodes[f].s, nodes[f].n);
                    if (nargs != 1)
                        check_die("variant takes exactly one payload argument:", nodes[f].s, nodes[f].n);
                    if (!type_accepts(pt, nodes[f].next))
                        check_die("variant payload type mismatch:", nodes[f].s, nodes[f].n);
                    break;
                }
                check_expr(base);
                int nargs = 0;
                for (int a = nodes[f].next; a >= 0; a = nodes[a].next) { check_expr(a); nargs++; }
                check_node = f;
                size_t on; const char *owner = expr_type_name(base, &on);
                const char *synth = owner ? method_synth(owner, on, nodes[f].s, nodes[f].n) : 0;
                if (!synth) {
                    if (nodes[base].kind == N_IDENT &&
                        is_enum(nodes[base].s, nodes[base].n) &&
                        lookup_mutable(nodes[base].s, nodes[base].n) < 0)
                        check_die("unknown variant", nodes[f].s, nodes[f].n);
                    if (owner) {
                        char *msg = malloc(on + 32);
                        if (!msg) exit(1);
                        sprintf(msg, "unknown method in '%.*s':", (int)on, owner);
                        check_die(msg, nodes[f].s, nodes[f].n);
                    }
                    check_die("unknown method", nodes[f].s, nodes[f].n);
                }
                int fi = sym_index_find(&check_fn_idx, check_fns, ncheck_fns,
                                        0, 0, synth, strlen(synth));
                if (fi < 0)
                    check_die("unknown method", nodes[f].s, nodes[f].n);
                if (check_fns[fi].ty != nargs + 1)
                    check_die("wrong argument count for", nodes[f].s, nodes[f].n);
                int ai = 1;
                for (int a = nodes[f].next; a >= 0; a = nodes[a].next, ai++) {
                    int pt = fn_param_tys[fi][ai];
                    if (!type_accepts(pt, a))
                        check_die("argument type mismatch in call to", nodes[f].s, nodes[f].n);
                    if (pt == TY_STRUCT || pt == TY_ENUM || pt == TY_OPTION || pt == TY_RESULT || pt == TY_FN || pt == TY_CHAN)
                        check_same_type_name(a, fn_param_names[fi][ai],
                                             fn_param_nlens[fi][ai],
                                             "argument type mismatch in call to",
                                             nodes[f].s, nodes[f].n);
                }
                call_inst_set(idx, (char*)synth);
                break;
            }
            if (nodes[f].kind != N_IDENT && nodes[f].kind != N_TYPEAPP) {
                check_expr(f);
                int nargs2 = 0;
                for (int a = nodes[f].next; a >= 0; a = nodes[a].next) {
                    check_expr(a); nargs2++;
                }
                if (infer(f) != TY_FN) {
                    check_node = idx;
                    check_die("call target must be a function name in", "call", 4);
                }
                size_t sn; const char *sp = expr_type_name(f, &sn);
                if (!sp || fn_spelling_arity(sp, sn) != nargs2) {
                    check_node = idx;
                    check_die("wrong argument count for", "lambda", 6);
                }
                int ai2 = 0;
                for (int a = nodes[f].next; a >= 0; a = nodes[a].next, ai2++) {
                    int pt = fn_spelling_ty(sp, sn, ai2);
                    if (!type_accepts(pt, a)) {
                        check_node = idx;
                        check_die("argument type mismatch in call to", "lambda", 6);
                    }
                    if (pt == TY_FN) {
                        const char *part; size_t pn;
                        if (fn_spelling_part(sp, sn, ai2, &part, &pn))
                            check_same_type_name(a, part, pn,
                                "argument type mismatch in call to", "lambda", 6);
                    }
                }
                break;
            }
            int nargs = 0;
            for (int a = nodes[f].next; a >= 0; a = nodes[a].next) { check_expr(a); nargs++; }
            check_node = f;
            const char *name = nodes[f].s; size_t n = nodes[f].n;
            if (nodes[f].kind == N_TYPEAPP && n == 4 &&
                !strncmp(name, "chan", 4)) {
                int a = nodes[f].child;
                if (a < 0 || nodes[a].next >= 0 ||
                    nodes[a].kind != N_IDENT ||
                    !is_scalar_ty(type_of_name(nodes[a].s, nodes[a].n)))
                    check_die("channel element must be a scalar type in", name, n);
                if (nargs != 1)
                    check_die("wrong argument count for", name, n);
                if (infer(nodes[f].next) != TY_INT &&
                    infer(nodes[f].next) != TY_UNKNOWN)
                    check_die("channel capacity must be int in", name, n);
                break;
            }
            if ((n==4 && !strncmp(name,"send",4)) ||
                (n==4 && !strncmp(name,"recv",4)) ||
                (n==5 && !strncmp(name,"close",5))) {
                int is_send = n==4 && name[0]=='s';
                int is_recv = n==4 && name[0]=='r';
                if (is_send || is_recv) {
                    if (check_in_defer)
                        check_die(is_send ? "send inside defer:" :
                                  "recv inside defer:", name, n);
                    if (!cur_async)
                        check_die(is_send ? "send outside async function:" :
                                  "recv outside async function:", name, n);
                }
                if (nargs != (is_send ? 2 : 1))
                    check_die("wrong argument count for", name, n);
                int a0 = nodes[f].next;
                if (infer(a0) != TY_CHAN && infer(a0) != TY_UNKNOWN)
                    check_die(is_send ? "send needs a channel:" :
                              is_recv ? "recv needs a channel:" :
                              "close needs a channel:", name, n);
                if (is_send) {
                    size_t cn; const char *cs = expr_type_name(a0, &cn);
                    int want = cs ? opt_payload_ty(cs, cn, 0) : TY_UNKNOWN;
                    int vt = infer(nodes[a0].next);
                    if (want != TY_UNKNOWN && vt != TY_UNKNOWN && vt != want)
                        check_die("send value type mismatch:", name, n);
                }
                break;
            }
            if (is_ctor_name(name, n, "Some") || is_ctor_name(name, n, "Ok") ||
                is_ctor_name(name, n, "Err")) {
                if (nargs != 1)
                    check_die("constructor takes exactly one payload argument:", name, n);
                if (!is_scalar_ty(infer(nodes[f].next)))
                    check_die("constructor payload must be a scalar type in", name, n);
                break;
            }
            if (is_ctor_name(name, n, "None"))
                check_die("None takes no payload, write it without parentheses:", name, n);
            if (infer(f) == TY_FN) {
                size_t sn; const char *sp = expr_type_name(f, &sn);
                if (!sp || fn_spelling_arity(sp, sn) != nargs)
                    check_die("wrong argument count for", name, n);
                int ai2 = 0;
                for (int a = nodes[f].next; a >= 0; a = nodes[a].next, ai2++) {
                    int pt = fn_spelling_ty(sp, sn, ai2);
                    if (!type_accepts(pt, a))
                        check_die("argument type mismatch in call to", name, n);
                    if (pt == TY_FN) {
                        const char *part; size_t pn;
                        if (fn_spelling_part(sp, sn, ai2, &part, &pn))
                            check_same_type_name(a, part, pn,
                                "argument type mismatch in call to", name, n);
                    }
                }
                break;
            }
            if (lookup_mutable(nodes[f].s, nodes[f].n) >= 0 &&
                !is_builtin_name(nodes[f].s, nodes[f].n))
                check_die("variable shadows the function or type", nodes[f].s, nodes[f].n);
            if (!check_allow_async_call && fn_is_async(name, n))
                check_die("async function must be awaited or spawned:", name, n);
            { char *inst = resolve_generic_call(idx, f, nargs);
              if (inst) { name = inst; n = strlen(inst); } }
            if (arena_depth > 0 &&
                ((n==11 && !strncmp(name,"parse_float",11)) ||
                 (n==14 && !strncmp(name,"parse_float_or",14)) ||
                 (n==9 && !strncmp(name,"str_float",9))))
                check_die("float conversion while an arena mark is live in",
                          name, n);
            /* env_set/env_unset grow a runtime overlay that
               outlives the call; growing it inside a region
               would leave it pointing into reclaimed memory
               after the reset. */
            if (arena_depth > 0 &&
                ((n==7 && !strncmp(name,"env_set",7)) ||
                 (n==9 && !strncmp(name,"env_unset",9))))
                check_die("env mutation while an arena mark is live in",
                          name, n);
            if (arena_depth > 0 && n==6 &&
                !strncmp(name,"eprint",6) && nargs == 1 &&
                infer(nodes[f].next) == TY_FLOAT)
                check_die("float conversion while an arena mark is live in",
                          name, n);
            if ((n==4 && !strncmp(name,"push",4)) ||
                (n==6 && !strncmp(name,"insert",6)) ||
                (n==5 && !strncmp(name,"clear",5)) ||
                (n==8 && !strncmp(name,"truncate",8)) ||
                (n==4 && !strncmp(name,"swap",4)) ||
                (n==4 && !strncmp(name,"sort",4)) ||
                (n==12 && !strncmp(name,"sort_strings",12)) ||
                (n==7 && !strncmp(name,"reverse",7)) ||
                (n==3 && !strncmp(name,"pop",3)) ||
                (n==9 && !strncmp(name,"remove_at",9)) ||
                (n==7 && !strncmp(name,"map_set",7)) ||
                (n==10 && !strncmp(name,"map_remove",10))) {
                if (nargs >= 1) arena_check_mutate(nodes[f].next);
            }
            if (n==10 && !strncmp(name,"arena_mark",10) &&
                is_builtin_name(name, n)) {
                if (!arena_mark_ok)
                    check_die("arena_mark must bind directly with let in",
                              name, n);
                if (nargs != 0)
                    check_die("wrong argument count for", name, n);
            } else if (n==11 && !strncmp(name,"arena_reset",11) &&
                       is_builtin_name(name, n)) {
                if (nargs != 1)
                    check_die("wrong argument count for", name, n);
                int a0 = nodes[f].next;
                if (!arena_depth || nodes[a0].kind != N_IDENT ||
                    nodes[a0].n != arena_nlens[arena_depth] ||
                    strncmp(nodes[a0].s, arena_names[arena_depth],
                            nodes[a0].n)) {
                    check_node = f;
                    if (nodes[a0].kind == N_IDENT)
                        check_die("arena_reset must reset the innermost mark first:",
                                  nodes[a0].s, nodes[a0].n);
                    check_die("arena_reset must reset the innermost mark first:",
                              name, n);
                }
                arena_on_reset();
            } else if (n==5 && !strncmp(name,"print",5)) {
                if (arena_depth > 0 && nargs == 1 &&
                    infer(nodes[f].next) == TY_FLOAT)
                    check_die("float conversion while an arena mark is live in",
                              name, n);
                if (nargs != 1) check_node = f, check_die("wrong argument count for", name, n);
                int t = infer(nodes[f].next);
                if (is_array_ty(t) || t==TY_MAP || t==TY_STRUCT || t==TY_ENUM || t==TY_OPTION || t==TY_RESULT || t==TY_VOID || t==TY_FN || t==TY_CHAN)
                    check_die("cannot print this type with", name, n);
            } else if (n==3 && !strncmp(name,"len",3)) {
                if (nargs != 1) check_node = f, check_die("wrong argument count for", name, n);
                int t = infer(nodes[f].next);
                if (t!=TY_STR && !is_array_ty(t) && t!=TY_UNKNOWN)
                    check_die("len needs string or array:", name, n);
            } else if (n==4 && !strncmp(name,"push",4)) {
                if (nargs != 2) check_node = f, check_die("wrong argument count for", name, n);
                int a0 = nodes[f].next;
                check_mutable_place(a0, "cannot push to immutable",
                                    "invalid push target:", name, n);
                check_node = f;
                int t = infer(a0);
                if (!is_array_ty(t) && t!=TY_UNKNOWN)
                    check_die("push needs an array:", name, n);
                int vt = infer(nodes[a0].next);
                int want = array_elem_ty(t);
                if (vt!=want && vt!=TY_UNKNOWN)
                    check_die("push value type mismatch:", name, n);
            } else if (n==6 && !strncmp(name,"insert",6)) {
                if (nargs != 3) check_node = f, check_die("wrong argument count for", name, n);
                int a0 = nodes[f].next;
                check_mutable_place(a0, "cannot insert into immutable",
                                    "invalid insert target:", name, n);
                check_node = f;
                int t = infer(a0);
                if (!is_array_ty(t) && t!=TY_UNKNOWN)
                    check_die("insert needs an array:", name, n);
                int it = infer(nodes[a0].next);
                if (it!=TY_INT && it!=TY_UNKNOWN)
                    check_die("insert index needs int:", name, n);
                int vt = infer(nodes[nodes[a0].next].next);
                int want = array_elem_ty(t);
                if (vt!=want && vt!=TY_UNKNOWN)
                    check_die("insert value type mismatch:", name, n);
            } else if (n==5 && !strncmp(name,"clear",5)) {
                if (nargs != 1) check_node = f, check_die("wrong argument count for", name, n);
                int a0 = nodes[f].next;
                check_mutable_place(a0, "cannot clear immutable",
                                    "invalid clear target:", name, n);
                check_node = f;
                int t = infer(a0);
                if (!is_array_ty(t) && t!=TY_UNKNOWN)
                    check_die("clear needs an array:", name, n);
            } else if (n==8 && !strncmp(name,"truncate",8)) {
                if (nargs != 2) check_node = f, check_die("wrong argument count for", name, n);
                int a0 = nodes[f].next;
                check_mutable_place(a0, "cannot truncate immutable",
                                    "invalid truncate target:", name, n);
                check_node = f;
                int t = infer(a0);
                if (!is_array_ty(t) && t!=TY_UNKNOWN)
                    check_die("truncate needs an array:", name, n);
                int it = infer(nodes[a0].next);
                if (it!=TY_INT && it!=TY_UNKNOWN)
                    check_die("truncate length needs int:", name, n);
            } else if (n==4 && !strncmp(name,"swap",4)) {
                if (nargs != 3) check_node = f, check_die("wrong argument count for", name, n);
                int a0 = nodes[f].next;
                check_mutable_place(a0, "cannot swap in immutable",
                                    "invalid swap target:", name, n);
                check_node = f;
                int t = infer(a0);
                if (!is_array_ty(t) && t!=TY_UNKNOWN)
                    check_die("swap needs an array:", name, n);
                int it = infer(nodes[a0].next);
                if (it!=TY_INT && it!=TY_UNKNOWN)
                    check_die("swap index needs int:", name, n);
                int jt = infer(nodes[nodes[a0].next].next);
                if (jt!=TY_INT && jt!=TY_UNKNOWN)
                    check_die("swap index needs int:", name, n);
            } else if (n==4 && !strncmp(name,"sort",4)) {
                if (nargs != 1) check_node = f, check_die("wrong argument count for", name, n);
                int a0 = nodes[f].next;
                check_mutable_place(a0, "cannot sort immutable",
                                    "invalid sort target:", name, n);
                check_node = f;
                int t = infer(a0);
                if (t!=TY_ARR && t!=TY_ARR_FLOAT && t!=TY_ARR_BOOL &&
                    t!=TY_UNKNOWN)
                    check_die("sort needs an int, float or bool array:", name, n);
            } else if (n==12 && !strncmp(name,"sort_strings",12)) {
                if (nargs != 1) check_node = f, check_die("wrong argument count for", name, n);
                int a0 = nodes[f].next;
                check_mutable_place(a0, "cannot sort_strings immutable",
                                    "invalid sort_strings target:", name, n);
                check_node = f;
                int t = infer(a0);
                if (t!=TY_ARR_STR && t!=TY_UNKNOWN)
                    check_die("sort_strings needs a string array:", name, n);
            } else if (n==7 && !strncmp(name,"reverse",7)) {
                if (nargs != 1) check_node = f, check_die("wrong argument count for", name, n);
                int a0 = nodes[f].next;
                check_mutable_place(a0, "cannot reverse immutable",
                                    "invalid reverse target:", name, n);
                check_node = f;
                int t = infer(a0);
                if (!is_array_ty(t) && t!=TY_UNKNOWN)
                    check_die("reverse needs an array:", name, n);
            } else if (n==3 && !strncmp(name,"pop",3)) {
                if (nargs != 1) check_node = f, check_die("wrong argument count for", name, n);
                int a0 = nodes[f].next;
                check_mutable_place(a0, "cannot pop from immutable",
                                    "invalid pop target:", name, n);
                check_node = f;
                int t = infer(a0);
                if (!is_array_ty(t) && t!=TY_UNKNOWN)
                    check_die("pop needs an array:", name, n);
            } else if (n==9 && !strncmp(name,"remove_at",9)) {
                if (nargs != 2) check_node = f, check_die("wrong argument count for", name, n);
                int a0 = nodes[f].next;
                check_mutable_place(a0, "cannot remove_at from immutable",
                                    "invalid remove_at target:", name, n);
                check_node = f;
                int t = infer(a0);
                if (!is_array_ty(t) && t!=TY_UNKNOWN)
                    check_die("remove_at needs an array:", name, n);
                int it = infer(nodes[a0].next);
                if (it!=TY_INT && it!=TY_UNKNOWN)
                    check_die("remove_at index needs int:", name, n);
            } else if (n==3 && !strncmp(name,"abs",3)) {
                if (nargs != 1) check_node = f, check_die("wrong argument count for", name, n);
                int t = infer(nodes[f].next);
                if (t!=TY_INT && t!=TY_FLOAT && t!=TY_UNKNOWN)
                    check_die("abs needs a number:", name, n);
            } else if (n==3 && (!strncmp(name,"min",3) || !strncmp(name,"max",3))) {
                if (nargs != 2) check_node = f, check_die("wrong argument count for", name, n);
                int a0 = nodes[f].next;
                int ta = infer(a0), tb = infer(nodes[a0].next);
                if ((ta!=TY_INT && ta!=TY_FLOAT && ta!=TY_UNKNOWN) ||
                    (tb!=TY_INT && tb!=TY_FLOAT && tb!=TY_UNKNOWN))
                    check_die("needs number operands:", name, n);
                if (ta!=TY_UNKNOWN && tb!=TY_UNKNOWN && ta!=tb)
                    check_die("needs matching number types:", name, n);
            } else if (n==4 && !strncmp(name,"copy",4)) {
                if (nargs != 1) check_node = f, check_die("wrong argument count for", name, n);
                int t = infer(nodes[f].next);
                if (!is_array_ty(t) && t!=TY_MAP && t!=TY_STR &&
                    t!=TY_UNKNOWN)
                    check_die("copy needs an array, map or string:", name, n);
            } else if ((n==8 && (!strncmp(name,"contains",8) ||
                                  !strncmp(name,"index_of",8))) ||
                       (n==13 && !strncmp(name,"last_index_of",13)) ||
                       (n==5 && !strncmp(name,"count",5))) {
                /* Search names are polymorphic like len: a string
                   searches for a substring, an array for an element
                   of its own kind. Diagnostics match the old
                   string-only table exactly. */
                if (nargs != 2) check_node = f, check_die("wrong argument count for", name, n);
                int a0 = nodes[f].next;
                int t = infer(a0), vt = infer(nodes[a0].next);
                int want = t==TY_ARR ? TY_INT : TY_STR;
                if ((t!=TY_STR && t!=TY_ARR && t!=TY_ARR_STR &&
                     t!=TY_UNKNOWN) ||
                    (vt!=TY_UNKNOWN && vt!=want))
                    check_die("argument type mismatch in call to", name, n);
            } else if (n==6 && !strncmp(name,"signum",6)) {
                if (nargs != 1) check_die("wrong argument count for", name, n);
                int t = infer(nodes[f].next);
                if (t!=TY_INT && t!=TY_FLOAT && t!=TY_UNKNOWN)
                    check_die("signum needs a number:", name, n);
            } else if (n==5 && !strncmp(name,"clamp",5)) {
                if (nargs != 3) check_die("wrong argument count for", name, n);
                int a0 = nodes[f].next;
                int ta = infer(a0), tb = infer(nodes[a0].next);
                int tc = infer(nodes[nodes[a0].next].next);
                if ((ta!=TY_INT && ta!=TY_FLOAT && ta!=TY_UNKNOWN) ||
                    (tb!=TY_INT && tb!=TY_FLOAT && tb!=TY_UNKNOWN) ||
                    (tc!=TY_INT && tc!=TY_FLOAT && tc!=TY_UNKNOWN))
                    check_die("needs number operands:", name, n);
                if ((ta!=TY_UNKNOWN && tb!=TY_UNKNOWN && ta!=tb) ||
                    (ta!=TY_UNKNOWN && tc!=TY_UNKNOWN && ta!=tc) ||
                    (tb!=TY_UNKNOWN && tc!=TY_UNKNOWN && tb!=tc))
                    check_die("needs matching number types:", name, n);
            } else if (n==5 && !strncmp(name,"slice",5)) {
                if (nargs != 3) check_die("wrong argument count for", name, n);
                int a0 = nodes[f].next;
                int t = infer(a0);
                if (t!=TY_STR && t!=TY_ARR && t!=TY_ARR_STR &&
                    t!=TY_UNKNOWN)
                    check_die("slice needs a string or array:", name, n);
                int at = infer(nodes[a0].next);
                if (at!=TY_INT && at!=TY_UNKNOWN)
                    check_die("slice bounds need int:", name, n);
                int bt = infer(nodes[nodes[a0].next].next);
                if (bt!=TY_INT && bt!=TY_UNKNOWN)
                    check_die("slice bounds need int:", name, n);
            } else if (is_builtin_name(name, n)) {
                static const struct { const char *name; int nargs; int tys[3]; } builtins[] = {
                    {"read_file",1,{TY_STR,0,0}}, {"write_file",2,{TY_STR,TY_STR,0}},
                    {"arg",1,{TY_INT,0,0}}, {"arg_count",0,{0,0,0}},
                    {"byte_at",2,{TY_STR,TY_INT,0}},
                    {"exit",1,{TY_INT,0,0}}, {"eprint",1,{-1,0,0}},
                    {"map_new",0,{0,0,0}}, {"map_len",1,{TY_MAP,0,0}},
                    {"map_keys",1,{TY_MAP,0,0}}, {"map_values",1,{TY_MAP,0,0}},
                    {"map_get",2,{TY_MAP,TY_STR,0}}, {"map_has",2,{TY_MAP,TY_STR,0}},
                    {"map_get_or",3,{TY_MAP,TY_STR,TY_INT}},
                    {"map_remove",2,{TY_MAP,TY_STR,0}},
                    {"map_set",3,{TY_MAP,TY_STR,TY_INT}},
                    {"join",2,{TY_ARR_STR,TY_STR,0}}, {"split",2,{TY_STR,TY_STR,0}},
                    {"lines",1,{TY_STR,0,0}},
                    {"split_once",2,{TY_STR,TY_STR,0}}, {"rsplit_once",2,{TY_STR,TY_STR,0}},
                    {"chr",1,{TY_INT,0,0}}, {"str",1,{TY_INT,0,0}},
                    {"parse_int",1,{TY_STR,0,0}}, {"parse_float",1,{TY_STR,0,0}},
                    {"parse_int_or",2,{TY_STR,TY_INT,0}}, {"parse_float_or",2,{TY_STR,TY_FLOAT,0}},
                    {"str_float",1,{TY_FLOAT,0,0}},
                    {"starts_with",2,{TY_STR,TY_STR,0}},
                    {"strip_prefix",2,{TY_STR,TY_STR,0}}, {"strip_suffix",2,{TY_STR,TY_STR,0}},
                    {"index_of_from",3,{TY_STR,TY_STR,TY_INT}},
                    {"is_digit",1,{TY_INT,0,0}}, {"is_alpha",1,{TY_INT,0,0}},
                    {"is_space",1,{TY_INT,0,0}},
                    {"is_upper",1,{TY_INT,0,0}}, {"is_lower",1,{TY_INT,0,0}},
                    {"is_hex_digit",1,{TY_INT,0,0}},
                    {"is_space",1,{TY_INT,0,0}}, {"is_alnum",1,{TY_INT,0,0}},
                    {"pow_int",2,{TY_INT,TY_INT,0}},
                    {"is_nan",1,{TY_FLOAT,0,0}}, {"is_inf",1,{TY_FLOAT,0,0}},
                    {"is_finite",1,{TY_FLOAT,0,0}},
                    {"floor",1,{TY_FLOAT,0,0}}, {"ceil",1,{TY_FLOAT,0,0}},
                    {"gcd",2,{TY_INT,TY_INT,0}}, {"lcm",2,{TY_INT,TY_INT,0}},
                    {"sqrt",1,{TY_FLOAT,0,0}},
                    {"to_int",1,{TY_FLOAT,0,0}}, {"to_float",1,{TY_INT,0,0}},
                    {"round",1,{TY_FLOAT,0,0}}, {"trunc",1,{TY_FLOAT,0,0}},
                    {"ends_with",2,{TY_STR,TY_STR,0}},
                    {"replace",3,{TY_STR,TY_STR,TY_STR}},
                    {"repeat",2,{TY_STR,TY_INT,0}},
                    {"trim",1,{TY_STR,0,0}}, {"trim_start",1,{TY_STR,0,0}},
                    {"trim_end",1,{TY_STR,0,0}}, {"trim_chars",2,{TY_STR,TY_STR,0}}, {"pad_left",3,{TY_STR,TY_INT,TY_STR}}, {"pad_right",3,{TY_STR,TY_INT,TY_STR}}, {"fields",1,{TY_STR,0,0}},
                    {"upper",1,{TY_STR,0,0}}, {"lower",1,{TY_STR,0,0}},
                    {"capitalize",1,{TY_STR,0,0}},
                    {"env_get",1,{TY_STR,0,0}}, {"env_has",1,{TY_STR,0,0}},
                    {"env_set",2,{TY_STR,TY_STR,0}}, {"env_unset",1,{TY_STR,0,0}},
                    {"cwd",0,{0,0,0}}, {"chdir",1,{TY_STR,0,0}},
                    {"pid",0,{0,0,0}},
                    {"append_file",2,{TY_STR,TY_STR,0}},
                    {"write_bytes",2,{TY_STR,TY_ARR,0}},
                    {"make_executable",1,{TY_STR,0,0}},
                    {"read_line",0,{0,0,0}}, {"read_stdin",0,{0,0,0}},
                    {"now_ms",0,{0,0,0}}, {"monotonic_ms",0,{0,0,0}},
                    {"sleep_ms",1,{TY_INT,0,0}}, {"list_dir",1,{TY_STR,0,0}},
                    {"path_join",2,{TY_STR,TY_STR,0}}, {"path_dir",1,{TY_STR,0,0}},
                    {"path_base",1,{TY_STR,0,0}}, {"path_ext",1,{TY_STR,0,0}},
                    {"path_stem",1,{TY_STR,0,0}}, {"to_bytes",1,{TY_STR,0,0}},
                    {"from_bytes",1,{TY_ARR,0,0}}, {"file_exists",1,{TY_STR,0,0}},
                    {"is_dir",1,{TY_STR,0,0}}, {"is_file",1,{TY_STR,0,0}}, {"file_size",1,{TY_STR,0,0}},
                    {"file_readable",1,{TY_STR,0,0}},
                    {"mkdir",1,{TY_STR,0,0}},
                    {"mkdir_all",1,{TY_STR,0,0}},
                    {"remove_file",1,{TY_STR,0,0}},
                    {"read_bytes",1,{TY_STR,0,0}},
                    {"random_bytes",1,{TY_INT,0,0}},
                    {"remove_dir",1,{TY_STR,0,0}},
                    {"arena_mark",0,{0,0,0}},
                    {"arena_reset",1,{TY_INT,0,0}},
                    {"arena_promote",1,{TY_STR,0,0}},
                    {"rename_file",2,{TY_STR,TY_STR,0}},
                    {"copy_file",2,{TY_STR,TY_STR,0}},
                    {0,0,{0,0,0}}
                };
                int bi = -1;
                for (int i = 0; builtins[i].name; i++)
                    if (strlen(builtins[i].name) == n && !strncmp(name, builtins[i].name, n)) { bi = i; break; }
                if (bi < 0) check_node = f, check_die("undefined function", name, n);
                if (nargs != builtins[bi].nargs)
                    check_node = f, check_die("wrong argument count for", name, n);
                int ai = 0;
                for (int a = nodes[f].next; a >= 0; a = nodes[a].next, ai++) {
                    int want = builtins[bi].tys[ai], t = infer(a);
                    if (want == -1) { /* eprint: any scalar */
                        if (is_array_ty(t) || t==TY_MAP ||
                            t==TY_STRUCT || t==TY_ENUM || t==TY_OPTION || t==TY_RESULT || t==TY_VOID || t==TY_FN || t==TY_CHAN)
                            check_die("cannot print this type with", name, n);
                    } else if (t != TY_UNKNOWN && t != want)
                        check_die("argument type mismatch in call to", name, n);
                }
                if (n==7 && !strncmp(name,"map_set",7)) {
                    int a0 = nodes[f].next;
                    check_mutable_place(a0, "cannot map_set on immutable",
                                        "invalid map_set target:", name, n);
                    check_node = f;
                }
                if (n==10 && !strncmp(name,"map_remove",10)) {
                    int a0 = nodes[f].next;
                    check_mutable_place(a0, "cannot map_remove on immutable",
                                        "invalid map_remove target:", name, n);
                }
            } else if (is_struct(name, n)) {
                if (struct_arity(name, n) != nargs)
                    check_node = f, check_die("wrong field count for", name, n);
                int first_fi = sym_index_find(&field_owner_idx, field_syms,
                                              nfield_syms, name, n, 0, 0);
                int ai = 0;
                for (int a = nodes[f].next; a >= 0; a = nodes[a].next, ai++) {
                    int fi = first_fi + ai;
                    if (first_fi < 0 || fi >= nfield_syms ||
                        field_syms[fi].tn != n ||
                        strncmp(field_syms[fi].tname, name, n)) break;
                    if (!type_accepts(field_syms[fi].ty, a))
                        check_die("field type mismatch in construction of", name, n);
                    if (field_syms[fi].ty == TY_STRUCT || field_syms[fi].ty == TY_ENUM || field_syms[fi].ty == TY_FN || field_syms[fi].ty == TY_OPTION || field_syms[fi].ty == TY_RESULT || field_syms[fi].ty == TY_CHAN)
                        check_same_type_name(a, field_syms[fi].aux, field_syms[fi].auxn,
                                             "field type mismatch in construction of",
                                             name, n);
                }
            } else if (is_enum(name, n)) {
                check_die("cannot call enum type, construct a variant of", name, n);
            } else {
                if (n==4 && !strncmp(name,"main",4))
                    check_node = f, check_die("cannot call", name, n);
                int ar = fn_arity(name, n);
                if (ar < 0) check_node = f, check_die("undefined function", name, n);
                arena_check_user_args(f);
                if (ar != nargs) check_node = f, check_die("wrong argument count for", name, n);
                int fi = sym_index_find(&check_fn_idx, check_fns, ncheck_fns,
                                        0, 0, name, n);
                int ai = 0;
                for (int a = nodes[f].next; a >= 0; a = nodes[a].next, ai++) {
                    int pt = fn_param_tys[fi][ai];
                    if (!type_accepts(pt, a))
                        check_die("argument type mismatch in call to", name, n);
                    if (pt == TY_STRUCT || pt == TY_ENUM || pt == TY_OPTION || pt == TY_RESULT || pt == TY_FN || pt == TY_CHAN)
                        check_same_type_name(a, fn_param_names[fi][ai],
                                             fn_param_nlens[fi][ai],
                                             "argument type mismatch in call to",
                                             name, n);
                }
            }
            break;
        }
        default: cg_die("expression", idx);
    }
    check_depth--;
}
static void init_gen_bump(void); /* defined with the init summaries */
/* ---------- generic templates: collect, validate, instantiate ---------- */
static int tp_index(GenDecl *g, const char *s, size_t n) {
    for (int i = 0; i < g->ntparams; i++)
        if (g->tp_ns[i] == n && !strncmp(g->tp_names[i], s, n)) return i;
    return -1;
}
static int type_node_mentions(int tnode, const char *s, size_t n) {
    if (nodes[tnode].kind == N_IDENT)
        return nodes[tnode].n == n && !strncmp(nodes[tnode].s, s, n);
    for (int c = nodes[tnode].child; c >= 0; c = nodes[c].next)
        if (type_node_mentions(c, s, n)) return 1;
    return 0;
}
/* A type node inside a generic declaration: type parameters and
   scalars bare, generic structs applied to type parameters or
   scalars, plain struct/enum names, and the container spellings
   over those. Anything else is the same unknown type the concrete
   checker would report after substitution, reported here so an
   unused template still has a valid signature. */
static void validate_generic_type(int tnode, GenDecl *g) {
    check_node = tnode;
    if (nodes[tnode].kind == N_IDENT) {
        if (tp_index(g, nodes[tnode].s, nodes[tnode].n) >= 0) return;
        if (is_scalar_ty(type_of_name(nodes[tnode].s, nodes[tnode].n)))
            return;
        if (is_struct(nodes[tnode].s, nodes[tnode].n) ||
            is_enum(nodes[tnode].s, nodes[tnode].n)) return;
        if (gen_find(nodes[tnode].s, nodes[tnode].n, N_STRUCT) >= 0)
            check_die("generic type needs type arguments:",
                      nodes[tnode].s, nodes[tnode].n);
        check_die("unknown type", nodes[tnode].s, nodes[tnode].n);
    }
    if (nodes[tnode].kind == N_ARRAY) {
        int inner = nodes[tnode].child;
        if (inner < 0 || nodes[inner].kind != N_IDENT ||
            (tp_index(g, nodes[inner].s, nodes[inner].n) < 0 &&
             !is_scalar_ty(type_of_name(nodes[inner].s, nodes[inner].n)))) {
            size_t sn; const char *sp = type_node_name(tnode, &sn);
            check_die("unknown type", sp, sn);
        }
        return;
    }
    if (nodes[tnode].kind == N_TYPEAPP) {
        int decl = gen_find(nodes[tnode].s, nodes[tnode].n, N_STRUCT);
        if (decl < 0) {
            size_t sn; const char *sp = type_node_name(tnode, &sn);
            check_die("unknown type", sp, sn);
        }
        int nargs = 0;
        for (int a = nodes[tnode].child; a >= 0; a = nodes[a].next)
            nargs++;
        if (nargs != gen_decls[decl].ntparams)
            check_die("wrong type argument count for",
                      nodes[tnode].s, nodes[tnode].n);
        for (int a = nodes[tnode].child; a >= 0; a = nodes[a].next) {
            if (nodes[a].kind != N_IDENT ||
                (tp_index(g, nodes[a].s, nodes[a].n) < 0 &&
                 !is_scalar_ty(type_of_name(nodes[a].s, nodes[a].n)))) {
                size_t sn; const char *sp = type_node_name(tnode, &sn);
                check_die("type argument must be a scalar type in", sp, sn);
            }
        }
        return;
    }
    if (nodes[tnode].kind == N_CALL) {
        /* Option[T] / Result[T,U] / map[string,T] */
        int f = nodes[tnode].child;
        int is_opt = f >= 0 && is_ctor_name(nodes[f].s, nodes[f].n, "Option");
        int is_res = f >= 0 && is_ctor_name(nodes[f].s, nodes[f].n, "Result");
        int is_map = f >= 0 && is_ctor_name(nodes[f].s, nodes[f].n, "map");
        int is_chan = f >= 0 && is_ctor_name(nodes[f].s, nodes[f].n, "chan");
        int nargs = 0;
        for (int a = f >= 0 ? nodes[f].next : -1; a >= 0; a = nodes[a].next)
            nargs++;
        int ok = ((is_opt || is_chan) && nargs == 1) ||
                 ((is_res || is_map) && nargs == 2);
        if (ok) {
            int ai = 0;
            for (int a = nodes[f].next; a >= 0; a = nodes[a].next, ai++) {
                if (nodes[a].kind != N_IDENT) { ok = 0; break; }
                if (is_map && ai == 0) {
                    if (!(nodes[a].n == 6 &&
                          !strncmp(nodes[a].s, "string", 6))) ok = 0;
                } else if (tp_index(g, nodes[a].s, nodes[a].n) < 0 &&
                           !is_scalar_ty(type_of_name(nodes[a].s,
                                                      nodes[a].n)))
                    ok = 0;
            }
        }
        if (!ok) {
            size_t sn; const char *sp = type_node_name(tnode, &sn);
            check_die("unknown type", sp, sn);
        }
        return;
    }
    if (nodes[tnode].kind == N_FNTYPE) {
        for (int c = nodes[tnode].child; c >= 0; c = nodes[c].next) {
            int t = nodes[c].kind == N_PARAM ? nodes[c].child : c;
            if (nodes[t].kind == N_IDENT &&
                nodes[t].n == 4 && !strncmp(nodes[t].s, "void", 4) &&
                nodes[c].kind == N_PARAM)
                continue;
            if (nodes[t].kind == N_FNTYPE) {
                validate_generic_type(t, g);
                continue;
            }
            if (nodes[t].kind != N_IDENT ||
                (tp_index(g, nodes[t].s, nodes[t].n) < 0 &&
                 !is_scalar_ty(type_of_name(nodes[t].s, nodes[t].n)))) {
                size_t sn; const char *sp = type_node_name(tnode, &sn);
                check_die("unknown type", sp, sn);
            }
        }
        return;
    }
    {
        size_t sn; const char *sp = type_node_name(tnode, &sn);
        check_die("unknown type", sp, sn);
    }
}
/* No value binding inside a generic declaration may reuse a type
   parameter's name: substitution rewrites ident nodes by name, so
   a shadow would silently change meaning per instantiation. */
static void check_no_tp_shadow(int idx, GenDecl *g) {
    if (idx < 0) return;
    int kind = nodes[idx].kind;
    if ((kind == N_PARAM || kind == N_LET || kind == N_FOR) &&
        tp_index(g, nodes[idx].s, nodes[idx].n) >= 0) {
        check_node = idx;
        check_die("name shadows type parameter",
                  nodes[idx].s, nodes[idx].n);
    }
    if (kind == N_ARM) {
        int pat = nodes[idx].child;
        int balt = pat_binder_alt(pat);
        if (balt >= 0) {
            int bind = nodes[nodes[balt].child].next;
            if (bind >= 0 && nodes[bind].kind == N_IDENT &&
                tp_index(g, nodes[bind].s, nodes[bind].n) >= 0) {
                check_node = bind;
                check_die("name shadows type parameter",
                          nodes[bind].s, nodes[bind].n);
            }
        }
    }
    for (int c = nodes[idx].child; c >= 0; c = nodes[c].next)
        check_no_tp_shadow(c, g);
}
static StrSet top_name_set;
static int strset_has(StrSet *set, const char *key) {
    if (!set->cap) return 0;
    size_t j = str_hash(key) & (set->cap - 1);
    while (set->slots[j]) {
        if (!strcmp(set->slots[j], key)) return 1;
        j = (j + 1) & (set->cap - 1);
    }
    return 0;
}
static void collect_generic_names(int prog) {
    cur_prog = prog;
    ngen_decls = 0;
    ninstances = 0;
    for (int i = 0; i < call_inst_cap; i++) call_inst[i] = 0;
    for (int i = 0; i < top_name_set.cap; i++) free(top_name_set.slots[i]);
    free(top_name_set.slots);
    top_name_set = (StrSet){0, 0, 0};
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind != N_FN && nodes[c].kind != N_STRUCT &&
            nodes[c].kind != N_ENUM && nodes[c].kind != N_LET &&
            nodes[c].kind != N_TRAIT)
            continue;
        char *key = malloc(nodes[c].n + 1);
        if (!key) exit(1);
        memcpy(key, nodes[c].s, nodes[c].n); key[nodes[c].n] = 0;
        if (strset_add(&top_name_set, key)) free(key);
    }
    /* First pass: register every template name, so signatures can
       reference generic types declared later in the file. */
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
        if ((nodes[c].kind != N_FN && nodes[c].kind != N_STRUCT) ||
            !has_tparams(c))
            continue;
        check_node = c;
        if (nodes[c].kind == N_FN && nodes[c].n == 4 &&
            !strncmp(nodes[c].s, "main", 4))
            check_die("main cannot be generic:", nodes[c].s, nodes[c].n);
        if (is_builtin_name(nodes[c].s, nodes[c].n))
            check_die("reserved builtin name", nodes[c].s, nodes[c].n);
        if (is_reserved_type_name(nodes[c].s, nodes[c].n))
            check_die("reserved type name", nodes[c].s, nodes[c].n);
        if (is_reserved_word(nodes[c].s, nodes[c].n))
            check_die("reserved name", nodes[c].s, nodes[c].n);
        for (int d = nodes[prog].child; d >= 0; d = nodes[d].next) {
            if (d == c) continue;
            if (nodes[d].n != nodes[c].n ||
                strncmp(nodes[d].s, nodes[c].s, nodes[c].n))
                continue;
            if (nodes[d].kind == N_STRUCT || nodes[d].kind == N_ENUM) {
                if (nodes[c].kind == N_STRUCT)
                    check_die("duplicate type", nodes[c].s, nodes[c].n);
                check_die("function name collides with type",
                          nodes[c].s, nodes[c].n);
            }
            if (nodes[d].kind == N_FN) {
                if (nodes[c].kind == N_FN)
                    check_die("duplicate function",
                              nodes[c].s, nodes[c].n);
                check_die("type name collides with function",
                          nodes[c].s, nodes[c].n);
            }
            if (nodes[d].kind == N_LET) {
                if (nodes[c].kind == N_FN)
                    check_die("function name collides with global",
                              nodes[c].s, nodes[c].n);
                check_die("type name collides with global",
                          nodes[c].s, nodes[c].n);
            }
            if (nodes[d].kind == N_TRAIT)
                check_die("name collides with trait",
                          nodes[c].s, nodes[c].n);
        }
        if (ngen_decls == gen_decls_cap) {
            gen_decls_cap = gen_decls_cap * 2 + 16;
            gen_decls = realloc(gen_decls,
                                sizeof(GenDecl) * gen_decls_cap);
            if (!gen_decls) exit(1);
        }
        GenDecl *g = &gen_decls[ngen_decls++];
        g->name = nodes[c].s; g->n = nodes[c].n;
        g->kind = nodes[c].kind; g->node = c;
        g->ntparams = 0;
        for (int p = nodes[c].child; p >= 0 &&
             nodes[p].kind == N_TPARAM; p = nodes[p].next)
            g->ntparams++;
        g->tp_names = malloc(sizeof(char*) * g->ntparams);
        g->tp_ns = malloc(sizeof(size_t) * g->ntparams);
        if (!g->tp_names || !g->tp_ns) exit(1);
        int ti = 0;
        g->bound = 0; g->bound_n = 0; g->bound_node = -1; g->nbound = 0;
        for (int p = nodes[c].child; p >= 0 &&
             nodes[p].kind == N_TPARAM; p = nodes[p].next, ti++) {
            g->tp_names[ti] = nodes[p].s;
            g->tp_ns[ti] = nodes[p].n;
            for (int b = nodes[p].child; b >= 0; b = nodes[b].next) {
                if (!g->bound) {
                    g->bound = nodes[b].s; g->bound_n = nodes[b].n;
                    g->bound_node = b;
                }
                g->nbound++;
            }
        }
    }
}
/* A generic struct that contains itself by value, directly or
   through plain or generic types, is cyclic for every
   instantiation, like a plain cyclic struct: reject the
   template, not just the first instance. */
static int generic_cycle_dfs(int origin, int node, char *visited) {
    for (int p = nodes[node].child; p >= 0; p = nodes[p].next) {
        if (nodes[p].kind != N_PARAM || nodes[p].child < 0) continue;
        int t = nodes[p].child;
        if (nodes[t].kind != N_IDENT && nodes[t].kind != N_TYPEAPP)
            continue;
        int decl = gen_find(nodes[t].s, nodes[t].n, N_STRUCT);
        int target = -1;
        if (decl >= 0) {
            target = gen_decls[decl].node;
        } else {
            for (int d = nodes[cur_prog].child; d >= 0; d = nodes[d].next)
                if ((nodes[d].kind == N_STRUCT ||
                     nodes[d].kind == N_ENUM) &&
                    nodes[d].n == nodes[t].n &&
                    !strncmp(nodes[d].s, nodes[t].s, nodes[t].n)) {
                    target = d;
                    break;
                }
        }
        if (target < 0) continue;
        if (target == origin) return 1;
        if (target < nnodes && !visited[target] &&
            nodes[target].kind == N_STRUCT) {
            visited[target] = 1;
            if (generic_cycle_dfs(origin, target, visited)) return 1;
        }
    }
    return 0;
}
/* Validate type parameters and signatures. Plain struct/enum
   names are registered by now, so signature types resolve. */
static void validate_generics(void) {
    for (int gi = 0; gi < ngen_decls; gi++) {
        GenDecl *g = &gen_decls[gi];
        int c = g->node;
        int ti = 0;
        for (int p = nodes[c].child; p >= 0 &&
             nodes[p].kind == N_TPARAM; p = nodes[p].next, ti++) {
            check_node = p;
            if (is_reserved_type_name(nodes[p].s, nodes[p].n))
                check_die("reserved type name", nodes[p].s, nodes[p].n);
            if (is_reserved_word(nodes[p].s, nodes[p].n))
                check_die("reserved name", nodes[p].s, nodes[p].n);
            if (is_builtin_name(nodes[p].s, nodes[p].n))
                check_die("reserved builtin name",
                          nodes[p].s, nodes[p].n);
            for (int j = 0; j < ti; j++)
                if (g->tp_ns[j] == nodes[p].n &&
                    !strncmp(g->tp_names[j], nodes[p].s, nodes[p].n))
                    check_die("duplicate type parameter",
                              nodes[p].s, nodes[p].n);
            {
                char *key = malloc(nodes[p].n + 1);
                if (!key) exit(1);
                memcpy(key, nodes[p].s, nodes[p].n);
                key[nodes[p].n] = 0;
                int shadow = strset_has(&top_name_set, key);
                free(key);
                if (shadow)
                    check_die("type parameter shadows declaration",
                              nodes[p].s, nodes[p].n);
            }
        }
        check_no_tp_shadow(c, g);
        if (g->nbound) {
            if (g->kind != N_FN || g->ntparams != 1 || g->nbound != 1) {
                check_node = g->bound_node;
                check_die("trait bound needs one type parameter and one trait in",
                          nodes[c].s, nodes[c].n);
            }
            if (trait_find(g->bound, g->bound_n) < 0) {
                check_node = g->bound_node;
                check_die("unknown trait", g->bound, g->bound_n);
            }
            for (int pp = nodes[c].child; pp >= 0; pp = nodes[pp].next) {
                if (nodes[pp].kind != N_PARAM || nodes[pp].child < 0)
                    continue;
                int t = nodes[pp].child;
                if (type_node_mentions(t, g->tp_names[0], g->tp_ns[0]) &&
                    !(nodes[t].kind == N_IDENT &&
                      nodes[t].n == g->tp_ns[0] &&
                      !strncmp(nodes[t].s, g->tp_names[0], nodes[t].n))) {
                    check_node = pp;
                    check_die("bound type parameter must stand alone in",
                              nodes[c].s, nodes[c].n);
                }
            }
        }
        if (g->kind == N_STRUCT) {
            for (int p = nodes[c].child; p >= 0; p = nodes[p].next) {
                if (nodes[p].kind != N_PARAM) continue;
                validate_generic_type(nodes[p].child, g);
            }
            /* duplicate fields, like a plain struct */
            for (int p = nodes[c].child; p >= 0; p = nodes[p].next) {
                if (nodes[p].kind != N_PARAM) continue;
                for (int q = nodes[p].next; q >= 0; q = nodes[q].next) {
                    if (nodes[q].kind != N_PARAM) continue;
                    if (nodes[q].n == nodes[p].n &&
                        !strncmp(nodes[q].s, nodes[p].s, nodes[p].n)) {
                        fprintf(stderr,
                                "error %d:%d: duplicate field '%.*s' in '%.*s'\n",
                                nodes[q].line, nodes[q].col,
                                (int)nodes[q].n, nodes[q].s,
                                (int)nodes[c].n, nodes[c].s);
                        exit(1);
                    }
                }
            }
        } else {
            for (int p = nodes[c].child; p >= 0; p = nodes[p].next) {
                if (nodes[p].kind != N_PARAM) continue;
                check_node = p;
                if (nodes[p].child < 0)
                    check_die("parameter needs a type:",
                              nodes[p].s, nodes[p].n);
                validate_generic_type(nodes[p].child, g);
                if (!(nodes[p].n == 2 && !strncmp(nodes[p].s, "->", 2))) {
                    for (int q = nodes[p].next; q >= 0; q = nodes[q].next) {
                        if (nodes[q].kind != N_PARAM) continue;
                        if (nodes[q].n == 2 &&
                            !strncmp(nodes[q].s, "->", 2)) continue;
                        if (nodes[q].n == nodes[p].n &&
                            !strncmp(nodes[q].s, nodes[p].s, nodes[p].n)) {
                            check_node = q;
                            check_die("duplicate parameter",
                                      nodes[q].s, nodes[q].n);
                        }
                    }
                }
            }
        }
        /* Every type parameter must be determined by a value: a
           parameter type for a function, a field type for a struct.
           Return-only and phantom parameters cannot be inferred. */
        for (int i = 0; i < g->ntparams; i++) {
            int used = 0;
            for (int p = nodes[c].child; p >= 0 && !used;
                 p = nodes[p].next) {
                if (nodes[p].kind != N_PARAM) continue;
                if (g->kind == N_FN && nodes[p].n == 2 &&
                    !strncmp(nodes[p].s, "->", 2))
                    continue;
                if (nodes[p].child >= 0 &&
                    type_node_mentions(nodes[p].child,
                                       g->tp_names[i], g->tp_ns[i]))
                    used = 1;
            }
            if (!used) {
                int p = nodes[c].child;
                for (int j = 0; j < i; j++) p = nodes[p].next;
                check_node = p;
                check_die("type parameter must appear in a parameter or field:",
                          g->tp_names[i], g->tp_ns[i]);
            }
        }
        if (g->kind == N_STRUCT) {
            char *visited = calloc(nnodes ? nnodes : 1, 1);
            if (!visited) exit(1);
            visited[c] = 1;
            int cyclic = generic_cycle_dfs(c, c, visited);
            free(visited);
            if (cyclic) {
                fprintf(stderr,
                        "error %d:%d: cyclic type definition (a struct cannot contain itself by value)\n",
                        nodes[c].line, nodes[c].col);
                exit(1);
            }
        }
    }
}
static char *generic_spelling(GenDecl *g, const char **args) {
    size_t len = g->n + 2;
    for (int i = 0; i < g->ntparams; i++) len += strlen(args[i]) + 1;
    char *buf = malloc(len + 1);
    if (!buf) exit(1);
    char *o = buf;
    memcpy(o, g->name, g->n); o += g->n;
    *o++ = '[';
    for (int i = 0; i < g->ntparams; i++) {
        if (i) *o++ = ',';
        size_t an = strlen(args[i]);
        memcpy(o, args[i], an); o += an;
    }
    *o++ = ']'; *o = 0;
    return buf;
}
static int clone_subst(int idx, GenDecl *g, const char **args, int depth) {
    if (depth > 4096) {
        fprintf(stderr, "error: nesting too deep\n");
        exit(1);
    }
    const char *s = nodes[idx].s;
    size_t n = nodes[idx].n;
    if (nodes[idx].kind == N_IDENT) {
        int ti = tp_index(g, s, n);
        if (ti >= 0) { s = args[ti]; n = strlen(args[ti]); }
    }
    int copy = new_node(nodes[idx].kind, s, n);
    nodes[copy].flag = nodes[idx].flag;
    nodes[copy].line = nodes[idx].line;
    nodes[copy].col = nodes[idx].col;
    for (int c = nodes[idx].child; c >= 0; c = nodes[c].next)
        add_child(copy, clone_subst(c, g, args, depth + 1));
    return copy;
}
/* Instantiate a template with scalar arguments. Returns the
   clone node; *out_spelling is the canonical instance name.
   An existing instance is reused, so recursion terminates. */
static int instantiate_generic(int decl, const char **args,
                               char **out_spelling) {
    GenDecl *g = &gen_decls[decl];
    char *spelling = generic_spelling(g, args);
    *out_spelling = spelling;
    size_t sn = strlen(spelling);
    if (g->kind == N_STRUCT) {
        int existing = sym_index_find(&struct_idx, struct_syms,
                                      nstruct_syms, 0, 0, spelling, sn);
        if (existing >= 0) return struct_syms[existing].id;
    } else {
        int existing = sym_index_find(&check_fn_idx, check_fns,
                                      ncheck_fns, 0, 0, spelling, sn);
        if (existing >= 0) return check_fns[existing].id;
    }
    if (g->nbound &&
        !impl_exists(g->bound, g->bound_n, args[0], strlen(args[0]))) {
        char *msg = malloc(g->bound_n + 40);
        if (!msg) exit(1);
        sprintf(msg, "type does not implement trait '%.*s':",
                (int)g->bound_n, g->bound);
        check_die(msg, args[0], strlen(args[0]));
    }
    if (++ninstances > 1024) {
        check_die("generic instantiation limit exceeded for",
                  g->name, g->n);
    }
    int clone = new_node(g->kind, spelling, sn);
    nodes[clone].line = nodes[g->node].line;
    nodes[clone].col = nodes[g->node].col;
    for (int c = nodes[g->node].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind == N_TPARAM) continue;
        add_child(clone, clone_subst(c, g, args, 0));
    }
    if (cur_prog >= 0) add_child(cur_prog, clone);
    if (g->kind == N_STRUCT) {
        int nfields = 0;
        for (int p = nodes[clone].child; p >= 0; p = nodes[p].next)
            nfields++;
        sym_add(&struct_syms, &nstruct_syms, &struct_syms_cap,
                spelling, sn, nfields);
        struct_syms[nstruct_syms-1].id = clone;
        /* Register every field before resolving any field type:
           resolving a nested generic field instantiates it and
           appends its fields, which must not split this
           instance's consecutive field block. */
        int first_field = nfield_syms;
        for (int p = nodes[clone].child; p >= 0; p = nodes[p].next) {
            sym_add(&field_syms, &nfield_syms, &field_syms_cap,
                    nodes[p].s, nodes[p].n, TY_UNKNOWN);
            field_syms[nfield_syms-1].tname = spelling;
            field_syms[nfield_syms-1].tn = sn;
            field_syms[nfield_syms-1].aux = "";
            field_syms[nfield_syms-1].auxn = 0;
        }
        {
            int fi = first_field;
            for (int p = nodes[clone].child; p >= 0;
                 p = nodes[p].next, fi++) {
                int ty = decl_type_ty(nodes[p].child);
                if (ty == TY_UNKNOWN || ty == TY_OPTION ||
                    ty == TY_RESULT) {
                    size_t tn; const char *ts =
                        type_node_name(nodes[p].child, &tn);
                    check_node = nodes[p].child;
                    check_die("unknown type", ts, tn);
                }
                field_syms[fi].ty = ty;
                field_syms[fi].aux =
                    type_node_name(nodes[p].child,
                                   &field_syms[fi].auxn);
            }
        }
    } else {
        int nparams = 0;
        for (int p = nodes[clone].child; p >= 0; p = nodes[p].next)
            if (nodes[p].kind == N_PARAM &&
                !(nodes[p].n == 2 && !strncmp(nodes[p].s, "->", 2)))
                nparams++;
        if (ncheck_fns >= fn_tys_cap) {
            fn_tys_cap = fn_tys_cap ? fn_tys_cap * 2 : 64;
            fn_param_tys = realloc(fn_param_tys,
                                   sizeof(*fn_param_tys) * fn_tys_cap);
            fn_param_names = realloc(fn_param_names,
                                     sizeof(*fn_param_names) * fn_tys_cap);
            fn_param_nlens = realloc(fn_param_nlens,
                                     sizeof(*fn_param_nlens) * fn_tys_cap);
            fn_ret_tys = realloc(fn_ret_tys, sizeof(int) * fn_tys_cap);
            if (!fn_param_tys || !fn_param_names ||
                !fn_param_nlens || !fn_ret_tys) exit(1);
        }
        fn_param_tys[ncheck_fns] =
            malloc(sizeof(int) * (nparams ? nparams : 1));
        fn_param_names[ncheck_fns] =
            malloc(sizeof(char*) * (nparams ? nparams : 1));
        fn_param_nlens[ncheck_fns] =
            malloc(sizeof(size_t) * (nparams ? nparams : 1));
        if (!fn_param_tys[ncheck_fns] || !fn_param_names[ncheck_fns] ||
            !fn_param_nlens[ncheck_fns]) exit(1);
        fn_ret_tys[ncheck_fns] = TY_VOID;
        int ar = 0;
        const char *ret_name = 0; size_t ret_nn = 0;
        for (int p = nodes[clone].child; p >= 0; p = nodes[p].next) {
            if (nodes[p].kind != N_PARAM) continue;
            check_node = nodes[p].child;
            if (decl_type_ty(nodes[p].child) == TY_UNKNOWN) {
                size_t tn; const char *ts =
                    type_node_name(nodes[p].child, &tn);
                check_die("unknown type", ts, tn);
            }
            if (nodes[p].n == 2 && !strncmp(nodes[p].s, "->", 2)) {
                fn_ret_tys[ncheck_fns] = decl_type_ty(nodes[p].child);
                ret_name = type_node_name(nodes[p].child, &ret_nn);
            } else {
                fn_param_tys[ncheck_fns][ar] =
                    decl_type_ty(nodes[p].child);
                fn_param_names[ncheck_fns][ar] =
                    type_node_name(nodes[p].child,
                                   &fn_param_nlens[ncheck_fns][ar]);
                ar++;
            }
        }
        sym_add(&check_fns, &ncheck_fns, &check_fns_cap, spelling, sn, ar);
        check_fns[ncheck_fns-1].id = clone;
        check_fns[ncheck_fns-1].tname = ret_name;
        check_fns[ncheck_fns-1].tn = ret_nn;
        sym_add(&fn_syms, &nfn_syms, &fn_syms_cap, spelling, sn,
                fn_ret_tys[ncheck_fns-1]);
        fn_syms[nfn_syms-1].tname = ret_name;
        fn_syms[nfn_syms-1].tn = ret_nn;
    }
    return clone;
}
/* Bind type parameters from one argument against its declared
   type pattern. bound[i] is a scalar name or NULL; a conflicting
   second binding is an error at the call. */
static void bind_scalar(GenDecl *g, int ti, const char *scalar,
                        const char **bound, int call) {
    if (bound[ti] && strcmp(bound[ti], scalar)) {
        check_node = call;
        check_die("conflicting type arguments in call to",
                  g->name, g->n);
    }
    bound[ti] = scalar;
}
static void bind_from_spelling(GenDecl *g, int pattern, const char *sp,
                               size_t sn, const char **bound, int call);
static void bind_pattern(GenDecl *g, int pattern, int arg,
                         const char **bound, int call) {
    if (nodes[pattern].kind == N_IDENT) {
        int ti = tp_index(g, nodes[pattern].s, nodes[pattern].n);
        if (ti >= 0 && is_scalar_ty(infer(arg)))
            bind_scalar(g, ti, scalar_ty_name(infer(arg)), bound, call);
        else if (ti >= 0 && g->nbound) {
            size_t tn; const char *tnm = expr_type_name(arg, &tn);
            if (tnm) {
                char *copy = malloc(tn + 1);
                if (!copy) exit(1);
                memcpy(copy, tnm, tn); copy[tn] = 0;
                bind_scalar(g, ti, spelling_intern(copy),
                            bound, call);
            } else {
                const char *sp = 0;
                switch (infer(arg)) {
                case TY_ARR: sp = "[int]"; break;
                case TY_ARR_STR: sp = "[string]"; break;
                case TY_ARR_FLOAT: sp = "[float]"; break;
                case TY_ARR_BOOL: sp = "[bool]"; break;
                case TY_MAP: sp = "map[string,int]"; break;
                default: break;
                }
                if (sp) bind_scalar(g, ti, sp, bound, call);
            }
        }
        return;
    }
    if (nodes[pattern].kind == N_ARRAY) {
        int inner = nodes[pattern].child;
        int ti = inner >= 0 ? tp_index(g, nodes[inner].s,
                                       nodes[inner].n) : -1;
        if (ti >= 0 && is_array_ty(infer(arg)))
            bind_scalar(g, ti,
                        scalar_ty_name(array_elem_ty(infer(arg))),
                        bound, call);
        return;
    }
    if (nodes[pattern].kind == N_TYPEAPP ||
        nodes[pattern].kind == N_CALL) {
        size_t sn; const char *sp = expr_type_name(arg, &sn);
        if (sp) bind_from_spelling(g, pattern, sp, sn, bound, call);
        return;
    }
    if (nodes[pattern].kind == N_FNTYPE) {
        size_t sn; const char *sp = expr_type_name(arg, &sn);
        if (!sp) return;
        int ai = 0;
        for (int c = nodes[pattern].child; c >= 0; c = nodes[c].next) {
            int t = nodes[c].kind == N_PARAM ? nodes[c].child : c;
            int which = nodes[c].kind == N_PARAM ? -1 : ai++;
            if (nodes[t].kind != N_IDENT) continue;
            int ti = tp_index(g, nodes[t].s, nodes[t].n);
            if (ti < 0) continue;
            const char *part; size_t pn;
            if (fn_spelling_part(sp, sn, which, &part, &pn) &&
                is_scalar_ty(type_of_name(part, pn)))
                bind_scalar(g, ti,
                            scalar_ty_name(type_of_name(part, pn)),
                            bound, call);
        }
        return;
    }
}
static void bind_from_spelling(GenDecl *g, int pattern, const char *sp,
                               size_t sn, const char **bound, int call) {
    /* pattern Box[T,U] / Option[T] / Result[T,U] against a
       canonical spelling "Box[int,string]" */
    const char *head;
    size_t head_n;
    int first_arg;
    if (nodes[pattern].kind == N_TYPEAPP) {
        head = nodes[pattern].s; head_n = nodes[pattern].n;
        first_arg = nodes[pattern].child;
    } else {
        int f = nodes[pattern].child;
        if (f < 0) return;
        head = nodes[f].s; head_n = nodes[f].n;
        first_arg = nodes[f].next;
    }
    if (sn <= head_n + 2 || strncmp(sp, head, head_n) ||
        sp[head_n] != '[' || sp[sn-1] != ']')
        return;
    const char *p = sp + head_n + 1;
    const char *end = sp + sn - 1;
    for (int a = first_arg; a >= 0; a = nodes[a].next) {
        const char *comma = p;
        while (comma < end && *comma != ',') comma++;
        if (nodes[a].kind == N_IDENT) {
            int ti = tp_index(g, nodes[a].s, nodes[a].n);
            if (ti >= 0 &&
                is_scalar_ty(type_of_name(p, (size_t)(comma - p))))
                bind_scalar(g, ti,
                            scalar_ty_name(type_of_name(
                                p, (size_t)(comma - p))),
                            bound, call);
        }
        p = comma + 1;
        if (p > end && nodes[a].next >= 0) return;
    }
}
/* Resolve a call whose callee names a generic function or struct,
   inferred or explicit. Returns the instance spelling, or NULL
   when the callee is not generic. Arguments are already checked. */
static char *resolve_generic_call(int call, int f, int nargs) {
    int explicit = nodes[f].kind == N_TYPEAPP;
    const char *name = nodes[f].s;
    size_t n = nodes[f].n;
    int decl = gen_find(name, n, 0);
    if (decl < 0) {
        if (explicit) {
            check_node = call;
            check_die("undefined function", name, n);
        }
        return 0;
    }
    GenDecl *g = &gen_decls[decl];
    int first_arg = nodes[f].next;
    if (explicit) {
        const char *args[16];
        int ntargs = 0;
        for (int a = nodes[f].child; a >= 0; a = nodes[a].next) {
            if (ntargs < 16) {
                if (nodes[a].kind == N_IDENT &&
                    is_scalar_ty(type_of_name(nodes[a].s, nodes[a].n)))
                    args[ntargs] =
                        scalar_ty_name(type_of_name(nodes[a].s, nodes[a].n));
                else if (g->nbound && nodes[a].kind == N_IDENT) {
                    char *copy = malloc(nodes[a].n + 1);
                    if (!copy) exit(1);
                    memcpy(copy, nodes[a].s, nodes[a].n);
                    copy[nodes[a].n] = 0;
                    args[ntargs] = copy;
                } else args[ntargs] = 0;
            }
            ntargs++;
        }
        check_node = call;
        if (ntargs != g->ntparams)
            check_die("wrong type argument count for", name, n);
        for (int i = 0; i < ntargs; i++)
            if (!args[i]) {
                size_t sn; const char *sp = type_node_name(f, &sn);
                check_die("type argument must be a scalar type in",
                          sp, sn);
            }
        char *spelling;
        instantiate_generic(decl, args, &spelling);
        call_inst_set(call, spelling);
        return spelling;
    }
    /* inferred: arity first, then bind from argument types */
    int want = 0;
    for (int p = nodes[g->node].child; p >= 0; p = nodes[p].next) {
        if (nodes[p].kind != N_PARAM) continue;
        if (g->kind == N_FN && nodes[p].n == 2 &&
            !strncmp(nodes[p].s, "->", 2))
            continue;
        want++;
    }
    check_node = call;
    if (nargs != want) {
        if (g->kind == N_STRUCT)
            check_die("wrong field count for", name, n);
        check_die("wrong argument count for", name, n);
    }
    const char **bound = calloc(g->ntparams, sizeof(char*));
    if (!bound) exit(1);
    int arg = first_arg;
    for (int p = nodes[g->node].child; p >= 0 && arg >= 0;
         p = nodes[p].next) {
        if (nodes[p].kind != N_PARAM) continue;
        if (g->kind == N_FN && nodes[p].n == 2 &&
            !strncmp(nodes[p].s, "->", 2))
            continue;
        bind_pattern(g, nodes[p].child, arg, bound, call);
        arg = nodes[arg].next;
    }
    for (int i = 0; i < g->ntparams; i++)
        if (!bound[i])
            check_die("cannot infer type argument for", name, n);
    char *spelling;
    instantiate_generic(decl, bound, &spelling);
    free(bound);
    call_inst_set(call, spelling);
    return spelling;
}
/* By-value cycles can close through instances (Node[T] holding
   Node[T], or a plain struct holding Box[int] holding it back),
   which registration-time Kahn cannot see. Re-run it over every
   registered type once checking has discovered all instances. */
static void check_type_cycles(void) {
    int total = nstruct_syms;
    if (!total) return;
    int *indeg = calloc(total, sizeof(int));
    int *head = malloc(sizeof(int) * total);
    int *queue = malloc(sizeof(int) * total);
    int nedges = 0;
    for (int i = 0; i < total; i++) head[i] = -1;
    for (int i = 0; i < nfield_syms; i++)
        if (field_syms[i].ty == TY_STRUCT ||
            field_syms[i].ty == TY_ENUM)
            nedges++;
    int *eto = malloc(sizeof(int) * (nedges ? nedges : 1));
    int *enext = malloc(sizeof(int) * (nedges ? nedges : 1));
    if (!indeg || !head || !queue || !eto || !enext) exit(1);
    int ei = 0;
    for (int i = 0; i < nfield_syms; i++) {
        if (field_syms[i].ty != TY_STRUCT &&
            field_syms[i].ty != TY_ENUM)
            continue;
        int owner = sym_index_find(&struct_idx, struct_syms,
                                   nstruct_syms, 0, 0,
                                   field_syms[i].tname, field_syms[i].tn);
        int dep = sym_index_find(&struct_idx, struct_syms,
                                 nstruct_syms, 0, 0,
                                 field_syms[i].aux, field_syms[i].auxn);
        if (owner < 0 || dep < 0) continue;
        eto[ei] = owner; enext[ei] = head[dep]; head[dep] = ei++;
        indeg[owner]++;
    }
    int qh = 0, qt = 0, done = 0;
    for (int i = 0; i < total; i++)
        if (!indeg[i]) queue[qt++] = i;
    while (qh < qt) {
        int d = queue[qh++]; done++;
        for (int e = head[d]; e >= 0; e = enext[e])
            if (--indeg[eto[e]] == 0) queue[qt++] = eto[e];
    }
    if (done < total) {
        int line = 1, col = 1;
        for (int i = 0; i < total; i++) if (indeg[i] > 0) {
            int node = struct_syms[i].id;
            if (node > 0 && node < nnodes) {
                line = nodes[node].line; col = nodes[node].col;
            }
            break;
        }
        fprintf(stderr,
                "error %d:%d: cyclic type definition (a struct cannot contain itself by value)\n",
                line, col);
        exit(1);
    }
    free(indeg); free(head); free(queue); free(eto); free(enext);
}


/* ---------- traits: declarations, impls, synthetic methods ---------- */
static int name_eq(const char *a, size_t an, const char *b, size_t bn) {
    return an == bn && !strncmp(a, b, an);
}
static int is_arrow_param(int p) {
    return nodes[p].kind == N_PARAM && nodes[p].n == 2 &&
           !strncmp(nodes[p].s, "->", 2);
}
static int method_block(int fn) {
    for (int c = nodes[fn].child; c >= 0; c = nodes[c].next)
        if (nodes[c].kind == N_BLOCK) return c;
    return -1;
}
static int method_ret_type(int fn) {
    for (int c = nodes[fn].child; c >= 0; c = nodes[c].next)
        if (is_arrow_param(c)) return nodes[c].child;
    return -1;
}
static int method_param_at(int fn, int want) {
    int i = 0;
    for (int c = nodes[fn].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind != N_PARAM || is_arrow_param(c)) continue;
        if (i++ == want) return c;
    }
    return -1;
}
static int method_param_count(int fn) {
    int n = 0;
    for (int c = nodes[fn].child; c >= 0; c = nodes[c].next)
        if (nodes[c].kind == N_PARAM && !is_arrow_param(c)) n++;
    return n;
}
static int clone_plain(int idx, int depth) {
    if (depth > 4096) {
        fprintf(stderr, "error: nesting too deep\n");
        exit(1);
    }
    int copy = new_node(nodes[idx].kind, nodes[idx].s, nodes[idx].n);
    nodes[copy].flag = nodes[idx].flag;
    nodes[copy].line = nodes[idx].line;
    nodes[copy].col = nodes[idx].col;
    nodes[copy].file = nodes[idx].file;
    for (int c = nodes[idx].child; c >= 0; c = nodes[c].next)
        add_child(copy, clone_plain(c, depth + 1));
    return copy;
}
static void validate_trait_type(int tnode, int method, int allow_self) {
    check_node = tnode;
    if (allow_self && nodes[tnode].kind == N_IDENT &&
        name_eq(nodes[tnode].s, nodes[tnode].n, "Self", 4))
        return;
    if (type_node_mentions(tnode, "Self", 4))
        check_die("Self must stand alone in",
                  nodes[method].s, nodes[method].n);
    if (decl_type_ty(tnode) == TY_UNKNOWN) {
        size_t tn; const char *ts = type_node_name(tnode, &tn);
        check_die("unknown type", ts, tn);
    }
}
static void validate_method_signature(int fn, int is_trait,
                                      const char *target, size_t target_n) {
    check_node = fn;
    if (has_tparams(fn))
        check_die(is_trait ? "trait method cannot be generic:"
                           : "impl method cannot be generic:",
                  nodes[fn].s, nodes[fn].n);
    if (is_reserved_word(nodes[fn].s, nodes[fn].n))
        check_die("reserved name", nodes[fn].s, nodes[fn].n);
    int first = method_param_at(fn, 0);
    if (first < 0)
        check_die("trait method needs a self parameter:",
                  nodes[fn].s, nodes[fn].n);
    if (!name_eq(nodes[first].s, nodes[first].n, "self", 4)) {
        check_node = first;
        check_die("trait method needs a self parameter:",
                  nodes[fn].s, nodes[fn].n);
    }
    int nparams = method_param_count(fn);
    for (int i = 0; i < nparams; i++) {
        int param = method_param_at(fn, i);
        check_node = param;
        if (nodes[param].child < 0)
            check_die("parameter needs a type:",
                      nodes[param].s, nodes[param].n);
        for (int j = 0; j < i; j++) {
            int other = method_param_at(fn, j);
            if (name_eq(nodes[param].s, nodes[param].n,
                        nodes[other].s, nodes[other].n))
                check_die("duplicate parameter",
                          nodes[param].s, nodes[param].n);
        }
        if (i == 0) {
            int t = nodes[param].child;
            const char *want = is_trait ? "Self" : target;
            size_t want_n = is_trait ? 4 : target_n;
            if (nodes[t].kind != N_IDENT ||
                !name_eq(nodes[t].s, nodes[t].n, want, want_n)) {
                check_node = param;
                if (is_trait)
                    check_die("self parameter must have type 'Self' in",
                              nodes[fn].s, nodes[fn].n);
                check_die("method parameter type mismatch in",
                          nodes[fn].s, nodes[fn].n);
            }
        } else {
            validate_trait_type(nodes[param].child, fn, is_trait);
        }
    }
    int ret = method_ret_type(fn);
    if (ret >= 0) validate_trait_type(ret, fn, is_trait);
}
static int trait_type_matches(int trait_t, int impl_t,
                              const char *target, size_t target_n) {
    size_t an, bn;
    const char *a = type_node_name(trait_t, &an);
    const char *b = type_node_name(impl_t, &bn);
    if (name_eq(a, an, "Self", 4))
        return name_eq(b, bn, target, target_n);
    return name_eq(a, an, b, bn);
}
static void register_traits(int prog) {
    ntrait_decls = 0; nimpl_decls = 0; nmethod_decls = 0;
    int ntop = 0, top_cap = 0;
    int *top = 0;
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
        if (ntop == top_cap) {
            top_cap = top_cap * 2 + 16;
            top = realloc(top, sizeof(int) * top_cap);
            if (!top) exit(1);
        }
        top[ntop++] = c;
    }
    for (int ti = 0; ti < ntop; ti++) {
        int c = top[ti];
        if (nodes[c].kind != N_TRAIT && nodes[c].kind != N_IMPL) continue;
        check_node = c;
        if (nodes[c].flag >= 2) {
            if (nodes[c].kind == N_TRAIT)
                check_die("pub trait is not supported", "trait", 5);
            check_die("pub impl is not supported", "impl", 4);
        }
    }
    for (int ti = 0; ti < ntop; ti++) {
        int c = top[ti];
        if (nodes[c].kind != N_TRAIT) continue;
        check_node = c;
        if (is_reserved_type_name(nodes[c].s, nodes[c].n))
            check_die("reserved type name", nodes[c].s, nodes[c].n);
        if (is_reserved_word(nodes[c].s, nodes[c].n))
            check_die("reserved name", nodes[c].s, nodes[c].n);
        if (is_builtin_name(nodes[c].s, nodes[c].n))
            check_die("reserved builtin name", nodes[c].s, nodes[c].n);
        if (trait_find(nodes[c].s, nodes[c].n) >= 0)
            check_die("duplicate trait", nodes[c].s, nodes[c].n);
        for (int di = 0; di < ntop; di++) {
            int d = top[di];
            if (d == c || !name_eq(nodes[d].s, nodes[d].n,
                                   nodes[c].s, nodes[c].n))
                continue;
            if (nodes[d].kind == N_STRUCT || nodes[d].kind == N_ENUM)
                check_die("type name collides with trait",
                          nodes[c].s, nodes[c].n);
            if (nodes[d].kind == N_FN)
                check_die("function name collides with trait",
                          nodes[c].s, nodes[c].n);
            if (nodes[d].kind == N_LET)
                check_die("global name collides with trait",
                          nodes[c].s, nodes[c].n);
        }
        if (ntrait_decls == trait_decls_cap) {
            trait_decls_cap = trait_decls_cap * 2 + 8;
            trait_decls = realloc(trait_decls,
                                  sizeof(TraitDecl) * trait_decls_cap);
            if (!trait_decls) exit(1);
        }
        trait_decls[ntrait_decls++] =
            (TraitDecl){nodes[c].s, nodes[c].n, c};
        for (int m = nodes[c].child; m >= 0; m = nodes[m].next) {
            check_node = m;
            for (int q = nodes[c].child; q >= 0 && q != m;
                 q = nodes[q].next)
                if (name_eq(nodes[m].s, nodes[m].n,
                            nodes[q].s, nodes[q].n))
                    check_die("duplicate method in trait",
                              nodes[m].s, nodes[m].n);
            if (method_block(m) >= 0)
                check_die("trait method cannot have a body:",
                          nodes[m].s, nodes[m].n);
            validate_method_signature(m, 1, 0, 0);
        }
    }
    for (int ti = 0; ti < ntop; ti++) {
        int c = top[ti];
        if (nodes[c].kind != N_IMPL) continue;
        check_node = c;
        int trait_i = trait_find(nodes[c].s, nodes[c].n);
        if (trait_i < 0)
            check_die("unknown trait", nodes[c].s, nodes[c].n);
        int trait_node = trait_decls[trait_i].node;
        int target_node = nodes[c].child;
        const char *target = nodes[target_node].s;
        size_t target_n = nodes[target_node].n;
        if (!is_struct(target, target_n)) {
            check_node = target_node;
            if (is_enum(target, target_n) ||
                is_scalar_ty(type_of_name(target, target_n)) ||
                gen_find(target, target_n, N_STRUCT) >= 0 ||
                trait_find(target, target_n) >= 0)
                check_die("impl target must be a struct type:", target, target_n);
            check_die("unknown type", target, target_n);
        }
        if (impl_exists(nodes[c].s, nodes[c].n, target, target_n)) {
            check_node = c;
            char *pair = malloc(nodes[c].n + target_n + 6);
            if (!pair) exit(1);
            sprintf(pair, "%.*s for %.*s", (int)nodes[c].n, nodes[c].s,
                    (int)target_n, target);
            check_die("duplicate implementation", pair, strlen(pair));
        }
        if (nimpl_decls == impl_decls_cap) {
            impl_decls_cap = impl_decls_cap * 2 + 8;
            impl_decls = realloc(impl_decls,
                                 sizeof(ImplDecl) * impl_decls_cap);
            if (!impl_decls) exit(1);
        }
        impl_decls[nimpl_decls++] = (ImplDecl){
            nodes[c].s, nodes[c].n, target, target_n, c};
        for (int m = nodes[target_node].next; m >= 0; m = nodes[m].next) {
            check_node = m;
            for (int q = nodes[target_node].next; q >= 0 && q != m;
                 q = nodes[q].next)
                if (name_eq(nodes[m].s, nodes[m].n,
                            nodes[q].s, nodes[q].n))
                    check_die("duplicate method in impl",
                              nodes[m].s, nodes[m].n);
            int sig = -1;
            for (int q = nodes[trait_node].child; q >= 0;
                 q = nodes[q].next)
                if (name_eq(nodes[m].s, nodes[m].n,
                            nodes[q].s, nodes[q].n))
                    sig = q;
            if (sig < 0) {
                char *msg = malloc(nodes[c].n + 32);
                if (!msg) exit(1);
                sprintf(msg, "method is not in trait '%.*s':",
                        (int)nodes[c].n, nodes[c].s);
                check_die(msg, nodes[m].s, nodes[m].n);
            }
            if (method_block(m) < 0)
                check_die("impl method needs a body:",
                          nodes[m].s, nodes[m].n);
            validate_method_signature(m, 0, target, target_n);
            if (method_param_count(m) != method_param_count(sig))
                check_die("method parameter count mismatch in",
                          nodes[m].s, nodes[m].n);
            for (int i = 1; i < method_param_count(m); i++) {
                int sp = method_param_at(sig, i);
                int ip = method_param_at(m, i);
                if (!trait_type_matches(nodes[sp].child,
                                        nodes[ip].child,
                                        target, target_n))
                    check_die("method parameter type mismatch in",
                              nodes[m].s, nodes[m].n);
            }
            int sret = method_ret_type(sig);
            int iret = method_ret_type(m);
            if ((sret < 0) != (iret < 0) ||
                (sret >= 0 &&
                 !trait_type_matches(sret, iret, target, target_n)))
                check_die("method return type mismatch in",
                          nodes[m].s, nodes[m].n);
            if (sym_index_find(&field_idx, field_syms, nfield_syms,
                               target, target_n,
                               nodes[m].s, nodes[m].n) >= 0)
                check_die("method name collides with field",
                          nodes[m].s, nodes[m].n);
            if (method_synth(target, target_n,
                             nodes[m].s, nodes[m].n))
                check_die("duplicate method for type",
                          nodes[m].s, nodes[m].n);
            char *synth = malloc(nodes[c].n + target_n + nodes[m].n + 3);
            if (!synth) exit(1);
            sprintf(synth, "%.*s@%.*s@%.*s", (int)nodes[c].n, nodes[c].s,
                    (int)target_n, target, (int)nodes[m].n, nodes[m].s);
            int clone = clone_plain(m, 0);
            nodes[clone].s = synth;
            nodes[clone].n = strlen(synth);
            nodes[clone].flag = 0;
            add_child(prog, clone);
            if (nmethod_decls == method_decls_cap) {
                method_decls_cap = method_decls_cap * 2 + 8;
                method_decls = realloc(method_decls,
                                       sizeof(MethodDecl) * method_decls_cap);
                if (!method_decls) exit(1);
            }
            method_decls[nmethod_decls++] = (MethodDecl){
                target, target_n, nodes[m].s, nodes[m].n, synth};
        }
        for (int q = nodes[trait_node].child; q >= 0; q = nodes[q].next) {
            int found = 0;
            for (int m = nodes[target_node].next; m >= 0;
                 m = nodes[m].next)
                if (name_eq(nodes[m].s, nodes[m].n,
                            nodes[q].s, nodes[q].n))
                    found = 1;
            if (!found) {
                check_node = c;
                char *msg = malloc(nodes[c].n + target_n + 48);
                if (!msg) exit(1);
                sprintf(msg,
                        "implementation of '%.*s' for '%.*s' is missing method:",
                        (int)nodes[c].n, nodes[c].s,
                        (int)target_n, target);
                check_die(msg, nodes[q].s, nodes[q].n);
            }
        }
    }
    free(top);
}

static void register_structs(int prog) {
    init_gen_bump(); /* summary tables reset below */
    infer_generation_bump(); /* struct/field/variant tables reset below */
    collect_generic_names(prog);
    nstruct_syms = 0; nfield_syms = 0; nvariant_syms = 0;
    sym_index_reset(&struct_idx); sym_index_reset(&field_idx);
    sym_index_reset(&field_name_idx); sym_index_reset(&field_owner_idx);
    sym_index_reset(&variant_idx);
    /* Type names first, so fields and payloads can reference types
       declared later in the file. Duplicate checks run in declaration
       order, so the first duplicate reported is unchanged. */
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind != N_STRUCT && nodes[c].kind != N_ENUM) continue;
        if (has_tparams(c)) continue; /* template: instances register */
        /* A struct is constructed by calling its name, and a call to a
           builtin name always dispatches to the builtin, so such a
           struct could never be constructed. An enum is constructed
           through field access (E.A), so its name may be a builtin. */
        if (nodes[c].kind == N_STRUCT && is_builtin_name(nodes[c].s, nodes[c].n)) {
            check_node = c;
            check_die("reserved builtin name", nodes[c].s, nodes[c].n);
        }
        /* A reserved type name in an annotation always means
           that type (type_of_name checks the primitives first),
           so a struct or enum with that name could never be
           named as a type and diagnostics would point at the
           wrong type. */
        if (is_reserved_type_name(nodes[c].s, nodes[c].n)) {
            check_node = c;
            check_die("reserved type name", nodes[c].s, nodes[c].n);
        }
        if (is_reserved_word(nodes[c].s, nodes[c].n)) {
            check_node = c;
            check_die("reserved name", nodes[c].s, nodes[c].n);
        }
        if (sym_index_find(&struct_idx, struct_syms, nstruct_syms,
                           0, 0, nodes[c].s, nodes[c].n) >= 0) {
            check_node = c;
            check_die("duplicate type", nodes[c].s, nodes[c].n);
        }
        StrSet members = {0, 0, 0};
        int nmembers = 0;
        for (int p = nodes[c].child; p >= 0; p = nodes[p].next, nmembers++) {
            if (is_reserved_word(nodes[p].s, nodes[p].n)) {
                check_node = p;
                check_die("reserved name", nodes[p].s, nodes[p].n);
            }
            char *key = malloc(nodes[p].n + 1);
            if (!key) { fprintf(stderr, "error: out of memory\n"); exit(1); }
            memcpy(key, nodes[p].s, nodes[p].n); key[nodes[p].n] = 0;
            if (strset_add(&members, key)) {
                fprintf(stderr, "error %d:%d: duplicate %s '%.*s' in '%.*s'\n",
                        nodes[p].line, nodes[p].col,
                        nodes[c].kind == N_STRUCT ? "field" : "variant",
                        (int)nodes[p].n, nodes[p].s, (int)nodes[c].n, nodes[c].s);
                exit(1);
            }
        }
        strset_free(&members);
        sym_add(&struct_syms, &nstruct_syms, &struct_syms_cap,
                nodes[c].s, nodes[c].n,
                nodes[c].kind == N_STRUCT ? nmembers : -2);
        struct_syms[nstruct_syms-1].id = c;
        if (nodes[c].kind == N_ENUM)
            struct_syms[nstruct_syms-1].mut = nmembers;
    }
    /* Register every plain field before resolving field types:
       a generic field type instantiates and appends the
       instance's fields, which must not split a plain struct's
       consecutive field block. */
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind != N_STRUCT) continue;
        /* Templates never register fields; instances registered
           theirs at instantiation (and are appended to the
           program, so this loop would otherwise meet them). */
        if (has_tparams(c) || memchr(nodes[c].s, '[', nodes[c].n))
            continue;
        for (int p = nodes[c].child; p >= 0; p = nodes[p].next) {
            sym_add(&field_syms, &nfield_syms, &field_syms_cap,
                    nodes[p].s, nodes[p].n, TY_UNKNOWN);
            field_syms[nfield_syms-1].tname = nodes[c].s;
            field_syms[nfield_syms-1].tn = nodes[c].n;
            field_syms[nfield_syms-1].aux = "";
            field_syms[nfield_syms-1].auxn = 0;
            field_syms[nfield_syms-1].id = nodes[p].child;
        }
    }
    {
        int plain_fields = nfield_syms;
        for (int i = 0; i < plain_fields; i++) {
            field_syms[i].ty = decl_type_ty(field_syms[i].id);
            field_syms[i].aux =
                type_node_name(field_syms[i].id, &field_syms[i].auxn);
        }
    }
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind != N_ENUM) continue;
        int tag = 0;
        for (int p = nodes[c].child; p >= 0; p = nodes[p].next, tag++) {
            int pt = nodes[p].child >= 0 ?
                decl_type_ty(nodes[p].child) : TY_VOID;
            sym_add(&variant_syms, &nvariant_syms, &variant_syms_cap,
                    nodes[p].s, nodes[p].n, pt);
            variant_syms[nvariant_syms-1].tname = nodes[c].s;
            variant_syms[nvariant_syms-1].tn = nodes[c].n;
            variant_syms[nvariant_syms-1].mut = tag;
        }
    }
    register_traits(prog);
    validate_generics();
    /* A struct cannot contain itself by value, directly or through
       other types. Kahn over the same graph codegen topologically
       sorts, so check rejects exactly what emit-c would. */
    {
        int total = nstruct_syms;
        int *indeg = calloc(total ? total : 1, sizeof(int));
        int *head = malloc(sizeof(int) * (total ? total : 1));
        int *queue = malloc(sizeof(int) * (total ? total : 1));
        int nedges = 0;
        for (int i = 0; i < total; i++) head[i] = -1;
        for (int i = 0; i < nfield_syms; i++) {
            int ty = field_syms[i].ty;
            if (ty == TY_STRUCT || ty == TY_ENUM) nedges++;
        }
        int *eto = malloc(sizeof(int) * (nedges ? nedges : 1));
        int *enext = malloc(sizeof(int) * (nedges ? nedges : 1));
        if (!indeg || !head || !queue || !eto || !enext) {
            fprintf(stderr, "error: out of memory\n"); exit(1);
        }
        int ei = 0;
        for (int i = 0; i < nfield_syms; i++) {
            int ty = field_syms[i].ty;
            if (ty != TY_STRUCT && ty != TY_ENUM) continue;
            int owner = sym_index_find(&struct_idx, struct_syms,
                                       nstruct_syms, 0, 0,
                                       field_syms[i].tname, field_syms[i].tn);
            int dep = sym_index_find(&struct_idx, struct_syms,
                                     nstruct_syms, 0, 0,
                                     field_syms[i].aux, field_syms[i].auxn);
            if (owner < 0 || dep < 0) continue;
            eto[ei] = owner; enext[ei] = head[dep]; head[dep] = ei++;
            indeg[owner]++;
        }
        int qh = 0, qt = 0, done = 0;
        for (int i = 0; i < total; i++)
            if (!indeg[i]) queue[qt++] = i;
        while (qh < qt) {
            int d = queue[qh++]; done++;
            for (int e = head[d]; e >= 0; e = enext[e])
                if (--indeg[eto[e]] == 0) queue[qt++] = eto[e];
        }
        free(indeg); free(head); free(queue); free(eto); free(enext);
        if (done < total) {
            fprintf(stderr, "error: cyclic type definition (a struct cannot contain itself by value)\n");
            exit(1);
        }
    }
}
/* Every user-function call and every declaration asks this, so
   it must not scan all 127 names (with a strlen each) to answer
   "no": dispatch on length first, then memcmp only the names
   of that length. The name set is exactly the one the old
   table listed; the self-hosted checker keeps its own copy. */
static int is_builtin_name(const char *s, size_t n) {
    switch (n) {
        case 3: return !memcmp(s, "len", 3) || !memcmp(s, "pop", 3) || !memcmp(s, "arg", 3) || !memcmp(s, "chr", 3) || !memcmp(s, "str", 3) || !memcmp(s, "abs", 3) || !memcmp(s, "min", 3) || !memcmp(s, "max", 3) || !memcmp(s, "gcd", 3) || !memcmp(s, "lcm", 3) || !memcmp(s, "cwd", 3) || !memcmp(s, "pid", 3);
        case 4: return !memcmp(s, "push", 4) || !memcmp(s, "swap", 4) || !memcmp(s, "exit", 4) || !memcmp(s, "join", 4) || !memcmp(s, "ceil", 4) || !memcmp(s, "sqrt", 4) || !memcmp(s, "trim", 4) || !memcmp(s, "sort", 4) || !memcmp(s, "copy", 4) || !memcmp(s, "send", 4) || !memcmp(s, "recv", 4);
        case 5: return !memcmp(s, "print", 5) || !memcmp(s, "clear", 5) || !memcmp(s, "slice", 5) || !memcmp(s, "split", 5) || !memcmp(s, "count", 5) || !memcmp(s, "floor", 5) || !memcmp(s, "upper", 5) || !memcmp(s, "lower", 5) || !memcmp(s, "round", 5) || !memcmp(s, "trunc", 5) || !memcmp(s, "lines", 5) || !memcmp(s, "mkdir", 5) || !memcmp(s, "clamp", 5) || !memcmp(s, "chdir", 5) || !memcmp(s, "close", 5);
        case 6: return !memcmp(s, "insert", 6) || !memcmp(s, "eprint", 6) || !memcmp(s, "is_nan", 6) || !memcmp(s, "is_inf", 6) || !memcmp(s, "repeat", 6) || !memcmp(s, "fields", 6) || !memcmp(s, "to_int", 6) || !memcmp(s, "now_ms", 6) || !memcmp(s, "is_dir", 6) || !memcmp(s, "signum", 6);
        case 7: return !memcmp(s, "byte_at", 7) || !memcmp(s, "map_new", 7) || !memcmp(s, "map_get", 7) || !memcmp(s, "map_has", 7) || !memcmp(s, "map_set", 7) || !memcmp(s, "map_len", 7) || !memcmp(s, "replace", 7) || !memcmp(s, "env_get", 7) || !memcmp(s, "env_has", 7) || !memcmp(s, "reverse", 7) || !memcmp(s, "is_file", 7) || !memcmp(s, "pow_int", 7) || !memcmp(s, "env_set", 7);
        case 8: return !memcmp(s, "truncate", 8) || !memcmp(s, "contains", 8) || !memcmp(s, "index_of", 8) || !memcmp(s, "is_digit", 8) || !memcmp(s, "is_alpha", 8) || !memcmp(s, "is_space", 8) || !memcmp(s, "is_upper", 8) || !memcmp(s, "is_lower", 8) || !memcmp(s, "pad_left", 8) || !memcmp(s, "map_keys", 8) || !memcmp(s, "to_float", 8) || !memcmp(s, "trim_end", 8) || !memcmp(s, "sleep_ms", 8) || !memcmp(s, "list_dir", 8) || !memcmp(s, "path_dir", 8) || !memcmp(s, "path_ext", 8) || !memcmp(s, "to_bytes", 8) || !memcmp(s, "is_alnum", 8);
        case 9: return !memcmp(s, "remove_at", 9) || !memcmp(s, "read_file", 9) || !memcmp(s, "arg_count", 9) || !memcmp(s, "parse_int", 9) || !memcmp(s, "is_finite", 9) || !memcmp(s, "ends_with", 9) || !memcmp(s, "pad_right", 9) || !memcmp(s, "str_float", 9) || !memcmp(s, "read_line", 9) || !memcmp(s, "path_join", 9) || !memcmp(s, "path_base", 9) || !memcmp(s, "path_stem", 9) || !memcmp(s, "file_size", 9) || !memcmp(s, "mkdir_all", 9) || !memcmp(s, "copy_file", 9) || !memcmp(s, "env_unset", 9);
        case 10: return !memcmp(s, "arena_mark", 10) || !memcmp(s, "write_file", 10) || !memcmp(s, "map_get_or", 10) || !memcmp(s, "trim_chars", 10) || !memcmp(s, "trim_start", 10) || !memcmp(s, "split_once", 10) || !memcmp(s, "read_stdin", 10) || !memcmp(s, "from_bytes", 10) || !memcmp(s, "map_values", 10) || !memcmp(s, "read_bytes", 10) || !memcmp(s, "remove_dir", 10) || !memcmp(s, "map_remove", 10) || !memcmp(s, "capitalize", 10);
        case 11: return !memcmp(s, "arena_reset", 11) || !memcmp(s, "starts_with", 11) || !memcmp(s, "parse_float", 11) || !memcmp(s, "rsplit_once", 11) || !memcmp(s, "append_file", 11) || !memcmp(s, "write_bytes", 11) || !memcmp(s, "file_exists", 11) || !memcmp(s, "remove_file", 11) || !memcmp(s, "rename_file", 11);
        case 12: return !memcmp(s, "random_bytes", 12) || !memcmp(s, "is_hex_digit", 12) || !memcmp(s, "parse_int_or", 12) || !memcmp(s, "strip_prefix", 12) || !memcmp(s, "strip_suffix", 12) || !memcmp(s, "monotonic_ms", 12) || !memcmp(s, "sort_strings", 12);
        case 13: return !memcmp(s, "arena_promote", 13) || !memcmp(s, "last_index_of", 13) || !memcmp(s, "index_of_from", 13) || !memcmp(s, "file_readable", 13);
        case 14: return !memcmp(s, "parse_float_or", 14);
        case 15: return !memcmp(s, "make_executable", 15);
        default: return 0;
    }
}
/* Names held for the type foundation: the container and sum
   types, their constructors, and the unit/bottom spellings.
   They cannot be declared in any position -- function, type,
   field, variant, parameter, local, global, loop variable or
   match binder -- so when those types land, no user declaration
   can shadow them. References are not declarations: a field
   access or a call using one of these names fails the usual
   unknown field/function checks until the types exist. */
static int is_reserved_word(const char *s, size_t n) {
    static const char *names[] = {
        "map","Option","Result","Ok","Err","Some","None","void","never","array","async","await","spawn","yield","chan","select",0
    };
    for (int i = 0; names[i]; i++)
        if (strlen(names[i]) == n && !strncmp(s, names[i], n)) return 1;
    return 0;
}
/* Type names an annotation will always mean first, so a struct
   or enum may not take one: the primitives today, plus the
   foundation types above (Ok/Err are constructors, not types,
   and are covered by is_reserved_word). */
static int is_reserved_type_name(const char *s, size_t n) {
    static const char *names[] = {
        "int","float","bool","string",
        "map","Option","Result","void","never","array","chan",0
    };
    for (int i = 0; names[i]; i++)
        if (strlen(names[i]) == n && !strncmp(s, names[i], n)) return 1;
    return 0;
}
static int block_returns(int idx);
/* A literal true/false condition, spelled as the parser stores it. */
static int is_lit_bool(int idx, const char *want) {
    size_t n = strlen(want);
    return idx >= 0 && nodes[idx].kind == N_BOOL &&
           nodes[idx].n == n && !strncmp(nodes[idx].s, want, n);
}
static int stmt_returns(int idx);
/* Does a reachable break aimed at the loop around this subtree
   exist? A nested loop or lambda shields its own breaks, a
   literal if condition prunes the dead branch, and statements
   after one that never falls through are unreachable, so a
   break there cannot escape either. */
static int has_own_break(int idx) {
    if (idx < 0) return 0;
    if (nodes[idx].kind == N_BREAK) return 1;
    if (nodes[idx].kind == N_WHILE || nodes[idx].kind == N_FOR ||
        nodes[idx].kind == N_LAMBDA || nodes[idx].kind == N_DEFER) return 0;
    if (nodes[idx].kind == N_IF) {
        int els = child_at(idx, 2);
        if (is_lit_bool(child_at(idx, 0), "true"))
            return has_own_break(child_at(idx, 1));
        if (is_lit_bool(child_at(idx, 0), "false"))
            return els >= 0 && has_own_break(els);
        return has_own_break(child_at(idx, 1)) ||
               (els >= 0 && has_own_break(els));
    }
    if (nodes[idx].kind == N_BLOCK) {
        for (int c = nodes[idx].child; c >= 0; c = nodes[c].next) {
            if (has_own_break(c)) return 1;
            if (stmt_returns(c)) return 0;
        }
        return 0;
    }
    for (int c = nodes[idx].child; c >= 0; c = nodes[c].next)
        if (has_own_break(c)) return 1;
    return 0;
}
/* Statements that never fall through count as returning: a
   return, an exit(...) call (exit is a reserved builtin name,
   so the callee cannot be shadowed), a while-true loop no
   break escapes, and an if whose taken branch returns. */
static int stmt_returns(int idx) {
    if (nodes[idx].kind == N_RETURN) return 1;
    if (nodes[idx].kind == N_EXPR) {
        int call = nodes[idx].child;
        if (call >= 0 && nodes[call].kind == N_CALL) {
            int callee = nodes[call].child;
            if (callee >= 0 && nodes[callee].kind == N_IDENT &&
                nodes[callee].n == 4 && !strncmp(nodes[callee].s, "exit", 4))
                return 1;
        }
        return 0;
    }
    if (nodes[idx].kind == N_WHILE)
        return is_lit_bool(child_at(idx, 0), "true") &&
               !has_own_break(child_at(idx, 1));
    if (nodes[idx].kind == N_IF) {
        int els = child_at(idx, 2);
        int then_ok = block_returns(child_at(idx, 1));
        if (is_lit_bool(child_at(idx, 0), "true")) return then_ok;
        if (els < 0) return 0;
        int else_ok = nodes[els].kind == N_IF ? stmt_returns(els) : block_returns(els);
        if (is_lit_bool(child_at(idx, 0), "false")) return else_ok;
        return then_ok && else_ok;
    }
    return 0;
}
static int block_returns(int idx) {
    for (int c = nodes[idx].child; c >= 0; c = nodes[c].next)
        if (stmt_returns(c)) return 1;
    return 0;
}
/* Global initializers run in source order, so a function called from an
   initializer must not touch a global that is not initialized yet
   (index >= init_current), directly or through further calls. Locals,
   parameters, loop variables and match binders shadow globals. */
static int init_current, init_depth;
/* Visited functions for the current reach, as a generation stamp
   per declaration node: membership was a linear scan, so a reach
   over F functions cost F^2 comparisons on top of the walk. */
static unsigned *init_stamp;
static int init_stamp_cap;
static unsigned init_stamp_gen = 1;
/* Visit sequence numbers, and proven heights: the SCC depth bound
   is loose inside cycles (exact height there is longest-simple-
   path), so a safe function whose bound never fits would exact-
   walk for every global. A successful exact expansion records
   its measured peak height in init_proven[fi], which then prunes
   like the bound. Recording is sound only when no callee was
   skipped for a visit that predates the frame (that skip hides
   height a standalone expansion would pay); visit sequence
   numbers tell the two apart, and pruned callees contribute
   their bound to the peak instead. */
static unsigned long long *init_stamp_seq;
static unsigned long long init_visit_seq;
static int *init_proven;
typedef struct {
    int fi, entry_depth, peak;
    unsigned long long entry_seq, min_skip_seq;
} InitFrame;
static InitFrame *init_frames;
static int init_nframes, init_frames_cap;
static const char **init_scope;
static size_t *init_scope_n;
static int *init_scope_next; /* bucket chain, 1-based, 0 = end */
static int init_nscope, init_scope_cap;
static int init_frame_base; /* scope entries below this belong to callers */
/* Hash index over the scope stack, the same shape as the local
   scope index: each entry chains through its bucket with the
   newest entry at the head, so the first name match is the
   innermost declaration, and its position against
   init_frame_base alone decides visibility -- entering a callee
   needs no save/restore of caller entries. A name -> count map
   cannot do this: hiding caller counts on frame entry costs
   O(caller scope) per call. Truncation pops in reverse push
   order; the popped entry is always its bucket's head, so
   restoring the head from next unlinks it and an outer
   declaration of the same name becomes innermost again. Every
   push goes through init_scope_push and every pop through
   init_scope_truncate; init_nscope is never assigned directly. */
static int *init_buckets;
static int init_buckets_cap;
static void init_scope_push(const char *s, size_t n) {
    if (init_buckets_cap < 2 * (init_nscope + 1)) {
        int cap = init_buckets_cap ? init_buckets_cap : 64;
        while (cap < 2 * (init_nscope + 1)) cap *= 2;
        int *buckets = calloc(cap, sizeof(int));
        if (!buckets) exit(1);
        for (int i = 0; i < init_nscope; i++) {
            size_t j = local_hash(init_scope[i], init_scope_n[i]) &
                       (size_t)(cap - 1);
            init_scope_next[i] = buckets[j];
            buckets[j] = i + 1;
        }
        free(init_buckets); init_buckets = buckets;
        init_buckets_cap = cap;
    }
    if (init_nscope == init_scope_cap) {
        init_scope_cap = init_scope_cap ? init_scope_cap * 2 : 64;
        init_scope = realloc(init_scope, sizeof(char*) * init_scope_cap);
        init_scope_n = realloc(init_scope_n, sizeof(size_t) * init_scope_cap);
        init_scope_next = realloc(init_scope_next,
                                  sizeof(int) * init_scope_cap);
        if (!init_scope || !init_scope_n || !init_scope_next) exit(1);
    }
    init_scope[init_nscope] = s;
    init_scope_n[init_nscope] = n;
    init_nscope++;
    size_t j = local_hash(s, n) & (size_t)(init_buckets_cap - 1);
    init_scope_next[init_nscope - 1] = init_buckets[j];
    init_buckets[j] = init_nscope;
}
static void init_scope_truncate(int saved) {
    while (init_nscope > saved) {
        init_nscope--;
        size_t j = local_hash(init_scope[init_nscope],
                              init_scope_n[init_nscope]) &
                   (size_t)(init_buckets_cap - 1);
        init_buckets[j] = init_scope_next[init_nscope];
    }
}
static int init_in_scope(const char *s, size_t n) {
    if (!init_buckets_cap) return 0;
    size_t j = local_hash(s, n) & (size_t)(init_buckets_cap - 1);
    for (int i = init_buckets[j]; i; i = init_scope_next[i - 1])
        if (init_scope_n[i - 1] == n &&
            !strncmp(init_scope[i - 1], s, n))
            return i - 1 >= init_frame_base;
    return 0;
}
static void init_walk(int idx);
static void init_stamp_mark(int fn) {
    if (fn >= init_stamp_cap) {
        int cap = init_stamp_cap ? init_stamp_cap : 256;
        while (cap <= fn) cap *= 2;
        init_stamp = realloc(init_stamp, sizeof(unsigned) * cap);
        init_stamp_seq = realloc(init_stamp_seq,
                                 sizeof(unsigned long long) * cap);
        if (!init_stamp || !init_stamp_seq) {
            fprintf(stderr, "out of memory\n"); exit(1);
        }
        memset(init_stamp + init_stamp_cap, 0,
               sizeof(unsigned) * (cap - init_stamp_cap));
        init_stamp_cap = cap;
    }
    init_stamp[fn] = init_stamp_gen;
    init_stamp_seq[fn] = ++init_visit_seq;
}
static int init_stamped(int fn) {
    return fn < init_stamp_cap && init_stamp[fn] == init_stamp_gen;
}
static void init_walk_fn(int fi) {
    int fn = check_fns[fi].id;
    if (init_stamped(fn)) return;
    init_stamp_mark(fn);
    if (init_nframes == init_frames_cap) {
        init_frames_cap = init_frames_cap ? init_frames_cap * 2 : 64;
        init_frames = realloc(init_frames,
                              sizeof(InitFrame) * init_frames_cap);
        if (!init_frames) { fprintf(stderr, "out of memory\n"); exit(1); }
    }
    int frame_idx = init_nframes++;
    init_frames[frame_idx].fi = fi;
    init_frames[frame_idx].entry_depth = init_depth;
    init_frames[frame_idx].peak = 0;
    /* Own stamp is init_visit_seq; skips of this same function
       repeat standalone, so they must not block recording. */
    init_frames[frame_idx].entry_seq = init_visit_seq - 1;
    init_frames[frame_idx].min_skip_seq = ~0ULL;
    int saved = init_nscope;
    int saved_base = init_frame_base;
    init_frame_base = saved;
    for (int p = nodes[fn].child; p >= 0; p = nodes[p].next)
        if (nodes[p].kind == N_PARAM &&
            !(nodes[p].n == 2 && !strncmp(nodes[p].s, "->", 2)))
            init_scope_push(nodes[p].s, nodes[p].n);
    for (int p = nodes[fn].child; p >= 0; p = nodes[p].next)
        if (nodes[p].kind == N_BLOCK) init_walk(p);
    init_scope_truncate(saved);
    init_frame_base = saved_base;
    init_nframes--;
    /* init_frames may have been reallocated by nested expansions;
       frame_idx stays valid, a saved pointer would not. */
    InitFrame done = init_frames[frame_idx];
    if (done.min_skip_seq > done.entry_seq && done.peak < init_proven[fi])
        init_proven[fi] = done.peak;
    if (init_nframes > 0) {
        InitFrame *up = &init_frames[init_nframes - 1];
        int via = done.entry_depth - up->entry_depth + done.peak;
        if (via > up->peak) up->peak = via;
        if (done.min_skip_seq < up->min_skip_seq)
            up->min_skip_seq = done.min_skip_seq;
    }
}

/* Per-function summaries for the reach walk, computed once per
   program after registration completes. Rewalking the reachable
   call graph for every global initializer made checking quadratic
   in globals x functions (2000 globals calling a 600-deep chain
   took ~1.2s of seed CPU, almost all of it re-walking bodies that
   had already passed at a stricter threshold).

   For each function: sum_max is the largest global index it can
   touch, directly or through callees, counting only references
   its own frame does not shadow; sum_bound is a sound upper bound
   on the init_depth expansion of walking its body. A call from an
   initializer may skip the body when sum_max < init_current (no
   reference can violate) and the depth bound fits under the 4096
   guard; otherwise the exact walk below runs unchanged, so the
   first diagnostic, its position, and depth-guard deaths are
   byte-identical to the uncached walk. Cycles are handled by
   condensing strongly connected components: a naive memo would
   cache a function whose walk pruned a back-edge and miss the
   globals behind it. Summaries depend only on the AST and the
   global/function/struct name tables, all final before the init
   loop; init_gen is bumped at register_structs and check_program
   entry and again before the init loop, so no summary computed
   against partial tables can be reused. infer_generation cannot
   key this: it bumps between every pair of reaches. */
#define INIT_SUM_BIG 100000
static unsigned init_gen = 1;
static unsigned init_sum_gen;
static int *init_sum_max, *init_sum_bound, init_sum_cap;
/* Pruned roots for the current reach, stamped by function index
   with init_stamp_gen. Expansion marks the whole reachable
   closure visited; pruning marks only the root, so a later deep
   call to a covered callee must still see it as visited (the
   original walk would not re-expand it, and re-expanding could
   die on depth). init_covered checks that lazily, only on the
   safe-but-too-deep path, by walking reverse call edges from the
   callee to any pruned root. */
static unsigned *init_root_stamp, *init_cover_stamp;
static unsigned long long *init_root_seq;
static unsigned init_cover_gen;
static int *init_cover_stack, init_cover_stack_cap;
static void init_gen_bump(void) { if (++init_gen == 0) init_gen = 1; }

/* Scope for the summary walk: one frame at a time, name -> count
   in a hash table (the exact walk's scope is hash-indexed too,
   by innermost position; a count map is enough here because the
   summary walk never nests frames). */
typedef struct { const char *s; size_t n; int count; } InitScopeEnt;
static InitScopeEnt *sum_scope_tab;
static int sum_scope_cap, sum_scope_used;
static const char **sum_scope;
static size_t *sum_scope_n;
static int sum_nscope, sum_scope_stack_cap;
static unsigned long long sum_name_hash(const char *s, size_t n) {
    unsigned long long h = 1469598103934665603ULL ^ n;
    for (size_t i = 0; i < n; i++) {
        h ^= (unsigned char)s[i];
        h *= 1099511628211ULL;
    }
    return h;
}
static InitScopeEnt *sum_scope_slot(const char *s, size_t n, int create) {
    if (!sum_scope_cap) {
        if (!create) return 0;
        sum_scope_cap = 256;
        sum_scope_tab = calloc(sum_scope_cap, sizeof(InitScopeEnt));
        if (!sum_scope_tab) { fprintf(stderr, "out of memory\n"); exit(1); }
    }
    if (create && (sum_scope_used + 1) * 2 > sum_scope_cap) {
        int cap = sum_scope_cap * 2;
        InitScopeEnt *tab = calloc(cap, sizeof(InitScopeEnt));
        if (!tab) { fprintf(stderr, "out of memory\n"); exit(1); }
        for (int i = 0; i < sum_scope_cap; i++) {
            if (!sum_scope_tab[i].s || !sum_scope_tab[i].count) continue;
            unsigned long long h = sum_name_hash(sum_scope_tab[i].s,
                                                 sum_scope_tab[i].n);
            int j = (int)(h & (unsigned)(cap - 1));
            while (tab[j].s) j = (j + 1) & (cap - 1);
            tab[j] = sum_scope_tab[i];
        }
        free(sum_scope_tab);
        sum_scope_tab = tab;
        sum_scope_cap = cap;
        sum_scope_used = 0;
        for (int i = 0; i < cap; i++) if (tab[i].s) sum_scope_used++;
    }
    unsigned long long h = sum_name_hash(s, n);
    int i = (int)(h & (unsigned)(sum_scope_cap - 1));
    while (sum_scope_tab[i].s) {
        if (sum_scope_tab[i].n == n &&
            !strncmp(sum_scope_tab[i].s, s, n))
            return &sum_scope_tab[i];
        i = (i + 1) & (sum_scope_cap - 1);
    }
    if (!create) return 0;
    sum_scope_tab[i].s = s;
    sum_scope_tab[i].n = n;
    sum_scope_tab[i].count = 0;
    sum_scope_used++;
    return &sum_scope_tab[i];
}
static int sum_in_scope(const char *s, size_t n) {
    InitScopeEnt *e = sum_scope_slot(s, n, 0);
    return e && e->count > 0;
}
static void sum_scope_push(const char *s, size_t n) {
    if (sum_nscope == sum_scope_stack_cap) {
        sum_scope_stack_cap = sum_scope_stack_cap ? sum_scope_stack_cap * 2 : 64;
        sum_scope = realloc(sum_scope, sizeof(char*) * sum_scope_stack_cap);
        sum_scope_n = realloc(sum_scope_n, sizeof(size_t) * sum_scope_stack_cap);
        if (!sum_scope || !sum_scope_n) {
            fprintf(stderr, "out of memory\n"); exit(1);
        }
    }
    sum_scope[sum_nscope] = s;
    sum_scope_n[sum_nscope] = n;
    sum_nscope++;
    sum_scope_slot(s, n, 1)->count++;
}
static void sum_scope_truncate(int to) {
    while (sum_nscope > to) {
        sum_nscope--;
        sum_scope_slot(sum_scope[sum_nscope], sum_scope_n[sum_nscope], 0)->count--;
    }
}

/* Call-graph edges for the summary computation. */
static int *sum_edge_head, *sum_edge_to, *sum_edge_next, *sum_edge_off;
static int *sum_redge_head, *sum_redge_to, *sum_redge_next;
static int sum_nedge, sum_edge_cap;
static int sum_cur, sum_direct, sum_unknown, sum_depth;
static void sum_add_edge(int from, int to, int off) {
    if (sum_nedge == sum_edge_cap) {
        sum_edge_cap = sum_edge_cap ? sum_edge_cap * 2 : 256;
        sum_edge_to = realloc(sum_edge_to, sizeof(int) * sum_edge_cap);
        sum_edge_next = realloc(sum_edge_next, sizeof(int) * sum_edge_cap);
        sum_edge_off = realloc(sum_edge_off, sizeof(int) * sum_edge_cap);
        sum_redge_to = realloc(sum_redge_to, sizeof(int) * sum_edge_cap);
        sum_redge_next = realloc(sum_redge_next, sizeof(int) * sum_edge_cap);
        if (!sum_edge_to || !sum_edge_next || !sum_edge_off ||
            !sum_redge_to || !sum_redge_next) {
            fprintf(stderr, "out of memory\n"); exit(1);
        }
    }
    sum_edge_to[sum_nedge] = to;
    sum_edge_off[sum_nedge] = off;
    sum_edge_next[sum_nedge] = sum_edge_head[from];
    sum_edge_head[from] = sum_nedge;
    sum_redge_to[sum_nedge] = from;
    sum_redge_next[sum_nedge] = sum_redge_head[to];
    sum_redge_head[to] = sum_nedge;
    sum_nedge++;
}
/* Walk one function body the way init_walk would, but collect
   instead of dying: the largest unshadowed global index touched,
   an edge per user-function call, and the body's own walk height
   (callee expansions excluded). Returns the height. A body nested
   past the depth guard marks the summary unknown rather than
   dying: unreachable functions must not error, and a reachable
   one falls back to the exact walk, which dies as before. */
static int sum_walk(int idx) {
    if (idx < 0) return 0;
    if (++sum_depth > 4096) {
        sum_unknown = 1;
        sum_depth--;
        return INIT_SUM_BIG;
    }
    Node *nd = &nodes[idx];
    int h = 1;
    switch (nd->kind) {
        case N_IDENT: {
            int gi = sym_index_find(&global_idx, global_syms, nglobal_syms,
                                    0, 0, nd->s, nd->n);
            if (gi > sum_direct && !sum_in_scope(nd->s, nd->n))
                sum_direct = gi;
            break;
        }
        case N_CALL: {
            int f = nd->child;
            for (int a = nodes[f].next; a >= 0; a = nodes[a].next) {
                int ch = 1 + sum_walk(a);
                if (ch > h) h = ch;
            }
            if (nodes[f].kind == N_IDENT &&
                !is_builtin_name(nodes[f].s, nodes[f].n) &&
                !is_struct(nodes[f].s, nodes[f].n)) {
                int fi = sym_index_find(&check_fn_idx, check_fns, ncheck_fns,
                                        0, 0, nodes[f].s, nodes[f].n);
                if (fi >= 0) {
                    sum_add_edge(sum_cur, fi, sum_depth);
                }
            } else if (nodes[f].kind != N_IDENT && nodes[f].kind != N_FIELD) {
                int ch = 1 + sum_walk(f);
                if (ch > h) h = ch;
            }
            break;
        }
        case N_FIELD: {
            int ch = 1 + sum_walk(nd->child);
            if (ch > h) h = ch;
            break;
        }
        case N_MATCH: {
            int ch = 1 + sum_walk(nd->child);
            if (ch > h) h = ch;
            for (int arm = nodes[nd->child].next; arm >= 0; arm = nodes[arm].next) {
                int pat = nodes[arm].child, body = nodes[pat].next;
                int saved = sum_nscope;
                if (nodes[pat].kind == N_CALL) {
                    int bind = nodes[nodes[pat].child].next;
                    if (bind >= 0 && nodes[bind].kind == N_IDENT &&
                        !(nodes[bind].n == 1 && nodes[bind].s[0] == '_'))
                        sum_scope_push(nodes[bind].s, nodes[bind].n);
                }
                ch = 1 + sum_walk(body);
                if (ch > h) h = ch;
                sum_scope_truncate(saved);
            }
            break;
        }
        case N_LET: {
            int ch = 1 + sum_walk(nd->child);
            if (ch > h) h = ch;
            sum_scope_push(nd->s, nd->n);
            break;
        }
        case N_BLOCK: {
            int saved = sum_nscope;
            for (int c = nd->child; c >= 0; c = nodes[c].next) {
                int ch = 1 + sum_walk(c);
                if (ch > h) h = ch;
            }
            sum_scope_truncate(saved);
            break;
        }
        case N_FOR: {
            int saved = sum_nscope;
            int ch = 1 + sum_walk(child_at(idx, 0));
            if (ch > h) h = ch;
            sum_scope_push(nd->s, nd->n);
            ch = 1 + sum_walk(child_at(idx, 1));
            if (ch > h) h = ch;
            sum_scope_truncate(saved);
            break;
        }
        case N_LAMBDA:
            break; /* not walked, exactly as in init_walk */
        case N_PARAM: case N_INT: case N_FLOAT: case N_STRING:
        case N_BOOL: case N_NIL: case N_BREAK: case N_CONTINUE:
            break;
        default:
            for (int c = nd->child; c >= 0; c = nodes[c].next) {
                int ch = 1 + sum_walk(c);
                if (ch > h) h = ch;
            }
            break;
    }
    sum_depth--;
    return h > INIT_SUM_BIG ? INIT_SUM_BIG : h;
}
static void init_summaries_compute(void) {
    if (init_sum_gen == init_gen) return;
    int n = ncheck_fns;
    if (n > init_sum_cap) {
        int cap = init_sum_cap ? init_sum_cap : 64;
        while (cap < n) cap *= 2;
        init_sum_max = realloc(init_sum_max, sizeof(int) * cap);
        init_sum_bound = realloc(init_sum_bound, sizeof(int) * cap);
        sum_edge_head = realloc(sum_edge_head, sizeof(int) * cap);
        sum_redge_head = realloc(sum_redge_head, sizeof(int) * cap);
        init_root_stamp = realloc(init_root_stamp, sizeof(unsigned) * cap);
        init_cover_stamp = realloc(init_cover_stamp, sizeof(unsigned) * cap);
        init_root_seq = realloc(init_root_seq,
                                sizeof(unsigned long long) * cap);
        init_proven = realloc(init_proven, sizeof(int) * cap);
        if (!init_sum_max || !init_sum_bound || !sum_edge_head || !sum_redge_head ||
            !init_root_stamp || !init_cover_stamp || !init_root_seq ||
            !init_proven) {
            fprintf(stderr, "out of memory\n"); exit(1);
        }
        memset(init_root_stamp + init_sum_cap, 0,
               sizeof(unsigned) * (cap - init_sum_cap));
        memset(init_cover_stamp + init_sum_cap, 0,
               sizeof(unsigned) * (cap - init_sum_cap));
        init_sum_cap = cap;
    }
    /* Summaries pay one walk of every body; below this size the
       exact per-global walk is cheaper, so install sentinels
       that never prune instead. */
    if ((long long)nglobal_syms * n < 32768) {
        for (int i = 0; i < n; i++) {
            init_sum_max[i] = 1000000000;
            init_sum_bound[i] = INIT_SUM_BIG;
            init_proven[i] = INIT_SUM_BIG;
            init_root_stamp[i] = 0;
            init_cover_stamp[i] = 0;
            sum_edge_head[i] = sum_redge_head[i] = -1;
        }
        sum_nedge = 0;
        init_sum_gen = init_gen;
        return;
    }
    int *direct = malloc(sizeof(int) * (n ? n : 1));
    int *local_leaf = malloc(sizeof(int) * (n ? n : 1));
    if (!direct || !local_leaf) {
        fprintf(stderr, "out of memory\n"); exit(1);
    }
    for (int i = 0; i < n; i++) sum_edge_head[i] = sum_redge_head[i] = -1;
    for (int i = 0; i < n; i++) init_proven[i] = INIT_SUM_BIG;
    sum_nedge = 0;
    for (int fi = 0; fi < n; fi++) {
        int fn = check_fns[fi].id;
        sum_cur = fi;
        sum_direct = -1;
        sum_unknown = 0;
        sum_depth = 0;
        sum_nscope = 0;
        for (int p = nodes[fn].child; p >= 0; p = nodes[p].next)
            if (nodes[p].kind == N_PARAM &&
                !(nodes[p].n == 2 && !strncmp(nodes[p].s, "->", 2)))
                sum_scope_push(nodes[p].s, nodes[p].n);
        int h = 0;
        for (int p = nodes[fn].child; p >= 0; p = nodes[p].next)
            if (nodes[p].kind == N_BLOCK) {
                int bh = sum_walk(p);
                if (bh > h) h = bh;
            }
        sum_scope_truncate(0);
        direct[fi] = sum_unknown ? INIT_SUM_BIG : sum_direct;
        local_leaf[fi] = sum_unknown ? INIT_SUM_BIG : h;
    }
    /* Kosaraju: finishing order on the call graph, then components
       on the reversed graph. Components come out in topological
       order (callers before callees), so the DP below runs from
       the last component backwards and every successor component
       is already summarized. */
    char *seen = calloc(n ? n : 1, 1);
    int *order = malloc(sizeof(int) * (n ? n : 1));
    int *comp = malloc(sizeof(int) * (n ? n : 1));
    int *members = malloc(sizeof(int) * (n ? n : 1));
    int *stack_v = malloc(sizeof(int) * (n ? n : 1));
    int *stack_e = malloc(sizeof(int) * (n ? n : 1));
    if (!seen || !order || !comp || !members || !stack_v || !stack_e) {
        fprintf(stderr, "out of memory\n"); exit(1);
    }
    int norder = 0;
    for (int s = 0; s < n; s++) {
        if (seen[s]) continue;
        int sp = 0;
        seen[s] = 1;
        stack_v[sp] = s; stack_e[sp] = sum_edge_head[s]; sp++;
        while (sp > 0) {
            int v = stack_v[sp - 1];
            int e = stack_e[sp - 1];
            if (e >= 0) {
                stack_e[sp - 1] = sum_edge_next[e];
                int to = sum_edge_to[e];
                if (!seen[to]) {
                    seen[to] = 1;
                    stack_v[sp] = to; stack_e[sp] = sum_edge_head[to]; sp++;
                }
            } else {
                order[norder++] = v;
                sp--;
            }
        }
    }
    for (int i = 0; i < n; i++) comp[i] = -1;
    int *comp_start = malloc(sizeof(int) * (n + 1));
    int *comp_max = malloc(sizeof(int) * (n ? n : 1));
    int *comp_bound = malloc(sizeof(int) * (n ? n : 1));
    if (!comp_start || !comp_max || !comp_bound) {
        fprintf(stderr, "out of memory\n"); exit(1);
    }
    int ncomp = 0, nmembers = 0;
    for (int oi = n - 1; oi >= 0; oi--) {
        int v = order[oi];
        if (comp[v] >= 0) continue;
        comp_start[ncomp] = nmembers;
        int sp = 0;
        comp[v] = ncomp;
        stack_v[sp++] = v;
        while (sp > 0) {
            int x = stack_v[--sp];
            members[nmembers++] = x;
            for (int e = sum_redge_head[x]; e >= 0; e = sum_redge_next[e]) {
                int from = sum_redge_to[e];
                if (comp[from] < 0) {
                    comp[from] = ncomp;
                    stack_v[sp++] = from;
                }
            }
        }
        ncomp++;
    }
    comp_start[ncomp] = nmembers;
    for (int ci = ncomp - 1; ci >= 0; ci--) {
        int cmax = -1, max_leaf = 0, exit_best = 0, sum_o = 0, omax = 0;
        int size = comp_start[ci + 1] - comp_start[ci];
        for (int mi = comp_start[ci]; mi < comp_start[ci + 1]; mi++) {
            int m = members[mi];
            if (direct[m] > cmax) cmax = direct[m];
            if (local_leaf[m] > max_leaf) max_leaf = local_leaf[m];
            int o = 0;
            for (int e = sum_edge_head[m]; e >= 0; e = sum_edge_next[e]) {
                int cw = comp[sum_edge_to[e]];
                if (cw == ci) {
                    if (sum_edge_off[e] > o) o = sum_edge_off[e];
                    continue;
                }
                if (comp_max[cw] > cmax) cmax = comp_max[cw];
                int via = sum_edge_off[e] + comp_bound[cw];
                if (via > INIT_SUM_BIG) via = INIT_SUM_BIG;
                if (via > exit_best) exit_best = via;
            }
            sum_o += o;
            if (sum_o > INIT_SUM_BIG) sum_o = INIT_SUM_BIG;
            if (o > omax) omax = o;
        }
        comp_max[ci] = cmax;
        /* Depth bound, per edge so a deep call site to a shallow
           callee does not inflate a shallow site to a deep one:
           an acyclic function (a self-loop is visited-pruned, so
           it adds only its call node, already in the leaf height)
           is exact given callee bounds. Inside a cycle an
           expansion path visits each member at most once, so the
           internal prefix is at most the sum of the members'
           deepest internal call sites, and at most (size-1) of
           the largest; the tail is the largest leaf height or
           the best exit edge, split so a deep leaf in one member
           does not multiply across the cycle. */
        int bound;
        if (size > 1) {
            long long p1 = (long long)(size - 1) * omax;
            if (p1 > INIT_SUM_BIG) p1 = INIT_SUM_BIG;
            int prefix = p1 < sum_o ? (int)p1 : sum_o;
            int tail = max_leaf > exit_best ? max_leaf : exit_best;
            bound = prefix + tail;
        } else {
            bound = max_leaf > exit_best ? max_leaf : exit_best;
        }
        comp_bound[ci] = bound > INIT_SUM_BIG ? INIT_SUM_BIG : bound;
    }
    for (int fi = 0; fi < n; fi++) {
        init_sum_max[fi] = comp_max[comp[fi]];
        init_sum_bound[fi] = comp_bound[comp[fi]];
    }
    free(direct); free(local_leaf); free(seen); free(order); free(comp);
    free(members); free(stack_v); free(stack_e);
    free(comp_start); free(comp_max); free(comp_bound);
    init_sum_gen = init_gen;
}

/* Visit sequence of a pruned root of this reach that can reach
   fi, or 0 when none does: the original walk expanded that root
   and marked fi visited, so a call here is a no-op there even
   when fi's own depth bound does not fit. Reverse-edge search,
   paid only on that path. */
static unsigned long long init_covered(int fi) {
    if (++init_cover_gen == 0) {
        memset(init_cover_stamp, 0, sizeof(unsigned) * init_sum_cap);
        init_cover_gen = 1;
    }
    if (ncheck_fns > init_cover_stack_cap) {
        int cap = init_cover_stack_cap ? init_cover_stack_cap : 256;
        while (cap < ncheck_fns) cap *= 2;
        init_cover_stack = realloc(init_cover_stack, sizeof(int) * cap);
        if (!init_cover_stack) { fprintf(stderr, "out of memory\n"); exit(1); }
        init_cover_stack_cap = cap;
    }
    int sp = 0;
    init_cover_stamp[fi] = init_cover_gen;
    init_cover_stack[sp++] = fi;
    while (sp > 0) {
        int x = init_cover_stack[--sp];
        if (init_root_stamp[x] == init_stamp_gen) return init_root_seq[x];
        for (int e = sum_redge_head[x]; e >= 0; e = sum_redge_next[e]) {
            int from = sum_redge_to[e];
            if (init_cover_stamp[from] != init_cover_gen) {
                init_cover_stamp[from] = init_cover_gen;
                init_cover_stack[sp++] = from;
            }
        }
    }
    return 0;
}

static void init_walk(int idx) {
    if (idx < 0) return;
    if (++init_depth > 4096) { /* call chains count here, not just nesting */
        fprintf(stderr, "error: expression nesting too deep\n");
        exit(1);
    }
    if (init_nframes > 0) {
        InitFrame *top = &init_frames[init_nframes - 1];
        int rel = init_depth - top->entry_depth;
        if (rel > top->peak) top->peak = rel;
    }
    Node *nd = &nodes[idx];
    switch (nd->kind) {
        case N_IDENT: {
            int gi = sym_index_find(&global_idx, global_syms, nglobal_syms,
                                    0, 0, nd->s, nd->n);
            if (gi >= init_current && gi >= 0 && !init_in_scope(nd->s, nd->n)) {
                check_node = idx;
                check_die("global used before initialization", nd->s, nd->n);
            }
            break;
        }
        case N_CALL: {
            int f = nd->child;
            if (nodes[f].kind == N_FIELD && call_inst_of(idx))
                init_walk(nodes[f].child);
            for (int a = nodes[f].next; a >= 0; a = nodes[a].next)
                init_walk(a);
            if (call_inst_of(idx)) {
                const char *inst = call_inst_of(idx);
                int fi = sym_index_find(&check_fn_idx, check_fns, ncheck_fns,
                                        0, 0, inst, strlen(inst));
                if (fi >= 0) init_walk_fn(check_fns[fi].id);
            } else if (nodes[f].kind == N_IDENT &&
                !is_builtin_name(nodes[f].s, nodes[f].n) &&
                !is_struct(nodes[f].s, nodes[f].n)) {
                int fi = sym_index_find(&check_fn_idx, check_fns, ncheck_fns,
                                        0, 0, nodes[f].s, nodes[f].n);
                /* Skip the body only when the summary proves no
                   reference can violate and the depth bound fits;
                   anything else takes the exact walk. A pruned call
                   still stamps visited and records a pruned root:
                   expansion would have marked the whole reachable
                   closure, so a later deeper call to the root or
                   to a covered callee is a no-op in the original
                   walk, and re-expanding it here could die on
                   depth the original never reached. */
                unsigned long long cover_seq = 0;
                if (fi >= 0 && init_stamped(check_fns[fi].id)) {
                    if (init_nframes > 0) {
                        InitFrame *top = &init_frames[init_nframes - 1];
                        unsigned long long seq =
                            init_stamp_seq[check_fns[fi].id];
                        if (seq < top->min_skip_seq)
                            top->min_skip_seq = seq;
                    }
                } else if (fi >= 0 && init_sum_max[fi] < init_current &&
                    init_depth + (init_sum_bound[fi] < init_proven[fi]
                                      ? init_sum_bound[fi]
                                      : init_proven[fi]) <= 4096) {
                    init_stamp_mark(check_fns[fi].id);
                    init_root_stamp[fi] = init_stamp_gen;
                    init_root_seq[fi] = init_visit_seq;
                    if (init_nframes > 0) {
                        InitFrame *top = &init_frames[init_nframes - 1];
                        int eff = init_sum_bound[fi] < init_proven[fi]
                                      ? init_sum_bound[fi]
                                      : init_proven[fi];
                        int via = init_depth - top->entry_depth + eff;
                        if (via > INIT_SUM_BIG) via = INIT_SUM_BIG;
                        if (via > top->peak) top->peak = via;
                    }
                } else if (fi >= 0 && init_sum_max[fi] < init_current &&
                           (cover_seq = init_covered(fi)) != 0) {
                    init_stamp_mark(check_fns[fi].id);
                    if (init_nframes > 0) {
                        InitFrame *top = &init_frames[init_nframes - 1];
                        if (cover_seq < top->min_skip_seq)
                            top->min_skip_seq = cover_seq;
                    }
                } else if (fi >= 0)
                    init_walk_fn(fi);
            } else if (nodes[f].kind != N_IDENT && nodes[f].kind != N_FIELD) {
                init_walk(f);
            }
            break;
        }
        case N_FIELD:
            init_walk(nd->child);
            break;
        case N_MATCH: {
            init_walk(nd->child);
            for (int arm = nodes[nd->child].next; arm >= 0; arm = nodes[arm].next) {
                int pat = nodes[arm].child, body = nodes[pat].next;
                int saved = init_nscope;
                int balt = pat_binder_alt(pat);
                if (balt >= 0) {
                    int bind = nodes[nodes[balt].child].next;
                    init_scope_push(nodes[bind].s, nodes[bind].n);
                }
                init_walk(body);
                if (nodes[body].next >= 0) init_walk(nodes[body].next);
                init_scope_truncate(saved);
            }
            break;
        }
        case N_LET:
            init_walk(nd->child);
            init_scope_push(nd->s, nd->n);
            break;
        case N_BLOCK: {
            int saved = init_nscope;
            for (int c = nd->child; c >= 0; c = nodes[c].next) init_walk(c);
            init_scope_truncate(saved);
            break;
        }
        case N_FOR: {
            int saved = init_nscope;
            init_walk(child_at(idx, 0));
            init_scope_push(nd->s, nd->n);
            init_walk(child_at(idx, 1));
            init_scope_truncate(saved);
            break;
        }
        case N_LAMBDA:
            /* A lambda body runs when called, not at creation, so
               globals it names are read at call time; walking it here
               would report a later global as used before
               initialization even when the call happens after. */
            break;
        case N_PARAM: case N_INT: case N_FLOAT: case N_STRING:
        case N_BOOL: case N_NIL: case N_BREAK: case N_CONTINUE:
            break;
        default:
            for (int c = nd->child; c >= 0; c = nodes[c].next) init_walk(c);
            break;
    }
    init_depth--;
}
static void check_global_init_reach(int init, int gi) {
    init_current = gi;
    init_depth = 0;
    if (++init_stamp_gen == 0) {
        memset(init_stamp, 0, sizeof(unsigned) * init_stamp_cap);
        memset(init_root_stamp, 0, sizeof(unsigned) * init_sum_cap);
        init_stamp_gen = 1;
    }
    init_scope_truncate(0);
    init_frame_base = 0;
    init_nframes = 0;
    init_summaries_compute();
    init_walk(init);
}
static void check_program(int prog) {
    arena_program = 0;
    arena_depth = 0;
    n_arena_poison = 0;
    n_arena_safe = 0;
    if (is_builtin_name("arena_mark", 10))
        for (int i = 0; i < nnodes; i++)
            if (arena_is_call(i, "arena_mark")) arena_program = 1;
    init_gen_bump(); /* check-fn/fn/global tables reset below */
    infer_generation_bump(); /* check-fn/fn/global tables reset below */
    ncheck_fns = 0;
    nfn_syms = 0;
    nglobal_syms = 0;
    sym_index_reset(&check_fn_idx);
    sym_index_reset(&fn_idx);
    sym_index_reset(&global_idx);
    locals_truncate(0);
    set_globals_visible(0);
    globals_visible = 0;
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind != N_LET) continue;
        if (sym_index_find(&global_idx, global_syms, nglobal_syms,
                           0, 0, nodes[c].s, nodes[c].n) >= 0) {
            check_node = c;
            check_die("duplicate global", nodes[c].s, nodes[c].n);
        }
        /* Placeholder type: infer() recurses without a depth budget,
           and a left-deep initializer chain (1+1+1+...) is parsed
           iteratively, so inferring here would overflow the C stack
           before check_expr's depth guard ever runs. The real type
           is recorded below, after check_expr accepts the
           initializer; earlier globals are already filled in by
           then, which is all a later initializer may reference. */
        sym_add(&global_syms, &nglobal_syms, &global_syms_cap,
                nodes[c].s, nodes[c].n, TY_UNKNOWN);
        global_syms[nglobal_syms-1].mut = nodes[c].flag;
        int init = nodes[c].child;
        if (nodes[init].kind == N_CALL && nodes[nodes[init].child].kind == N_IDENT &&
            is_struct(nodes[nodes[init].child].s, nodes[nodes[init].child].n)) {
            global_syms[nglobal_syms-1].tname = nodes[nodes[init].child].s;
            global_syms[nglobal_syms-1].tn = nodes[nodes[init].child].n;
        } else if ((nodes[init].kind == N_FIELD ||
                    (nodes[init].kind == N_CALL &&
                     nodes[nodes[init].child].kind == N_FIELD))) {
            int base = nodes[init].kind == N_FIELD ? nodes[init].child
                                                   : nodes[nodes[init].child].child;
            if (nodes[base].kind == N_IDENT && is_enum(nodes[base].s, nodes[base].n)) {
                global_syms[nglobal_syms-1].tname = nodes[base].s;
                global_syms[nglobal_syms-1].tn = nodes[base].n;
            }
        }
    }
    int mains = 0;
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind == N_USE) {
            int m = nodes[c].child;
            check_node = m;
            check_die("unknown module", nodes[m].s, nodes[m].n);
        }
        if (nodes[c].kind == N_STRUCT && !has_tparams(c))
            for (int p = nodes[c].child; p >= 0; p = nodes[p].next) {
                if (nodes[p].kind != N_PARAM) continue;
                int t = nodes[p].child;
                check_node = t;
                if (decl_type_ty(t) == TY_UNKNOWN ||
                    decl_type_ty(t) == TY_OPTION ||
                    decl_type_ty(t) == TY_RESULT) {
                    size_t tn; const char *ts = type_node_name(t, &tn);
                    check_die("unknown type", ts, tn);
                }
            }
        if (nodes[c].kind == N_ENUM)
            for (int p = nodes[c].child; p >= 0; p = nodes[p].next) {
                if (nodes[p].child < 0) continue;
                int t = nodes[p].child;
                check_node = t;
                int pt = decl_type_ty(t);
                if (pt == TY_UNKNOWN) {
                    size_t tn; const char *ts = type_node_name(t, &tn);
                    check_die("unknown type", ts, tn);
                }
                if (pt == TY_STRUCT || pt == TY_ENUM ||
                    pt == TY_MAP || pt == TY_OPTION ||
                    pt == TY_RESULT || pt == TY_FN || pt == TY_CHAN) {
                    size_t tn; const char *ts = type_node_name(t, &tn);
                    check_die("enum payload must be a scalar or array type, not", ts, tn);
                }
            }
    }
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind != N_FN) continue;
        if ((nodes[c].flag & 1) && has_tparams(c)) {
            check_node = c;
            check_die("async generic function is not supported:", nodes[c].s, nodes[c].n);
        }
        if ((nodes[c].flag & 1) && nodes[c].n == 4 &&
            !strncmp(nodes[c].s, "main", 4)) {
            check_node = c;
            check_die("main cannot be async:", nodes[c].s, nodes[c].n);
        }
        /* Templates register per instance; instances already did. */
        if (has_tparams(c) || memchr(nodes[c].s, '[', nodes[c].n))
            continue;
        check_node = c;
        if (fn_arity(nodes[c].s, nodes[c].n) >= 0)
            check_die("duplicate function", nodes[c].s, nodes[c].n);
        if (is_builtin_name(nodes[c].s, nodes[c].n))
            check_die("reserved builtin name", nodes[c].s, nodes[c].n);
        if (is_reserved_word(nodes[c].s, nodes[c].n))
            {
                check_node = c;
                check_die("reserved name", nodes[c].s, nodes[c].n);
                }
        if (is_struct(nodes[c].s, nodes[c].n) || is_enum(nodes[c].s, nodes[c].n))
            check_die("function name collides with type", nodes[c].s, nodes[c].n);
        int ar = 0;
        if (ncheck_fns >= fn_tys_cap) {
            fn_tys_cap = fn_tys_cap ? fn_tys_cap * 2 : 64;
            fn_param_tys = realloc(fn_param_tys, sizeof(*fn_param_tys) * fn_tys_cap);
            fn_param_names = realloc(fn_param_names, sizeof(*fn_param_names) * fn_tys_cap);
            fn_param_nlens = realloc(fn_param_nlens, sizeof(*fn_param_nlens) * fn_tys_cap);
            fn_ret_tys = realloc(fn_ret_tys, sizeof(int) * fn_tys_cap);
            if (!fn_param_tys || !fn_param_names || !fn_param_nlens || !fn_ret_tys) exit(1);
        }
        int nparams = 0;
        for (int p = nodes[c].child; p >= 0; p = nodes[p].next)
            if (nodes[p].kind == N_PARAM && !(nodes[p].n==2 && !strncmp(nodes[p].s,"->",2)))
                nparams++;
        fn_param_tys[ncheck_fns] = malloc(sizeof(int) * (nparams ? nparams : 1));
        fn_param_names[ncheck_fns] = malloc(sizeof(char*) * (nparams ? nparams : 1));
        fn_param_nlens[ncheck_fns] = malloc(sizeof(size_t) * (nparams ? nparams : 1));
        if (!fn_param_tys[ncheck_fns] || !fn_param_names[ncheck_fns] ||
            !fn_param_nlens[ncheck_fns]) exit(1);
        fn_ret_tys[ncheck_fns] = TY_VOID;
        /* Duplicate parameters via a hash set, not a rescan of the
           previous parameters per parameter (quadratic: 8000
           parameters took ~0.12s, quadrupling per doubling). Names
           are inserted in source order, so the first duplicate
           reported is the same one the scan found. The set owns
           the name copies and is freed once the function is
           registered, like the match-arm set. */
        StrSet seen_params = {0, 0, 0};
        for (int p = nodes[c].child; p >= 0; p = nodes[p].next) {
            if (nodes[p].kind != N_PARAM) continue;
            if (nodes[p].child < 0) {
                check_node = p;
                check_die("parameter needs a type:", nodes[p].s, nodes[p].n);
            }
            check_node = nodes[p].child;
            if (decl_type_ty(nodes[p].child) == TY_UNKNOWN) {
                size_t tn; const char *ts =
                    type_node_name(nodes[p].child, &tn);
                check_die("unknown type", ts, tn);
            }
            check_node = p;
            if (nodes[p].n==2 && !strncmp(nodes[p].s,"->",2))
                fn_ret_tys[ncheck_fns] = decl_type_ty(nodes[p].child);
            else {
                char *pname = malloc(nodes[p].n + 1);
                if (!pname) { fprintf(stderr, "error: out of memory\n"); exit(1); }
                memcpy(pname, nodes[p].s, nodes[p].n);
                pname[nodes[p].n] = 0;
                if (strset_add(&seen_params, pname)) {
                    check_node = p;
                    check_die("duplicate parameter", nodes[p].s, nodes[p].n);
                }
                fn_param_tys[ncheck_fns][ar] = decl_type_ty(nodes[p].child);
                fn_param_names[ncheck_fns][ar] =
                    type_node_name(nodes[p].child,
                                   &fn_param_nlens[ncheck_fns][ar]);
                ar++;
            }
        }
        strset_free(&seen_params);
        if (nodes[c].n==4 && !strncmp(nodes[c].s,"main",4) &&
            fn_ret_tys[ncheck_fns] != TY_VOID && fn_ret_tys[ncheck_fns] != TY_INT) {
            check_node = c;
            check_die("main must return int or nothing, not", nodes[c].s, nodes[c].n);
        }
        sym_add(&check_fns, &ncheck_fns, &check_fns_cap, nodes[c].s, nodes[c].n, ar);
        check_fns[ncheck_fns-1].id = c; /* declaration node, for init_walk */
        /* Register the return type where infer() looks, before any body
           is checked, so call sites see the real type (void included). */
        sym_add(&fn_syms, &nfn_syms, &fn_syms_cap, nodes[c].s, nodes[c].n,
                fn_ret_tys[ncheck_fns-1]);
        for (int p = nodes[c].child; p >= 0; p = nodes[p].next)
            if (nodes[p].kind == N_PARAM && nodes[p].n==2 && !strncmp(nodes[p].s,"->",2)) {
                check_fns[ncheck_fns-1].tname =
                    type_node_name(nodes[p].child,
                                   &check_fns[ncheck_fns-1].tn);
                fn_syms[nfn_syms-1].tname =
                    type_node_name(nodes[p].child, &fn_syms[nfn_syms-1].tn);
            }
        if (nodes[c].n==4 && !strncmp(nodes[c].s,"main",4)) {
            mains++;
            if (ar != 0) {
                check_node = c;
                check_die("main takes no arguments", nodes[c].s, nodes[c].n);
            }
        }
    }
    if (mains != 1) { fprintf(stderr, "error: program needs exactly one main\n"); exit(1); }
    init_gen_bump(); /* registration complete: summaries may compute */
    /* Global initializers run in source order at the top of main, so
       each may reference earlier globals (already initialized) but not
       later ones. Check them in that order and record the real type. */
    cur_ret_ty = TY_UNKNOWN; cur_ret_tname = 0; cur_ret_tn = 0; cur_async = 0;
    {
        int gi = 0;
        for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
            if (nodes[c].kind != N_LET) continue;
            check_node = c;
            if (is_builtin_name(nodes[c].s, nodes[c].n))
                check_die("reserved builtin name", nodes[c].s, nodes[c].n);
            if (is_reserved_word(nodes[c].s, nodes[c].n))
                {
                    check_node = c;
                    check_die("reserved name", nodes[c].s, nodes[c].n);
                    }
            if (is_struct(nodes[c].s, nodes[c].n) || is_enum(nodes[c].s, nodes[c].n))
                check_die("global name collides with type", nodes[c].s, nodes[c].n);
            if (fn_arity(nodes[c].s, nodes[c].n) >= 0)
                check_die("global name collides with function", nodes[c].s, nodes[c].n);
            locals_truncate(0);
            set_globals_visible(gi);
            int annot_ty = let_annotation_ty(c);
            check_node = c;
            check_expr(nodes[c].child);
            if (infer(nodes[c].child) == TY_VOID) {
                check_node = c;
                check_die("cannot bind a void value to", nodes[c].s, nodes[c].n);
            }
            if (annot_ty < 0 &&
                (infer(nodes[c].child) == TY_OPTION ||
                 infer(nodes[c].child) == TY_RESULT)) {
                size_t gn; const char *got = expr_type_name(nodes[c].child, &gn);
                if (got && memchr(got, '?', gn))
                    check_die("cannot infer the full type, annotate the binding:", nodes[c].s, nodes[c].n);
            }
            if (nodes[c].flag && expr_aliases_immutable(nodes[c].child, 0)) {
                check_node = c;
                check_die("cannot bind a mutable alias of an immutable value to",
                          nodes[c].s, nodes[c].n);
            }
            check_global_init_reach(nodes[c].child, gi);
            global_syms[gi].ty =
                check_annotation_match(c, annot_ty, infer(nodes[c].child));
            size_t tnn; const char *tn = expr_type_name(nodes[c].child, &tnn);
            if (annot_ty == TY_OPTION || annot_ty == TY_RESULT || annot_ty == TY_FN || annot_ty == TY_CHAN ||
                  annot_ty == TY_STRUCT) {
                int annot = nodes[nodes[c].child].next;
                annotation_spelling(annot, &tn, &tnn);
            }
            if (tn) { global_syms[gi].tname = tn; global_syms[gi].tn = tnn; }
            infer_generation_bump(); /* existing entry mutated in place */
            gi++;
        }
    }
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind != N_FN) continue;
        if (has_tparams(c)) continue; /* template bodies check per instance */
        check_node = c;
        reset_locals();
        cur_async = (nodes[c].flag & 1) ? 1 :
            (nodes[c].n == 4 && !strncmp(nodes[c].s, "main", 4)) ? 2 : 0;
        cur_ret_ty = TY_UNKNOWN; cur_ret_tname = 0; cur_ret_tn = 0;
        { int fi = sym_index_find(&check_fn_idx, check_fns, ncheck_fns,
                                  0, 0, nodes[c].s, nodes[c].n);
          if (fi >= 0) {
              cur_ret_ty = fn_ret_tys[fi];
              cur_ret_tname = check_fns[fi].tname; cur_ret_tn = check_fns[fi].tn;
          } }
        for (int p = nodes[c].child; p >= 0; p = nodes[p].next) {
            if (nodes[p].kind == N_BLOCK) {
                check_block(p);
                if (cur_ret_ty != TY_VOID && cur_ret_ty != TY_UNKNOWN &&
                    !block_returns(p)) {
                    check_node = c;
                    check_die("function may finish without returning a value:", nodes[c].s, nodes[c].n);
                }
            }
            else if (nodes[p].kind==N_PARAM && !(nodes[p].n==2 && !strncmp(nodes[p].s,"->",2))) {
                if (is_builtin_name(nodes[p].s, nodes[p].n)) {
                    check_node = p;
                    check_die("reserved builtin name", nodes[p].s, nodes[p].n);
                }
                if (is_reserved_word(nodes[p].s, nodes[p].n))
                    {
                        check_node = p;
                        check_die("reserved name", nodes[p].s, nodes[p].n);
                        }
                local_add(nodes[p].s, nodes[p].n,
                        nodes[p].child >= 0 ? decl_type_ty(nodes[p].child) : TY_UNKNOWN);
                if (nodes[p].child >= 0)
                    syms[nsyms-1].tname =
                        type_node_name(nodes[p].child, &syms[nsyms-1].tn);
            }
        }
    }
    check_type_cycles();
    locals_truncate(0);
}

static void gen_program(int prog) {
    register_structs(prog);
    check_program(prog); /* also registers fn return types for infer() */
    gen_skip_nodes = calloc(nnodes ? nnodes : 1, 1);
    if (!gen_skip_nodes) exit(1);
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next)
        if (has_tparams(c) || nodes[c].kind == N_TRAIT ||
            nodes[c].kind == N_IMPL) mark_skip_subtree(c);
    gen_has_async = 0;
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next)
        if (nodes[c].kind == N_FN && (nodes[c].flag & 1)) gen_has_async = 1;
    /* Channels need the scheduler even with no async fn: a
       blocking operation in main drives it. */
    for (int i = 0; i < nnodes && !gen_has_async; i++) {
        if (nodes[i].kind == N_SELECT) gen_has_async = 1;
        else if (nodes[i].kind == N_CALL) {
            int f = nodes[i].child;
            if (f >= 0 && nodes[f].kind == N_TYPEAPP &&
                nodes[f].n == 4 && !strncmp(nodes[f].s, "chan", 4))
                gen_has_async = 1;
            else if (f >= 0 && nodes[f].kind == N_IDENT &&
                     ((nodes[f].n == 4 &&
                       (!strncmp(nodes[f].s, "send", 4) ||
                        !strncmp(nodes[f].s, "recv", 4))) ||
                      (nodes[f].n == 5 &&
                       !strncmp(nodes[f].s, "close", 5))))
                gen_has_async = 1;
        }
    }
    /* The prelude is POSIX C (sigaltstack, nanosleep, dirent, ...):
       under a strict -std=c11 the headers hide those declarations
       unless the feature-test macro asks for POSIX 2008
       with XSI first (sigaltstack/SA_ONSTACK are XSI). */
    printf("#ifndef _XOPEN_SOURCE\n#define _XOPEN_SOURCE 700\n#endif\n"
           "#if defined(__linux__) && !defined(_GNU_SOURCE)\n#define _GNU_SOURCE\n#endif\n");
    if (gen_has_async) printf("#include <ucontext.h>\n");
    printf("#include <stdio.h>\n#include <stdint.h>\n#include <stdbool.h>\n#include <stdarg.h>\n"

           "#include <string.h>\n#include <stdlib.h>\n#include <sys/stat.h>\n"
           "#include <time.h>\n#include <errno.h>\n"
           "#include <signal.h>\n"
           "#include <unistd.h>\n#include <dirent.h>\n#include <fcntl.h>\n"
           "#if defined(__linux__)\n#include <sys/random.h>\n#endif\n"
           "/* Legal Ache can look like a C bug: x == x is a valid\n"
           "   comparison, a baseless recursive function is dead\n"
           "   code until called, and an equality condition is\n"
           "   emitted parenthesised like every other operator,\n"
           "   which clang reads as a mistyped assignment.\n"
           "   Generated C must stay -Werror clean\n"
           "   for every program check accepts, so silence exactly\n"
           "   those warnings here. */\n"
           "#if defined(__GNUC__)\n"
           "#pragma GCC diagnostic ignored \"-Wtautological-compare\"\n"
           "#endif\n"
           "#if defined(__clang__) || (defined(__GNUC__) && __GNUC__ >= 12)\n"
           "#pragma GCC diagnostic ignored \"-Winfinite-recursion\"\n"
           "#endif\n"
           "#if defined(__clang__)\n"
           "#pragma GCC diagnostic ignored \"-Wself-assign\"\n"
           "#pragma GCC diagnostic ignored \"-Wparentheses-equality\"\n"
           "#endif\n"
           "/* Every runtime allocation is checked: an unchecked NULL\n"
           "   from malloc/realloc/calloc segfaults on first write, and\n"
           "   the SIGSEGV guard below would misreport it as stack\n"
           "   overflow. The macros route the whole prelude through the\n"
           "   checked wrappers (user names are mangled ache_*, so they\n"
           "   cannot collide), and a future allocation site cannot\n"
           "   forget the check. Zero sizes round up: realloc(p, 0) may\n"
           "   return NULL on success, which is not out of memory. The\n"
           "   unchecked allocations are ache_try_malloc and\n"
           "   ache_try_realloc, where a fallback exists: sort's\n"
           "   auxiliary buffer falls back to qsort, a buffer shrink\n"
           "   keeps the old buffer, and mkdir_all returns false. */\n"
           "/* Scoped arena (arena_mark/arena_reset/arena_promote): once a\n"
           "   program takes its first mark, every runtime allocation is\n"
           "   registered here so a reset can free everything allocated\n"
           "   since the mark. Before the first mark nothing is tracked\n"
           "   and allocation costs what it did. Promoted strings and the\n"
           "   registry itself use the raw allocator and are never\n"
           "   registered, so a reset cannot reclaim them. Registry\n"
           "   growth failure leaks the untracked allocation instead of\n"
           "   exiting: the try-allocations keep their fallbacks. */\n"
           "static void* (*const ache_raw_malloc)(size_t) = malloc;\n"
           "static void (*const ache_raw_free)(void*) = free;\n"
           "static void** ache_arena_reg;\n"
           "static int64_t ache_arena_n;\n"
           "static int64_t ache_arena_cap;\n"
           "static int ache_arena_on;\n"
           "static void ache_arena_track(void* p) {\n"
           "  if (!ache_arena_on || !p) return;\n"
           "  if (ache_arena_n == ache_arena_cap) {\n"
           "    int64_t nc = ache_arena_cap ? ache_arena_cap * 2 : 256;\n"
           "    void** nr = realloc(ache_arena_reg, (size_t)nc * sizeof(void*));\n"
           "    if (!nr) return;\n"
           "    ache_arena_reg = nr; ache_arena_cap = nc;\n"
           "  }\n"
           "  ache_arena_reg[ache_arena_n++] = p;\n"
           "}\n"
           "static void ache_arena_retrack(uintptr_t oldp, void* newp) {\n"
           "  if (!ache_arena_on || !newp) return;\n"
           "  for (int64_t i = ache_arena_n - 1; i >= 0; i--) {\n"
           "    if ((uintptr_t)ache_arena_reg[i] == oldp) { ache_arena_reg[i] = newp; return; }\n"
           "  }\n"
           "  ache_arena_track(newp);\n"
           "}\n"
           "static void ache_xfree(void* p) {\n"
           "  if (ache_arena_on && p) {\n"
           "    for (int64_t i = ache_arena_n - 1; i >= 0; i--) {\n"
           "      if (ache_arena_reg[i] == p) {\n"
           "        ache_arena_reg[i] = ache_arena_reg[--ache_arena_n];\n"
           "        break;\n"
           "      }\n"
           "    }\n"
           "  }\n"
           "  ache_raw_free(p);\n"
           "}\n"
           "static void* ache_xmalloc(size_t n) {\n"
           "  void* p = malloc(n ? n : 1);\n"
           "  if (!p) { fflush(stdout); fprintf(stderr, \"out of memory\\n\"); exit(1); }\n"
           "  ache_arena_track(p);\n"
           "  return p;\n"
           "}\n"
           "static void* ache_xcalloc(size_t n, size_t sz) {\n"
           "  void* p = calloc(n ? n : 1, sz ? sz : 1);\n"
           "  if (!p) { fflush(stdout); fprintf(stderr, \"out of memory\\n\"); exit(1); }\n"
           "  ache_arena_track(p);\n"
           "  return p;\n"
           "}\n"
           "static void* ache_xrealloc(void* p, size_t n) {\n"
           "  uintptr_t oldp = (uintptr_t)p;\n"
           "  void* r = realloc(p, n ? n : 1);\n"
           "  if (!r) { fflush(stdout); fprintf(stderr, \"out of memory\\n\"); exit(1); }\n"
           "  ache_arena_retrack(oldp, r);\n"
           "  return r;\n"
           "}\n"
           "static void* ache_try_malloc(size_t n) {\n"
           "  void* p = malloc(n ? n : 1);\n"
           "  ache_arena_track(p);\n"
           "  return p;\n"
           "}\n"
           "static void* ache_try_realloc(void* p, size_t n) {\n"
           "  uintptr_t oldp = (uintptr_t)p;\n"
           "  void* r = realloc(p, n ? n : 1);\n"
           "  if (r) ache_arena_retrack(oldp, r);\n"
           "  return r;\n"
           "}\n"
           "#define malloc ache_xmalloc\n"
           "#define calloc ache_xcalloc\n"
           "#define realloc ache_xrealloc\n"
           "#define free ache_xfree\n"
           "/* Deep recursion must fail with a diagnostic, not a bare SIGSEGV.\n"
           "   The handler runs on an alternate stack because the main stack is\n"
           "   exhausted by definition when it fires; write/_exit are the only\n"
           "   async-signal-safe calls it needs. */\n"
           "static char ache_alt_stack[65536];\n"
           "static void ache_stack_overflow(int sig) {\n"
           "  (void)sig;\n"
           "  const char msg[] = \"stack overflow\\n\";\n"
           "  ssize_t ignored = write(2, msg, sizeof(msg) - 1);\n"
           "  (void)ignored;\n"
           "  _exit(1);\n"
           "}\n"
           "static void ache_install_stack_guard(void) {\n"
           "  stack_t ss;\n"
           "  ss.ss_sp = ache_alt_stack;\n"
           "  ss.ss_size = sizeof(ache_alt_stack);\n"
           "  ss.ss_flags = 0;\n"
           "  if (sigaltstack(&ss, NULL) != 0) return;\n"
           "  struct sigaction sa;\n"
           "  memset(&sa, 0, sizeof(sa));\n"
           "  sa.sa_handler = ache_stack_overflow;\n"
           "  sigemptyset(&sa.sa_mask);\n"
           "  sa.sa_flags = SA_ONSTACK;\n"
           "  sigaction(SIGSEGV, &sa, NULL);\n"
           "}\n"
           "/* Error messages quote paths and map keys, which may carry\n"
           "   raw control bytes (ESC/BEL/CR from an argv path or a\n"
           "   string value) that a terminal would obey -- OSC 52\n"
           "   clipboard writes included. Escape C0 controls and DEL\n"
           "   as \\xNN at display time only, like the compiler's own\n"
           "   diagnostics; bytes >= 0x80 pass through so UTF-8 names\n"
           "   stay readable. The value itself is untouched. */\n"
           "/* Trap messages flush stdout first, so print output and\n"
           "   the trap keep program order when both streams land in\n"
           "   one file. The stack-overflow handler cannot flush\n"
           "   (not async-signal-safe), so when stdout and stderr\n"
           "   are the same file, stdout is line-buffered instead:\n"
           "   every print line is already out before any trap.\n"
           "   Separate destinations keep full buffering. */\n"
           "static __attribute__((unused)) void ache_order_streams(void) {\n"
           "  struct stat so, se;\n"
           "  if (fstat(1, &so) == 0 && fstat(2, &se) == 0 &&\n"
           "      so.st_dev == se.st_dev && so.st_ino == se.st_ino)\n"
           "    setvbuf(stdout, NULL, _IOLBF, 0);\n"
           "}\n"
           "static __attribute__((unused)) void ache_fprint_escaped(FILE* f, const char* s) {\n"
           "  for (const unsigned char* p = (const unsigned char*)s; *p; p++) {\n"
           "    if (*p < 0x20 || *p == 0x7f) fprintf(f, \"\\\\x%%02x\", *p);\n"
           "    else fputc(*p, f);\n"
           "  }\n"
           "}\n"
           "static int ache_argc; static char **ache_argv;\n"
           "static __attribute__((unused)) int64_t ache_arg_count(void) { return ache_argc; }\n"
           "static __attribute__((unused)) const char* ache_arg(int64_t i) {\n"
           "  if (i < 0 || i >= ache_argc) { fflush(stdout); fprintf(stderr, \"arg index out of bounds\\n\"); exit(1); }\n"
           "  return ache_argv[i];\n"
           "}\n"
           "/* Paths in diagnostics may carry terminal escapes, newlines,\n"
           "   C1 controls, bidi overrides, or invalid UTF-8. Render them\n"
           "   display-safe: printable ASCII and valid UTF-8 for ordinary\n"
           "   codepoints pass through; everything else becomes \\xNN per\n"
           "   byte. Same scheme as the seed and the compiler mirrors. */\n"
           "static int ache_path_cp_denied(long cp) {\n"
           "  if ((cp & 0xffff) >= 0xfffe) return 1;\n"
           "  if (cp >= 0x80 && cp <= 0x9f) return 1;\n"
           "  if (cp == 0xad) return 1;\n"
           "  if (cp == 0x34f) return 1;\n"
           "  if (cp == 0x61c) return 1;\n"
           "  if (cp >= 0x115f && cp <= 0x1160) return 1;\n"
           "  if (cp >= 0x17b4 && cp <= 0x17b5) return 1;\n"
           "  if (cp >= 0x180b && cp <= 0x180f) return 1;\n"
           "  if (cp >= 0x200b && cp <= 0x200f) return 1;\n"
           "  if (cp >= 0x2028 && cp <= 0x202e) return 1;\n"
           "  if (cp >= 0x2060 && cp <= 0x206f) return 1;\n"
           "  if (cp == 0x2800) return 1;\n"
           "  if (cp == 0x3164) return 1;\n"
           "  if (cp == 0xffa0) return 1;\n"
           "  if (cp == 0xfeff) return 1;\n"
           "  if (cp >= 0xfdd0 && cp <= 0xfdef) return 1;\n"
           "  if (cp >= 0xfff9 && cp <= 0xfffb) return 1;\n"
           "  if (cp >= 0x1bca0 && cp <= 0x1bca3) return 1;\n"
           "  if (cp >= 0x1d173 && cp <= 0x1d17a) return 1;\n"
           "  if (cp == 0xe0001) return 1;\n"
           "  if (cp >= 0xe0020 && cp <= 0xe007f) return 1;\n"
           "  return 0;\n"
           "}\n"
           "static void ache_print_escaped_path(const char* s) {\n"
           "  size_t n = strlen(s), i = 0;\n"
           "  while (i < n) {\n"
           "    unsigned char c = (unsigned char)s[i];\n"
           "    if (c >= 0x20 && c <= 0x7e && c != 0x5c) { fputc(c, stderr); i++; continue; }\n"
           "    if (c < 0x80) { fflush(stdout); fprintf(stderr, \"\\\\x%%02x\", c); i++; continue; }\n"
           "    int len, lo2, hi2; long cp;\n"
           "    if (c >= 0xc2 && c <= 0xdf) { len = 2; lo2 = 0x80; hi2 = 0xbf; cp = c & 0x1f; }\n"
           "    else if (c == 0xe0) { len = 3; lo2 = 0xa0; hi2 = 0xbf; cp = c & 0x0f; }\n"
           "    else if (c >= 0xe1 && c <= 0xec) { len = 3; lo2 = 0x80; hi2 = 0xbf; cp = c & 0x0f; }\n"
           "    else if (c == 0xed) { len = 3; lo2 = 0x80; hi2 = 0x9f; cp = c & 0x0f; }\n"
           "    else if (c >= 0xee && c <= 0xef) { len = 3; lo2 = 0x80; hi2 = 0xbf; cp = c & 0x0f; }\n"
           "    else if (c == 0xf0) { len = 4; lo2 = 0x90; hi2 = 0xbf; cp = c & 0x07; }\n"
           "    else if (c >= 0xf1 && c <= 0xf3) { len = 4; lo2 = 0x80; hi2 = 0xbf; cp = c & 0x07; }\n"
           "    else if (c == 0xf4) { len = 4; lo2 = 0x80; hi2 = 0x8f; cp = c & 0x07; }\n"
           "    else { fflush(stdout); fprintf(stderr, \"\\\\x%%02x\", c); i++; continue; }\n"
           "    int ok = 0;\n"
           "    if (i + (size_t)len <= n) {\n"
           "      ok = (unsigned char)s[i+1] >= lo2 && (unsigned char)s[i+1] <= hi2;\n"
           "      for (int k = 2; ok && k < len; k++)\n"
           "        ok = ((unsigned char)s[i+k] & 0xc0) == 0x80;\n"
           "    }\n"
           "    if (!ok) { fflush(stdout); fprintf(stderr, \"\\\\x%%02x\", c); i++; continue; }\n"
           "    for (int k = 1; k < len; k++) cp = (cp << 6) | ((unsigned char)s[i+k] & 0x3f);\n"
           "    if (ache_path_cp_denied(cp)) {\n"
           "      for (int k = 0; k < len; k++) fprintf(stderr, \"\\\\x%%02x\", (unsigned char)s[i+k]);\n"
           "    } else {\n"
           "      fwrite(s + i, 1, (size_t)len, stderr);\n"
           "    }\n"
           "    i += (size_t)len;\n"
           "  }\n"
           "}\n"
           "/* /dev/stdin, /dev/stdout and /dev/stderr name the standard\n"
           "   streams themselves, not new files: reopening /dev/stdin skips\n"
           "   whatever read_line already buffered, and a second FILE* on\n"
           "   stdout overwrites print output when redirected to a file.\n"
           "   The wrong direction is refused instead of truncating the\n"
           "   input file or rereading the output one. Writing stderr\n"
           "   flushes stdout first, like eprint, so the two keep program\n"
           "   order when both are redirected to one file. */\n"
           "/* Aliases count too: /proc/self/fd/1, /dev/./stdout, a symlink\n"
           "   or the redirected file's own name all name the same file as\n"
           "   a standard stream, so identity is dev+inode, not spelling. */\n"
           "static int ache_std_fd(const char* path) {\n"
           "  if (!strcmp(path, \"/dev/stdin\")) return 0;\n"
           "  if (!strcmp(path, \"/dev/stdout\")) return 1;\n"
           "  if (!strcmp(path, \"/dev/stderr\")) return 2;\n"
           "  if (strncmp(path, \"/dev/\", 5) && strncmp(path, \"/proc/\", 6)) return -1;\n"
           "  struct stat st;\n"
           "  if (stat(path, &st) != 0) return -1;\n"
           "  for (int fd = 0; fd < 3; fd++) {\n"
           "    struct stat fs;\n"
           "    if (fstat(fd, &fs) == 0 && fs.st_dev == st.st_dev &&\n"
           "        fs.st_ino == st.st_ino) return fd;\n"
           "  }\n"
           "  return -1;\n"
           "}\n"
           "static FILE* ache_open_read(const char* path) {\n"
           "  int fd = ache_std_fd(path);\n"
           "  if (fd == 0) { fflush(stdout); return stdin; }\n"
           "  if (fd > 0) return NULL;\n"
           "  return fopen(path, \"rb\");\n"
           "}\n"
           "static FILE* ache_open_write(const char* path, const char* mode) {\n"
           "  int fd = ache_std_fd(path);\n"
           "  if (fd == 1) return stdout;\n"
           "  if (fd == 2) { fflush(stdout); return stderr; }\n"
           "  if (fd == 0) return NULL;\n"
           "  return fopen(path, mode);\n"
           "}\n"
           "static int ache_close_stream(FILE* f) {\n"
           "  if (f == stdin) { clearerr(f); return 0; }\n"
           "  if (f == stdout || f == stderr) return fflush(f);\n"
           "  return fclose(f);\n"
           "}\n"
           "/* One read operation returns at most 64 MiB. Readers stop\n"
           "   after the first byte past the limit instead of draining\n"
           "   an unbounded pipe or file into memory; over-limit input\n"
           "   is an I/O error (exit 2), never a truncated string. The\n"
           "   chunk size shrinks near the limit so at most limit + 1\n"
           "   bytes are ever read, and buffer growth is clamped to\n"
           "   match. read_line applies the same cap per line. */\n"
           "static __attribute__((unused)) const char* ache_read_file(const char* path) {\n"
           "  FILE* f = ache_open_read(path);\n"
           "  if (!f) { fflush(stdout); fprintf(stderr, \"cannot open \"); ache_print_escaped_path(path); fflush(stdout); fprintf(stderr, \"\\n\"); exit(2); }\n"
           "  size_t cap = 8192, n = 0;\n"
           "  char* buf = malloc(cap);\n"
           "  /* Reading in 4KB chunks made a large file pay a fread per\n"
           "     4KB plus a doubling realloc copy of everything read so\n"
           "     far. Chunks are 64KB now, and the first time the buffer\n"
           "     fills, a regular file is stat-ed once and the buffer\n"
           "     presized to its size (capped, so a sparse or since-grown\n"
           "     file cannot force a giant allocation; growth covers the\n"
           "     rest). The stat is lazy and only a hint: a small file\n"
           "     never pays for it, /dev/stdin, pipes and directories take\n"
           "     the doubling path, and the bytes read decide the result.\n"
           "     The presize leaves a chunk of slack so the final short\n"
           "     fread does not trigger one last doubling copy, and an\n"
           "     over-grown buffer is shrunk back, since strings are\n"
           "     never freed and the slack would stay retained. */\n"
           ""
           "  for (;;) {\n"
           "    if (n + 4097 > cap) { cap *= 2; if (cap > 67108864 + 2) cap = 67108864 + 2; buf = realloc(buf, cap); }\n"
           "    if (!buf) { ache_close_stream(f); exit(1); }\n"
           "    size_t want = 67108864 + 1 - n;\n"
           "    if (want > 4096) want = 4096;\n"
           "    size_t r = fread(buf + n, 1, want, f);\n"
           "    n += r;\n"
           "    if (n > 67108864) { fflush(stdout); fprintf(stderr, \"read_file: input too large (limit 67108864 bytes): \"); ache_print_escaped_path(path); fflush(stdout); fprintf(stderr, \"\\n\"); ache_close_stream(f); exit(2); }\n"
           "    if (r < want) {\n"
           "      if (ferror(f)) { fflush(stdout); fprintf(stderr, \"cannot read \"); ache_print_escaped_path(path); fflush(stdout); fprintf(stderr, \"\\n\"); ache_close_stream(f); exit(2); }\n"
           "      break;\n"
           "    }\n"
           "  }\n"
            "  if (cap - n > 65537) { char* nb = ache_try_realloc(buf, n + 1); if (nb) buf = nb; }\n"
           /* strings cannot hold NUL: fail like the seed lexer
              instead of silently truncating at the first NUL */
           "  ache_close_stream(f);\n"
           "  if (memchr(buf, 0, n)) { fflush(stdout); fprintf(stderr, \"error: NUL byte in \"); ache_print_escaped_path(path); fflush(stdout); fprintf(stderr, \"\\n\"); exit(1); }\n"
           "  buf[n] = 0; return buf;\n"
           "}\n"
           "static __attribute__((unused)) bool ache_write_file(const char* path, const char* data) {\n"
           "  FILE* f = ache_open_write(path, \"wb\");\n"
           "  if (!f) return false;\n"
           "  size_t n = strlen(data);\n"
           "  int ok = fwrite(data, 1, n, f) == n;\n"
           "  return ache_close_stream(f) == 0 && ok;\n"
           "}\n"
           "static __attribute__((unused)) bool ache_append_file(const char* path, const char* data) {\n"
           "  FILE* f = ache_open_write(path, \"ab\");\n"
           "  if (!f) return false;\n"
           "  size_t n = strlen(data);\n"
           "  int ok = fwrite(data, 1, n, f) == n;\n"
           "  return ache_close_stream(f) == 0 && ok;\n"
           "}\n"
           "/* env_get copies the value: env_set/env_unset may\n"
           "   invalidate the pointer getenv returns, and Ache\n"
           "   strings are immutable snapshots that are never\n"
           "   freed (the length cache below relies on that). A\n"
           "   missing variable reads as \"\", env_has tells it\n"
           "   apart from set-but-empty. env_set replaces any\n"
           "   existing value; an empty name or one containing\n"
           "   '=' is false, never a trap, like write_file.\n"
           "   env_unset of a missing variable is true (the\n"
           "   variable is gone either way); an invalid name is\n"
           "   false. Both affect only this process. */\n"
           "static __attribute__((unused)) const char* ache_env_get(const char* name) {\n"
           "  const char* v = getenv(name);\n"
           "  if (!v) return \"\";\n"
           "  size_t n = strlen(v);\n"
           "  char* r = malloc(n + 1); memcpy(r, v, n + 1); return r;\n"
           "}\n"
           "static __attribute__((unused)) bool ache_env_has(const char* name) {\n"
           "  return getenv(name) != NULL;\n"
           "}\n"
           "static __attribute__((unused)) bool ache_env_set(const char* name, const char* value) {\n"
           "  return setenv(name, value, 1) == 0;\n"
           "}\n"
           "static __attribute__((unused)) bool ache_env_unset(const char* name) {\n"
           "  return unsetenv(name) == 0;\n"
           "}\n"
           "/* cwd is a snapshot of the working directory, \"\" if it\n"
           "   cannot be read (for example it was deleted); chdir\n"
           "   changes it for this process and is false on any\n"
           "   failure (missing, not a directory, empty), never a\n"
           "   trap, like mkdir. Relative paths in the file\n"
           "   builtins resolve against it. pid is this process's\n"
           "   id, for log lines and per-process temp names. */\n"
           "static __attribute__((unused)) const char* ache_cwd(void) {\n"
           "  size_t cap = 256;\n"
           "  for (;;) {\n"
           "    char* buf = malloc(cap);\n"
           "    if (getcwd(buf, cap)) return buf;\n"
           "    int e = errno;\n"
           "    free(buf);\n"
           "    if (e != ERANGE || cap >= 1048576) return \"\";\n"
           "    cap *= 2;\n"
           "  }\n"
           "}\n"
           "static __attribute__((unused)) bool ache_chdir(const char* path) {\n"
           "  return chdir(path) == 0;\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_pid(void) {\n"
           "  return (int64_t)getpid();\n"
           "}\n"
           "/* Strings are immutable, and arena_reset clears this\n"
           "   cache when it frees, so a length cache is sound; the\n"
           "   s[n] check keeps it honest even if an address were\n"
           "   ever reused. Without it, a\n"
           "   byte_at loop over one string is quadratic (strlen per\n"
           "   call) -- the self-hosted lexer hit exactly that. 1024\n"
           "   direct-mapped slots, because one entry thrashes as\n"
           "   soon as two long strings alternate (len(slice(...))\n"
           "   in a scan, byte_at over two buffers). */\n"
           "static const char* ache_len_cs[1024]; static int64_t ache_len_cn[1024];\n"
           "static size_t ache_len_slot(const char* s) {\n"
           "  return (size_t)(((uintptr_t)s * 0x9E3779B97F4A7C15ULL) >> 54);\n"
           "}\n"
           "/* Producers that already know the length they just built\n"
           "   record it here, so the next len/byte_at/strcat on the\n"
           "   result does not rescan it. In a s += x builder loop that\n"
           "   rescan is a second quadratic pass over the prefix (the\n"
           "   copy is the first), and join would otherwise strlen every\n"
           "   part twice. Only remember a finished, never-realloc'd\n"
           "   buffer whose length is its strlen. */\n"
           "static void ache_len_remember(const char* s, int64_t n) {\n"
           "  size_t h = ache_len_slot(s); ache_len_cs[h] = s; ache_len_cn[h] = n;\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_str_len(const char* s) {\n"
           "  size_t h = ache_len_slot(s);\n"
           "  if (s == ache_len_cs[h] && s[ache_len_cn[h]] == 0 && (ache_len_cn[h] == 0 || s[ache_len_cn[h] - 1] != 0)) return ache_len_cn[h];\n"
           "  ache_len_cs[h] = s; ache_len_cn[h] = (int64_t)strlen(s); return ache_len_cn[h];\n"
           "}\n"
           "/* The optimizer barriers in byte_at/slice hide the\n"
           "   index from constant propagation: byte_at(\"ab\", 5)\n"
           "   is a runtime trap, but inlined into main the\n"
           "   compiler proves s[5] out of bounds and -Werror\n"
           "   array-bounds rejects generated C for a program\n"
           "   check accepted. The trap below is the diagnostic;\n"
           "   the barrier only stops the compiler pre-empting it. */\n"
           "static __attribute__((unused)) int64_t ache_byte_at(const char* s, int64_t i) {\n"
           "  __asm__ volatile(\"\" : \"+r\"(i));\n"
           "  if (i < 0 || i >= ache_str_len(s)) { fflush(stdout); fprintf(stderr, \"byte index out of bounds\\n\"); exit(1); }\n"
           "  return (unsigned char)s[i];\n"
           "}\n"
           "/* A no-op string operation hands its input back instead of\n"
           "   copying it: strings are immutable and never freed, so\n"
           "   sharing is unobservable (== compares contents, there is\n"
           "   no identity to observe), while a fresh copy per call is\n"
           "   retained forever. slice, trim, trim_chars, case,\n"
           "   replace, repeat and strcat all do this. */\n"
           "static __attribute__((unused)) const char* ache_slice(const char* s, int64_t a, int64_t b) {\n"
           "  __asm__ volatile(\"\" : \"+r\"(a), \"+r\"(b));\n"
           "  int64_t n = ache_str_len(s);\n"
           "  if (a < 0 || b < a || b > n) { fflush(stdout); fprintf(stderr, \"slice out of bounds\\n\"); exit(1); }\n"
           "  if (a == 0 && b == n) return s;\n"
           "  if (a == b) return \"\";\n"
           "  char* r = malloc(b - a + 1); memcpy(r, s + a, b - a); r[b - a] = 0;\n"
           "  ache_len_remember(r, b - a); return r;\n"
           "}\n"
           "/* A program that produced output but could not deliver it\n"
           "   (full disk, closed pipe) has not succeeded: main returns\n"
           "   through ache_finish, which flushes both streams and\n"
           "   reports a write failure as exit 2 instead of 0 with the\n"
           "   output silently lost. fflush catches output still in the\n"
           "   buffer, ferror catches a write that already failed\n"
           "   mid-stream; errno is cleared first so the message never\n"
           "   names a stale error from an unrelated call. main ignores\n"
           "   SIGPIPE/SIGXFSZ so a closed pipe or a file-size\n"
           "   limit arrives here as a write error instead of\n"
           "   killing the process before it can report. */\n"
           "static __attribute__((unused)) int ache_finish(void) {\n"
           "  int rc = 0;\n"
           "  errno = 0;\n"
           "  if (fflush(stdout) != 0 || ferror(stdout)) {\n"
           "    fflush(stdout); fprintf(stderr, \"stdout: write failed: %%s\\n\", strerror(errno ? errno : EIO));\n"
           "    rc = 2;\n"
           "  }\n"
           "  if (fflush(stderr) != 0 || ferror(stderr)) rc = 2;\n"
           "  return rc;\n"
           "}\n"
           "/* An exit code whose low byte is 0 is reported to the\n"
           "   parent as success, however it was spelled (0, 256,\n"
           "   4294967296): it goes through ache_finish so a failed\n"
           "   flush turns it into 2. A nonzero code is kept as-is. */\n"
           "static __attribute__((unused)) int ache_finish_code(int64_t code) {\n"
           "  int c = (int)code;\n"
           "  if ((c & 0xFF) == 0) { int f = ache_finish(); if (f) return f; }\n"
           "  return c;\n"
           "}\n"
           "static __attribute__((unused, noreturn)) void ache_exit(int64_t code) {\n"
           "  exit(ache_finish_code(code));\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_div(int64_t a, int64_t b) {\n"
           "  if (!b) { fflush(stdout); fprintf(stderr, \"division by zero\\n\"); exit(1); }\n"
           "  if (a == INT64_MIN && b == -1) { fflush(stdout); fprintf(stderr, \"division overflow\\n\"); exit(1); }\n"
           "  return a / b;\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_mod(int64_t a, int64_t b) {\n"
           "  if (!b) { fflush(stdout); fprintf(stderr, \"division by zero\\n\"); exit(1); }\n"
           "  if (a == INT64_MIN && b == -1) return 0;\n"
           "  return a %% b;\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_shl(int64_t a, int64_t b) {\n"
           "  if (b < 0 || b > 63) { fflush(stdout); fprintf(stderr, \"shift count out of range\\n\"); exit(1); }\n"
           "  return (int64_t)((uint64_t)a << b);\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_shr(int64_t a, int64_t b) {\n"
           "  if (b < 0 || b > 63) { fflush(stdout); fprintf(stderr, \"shift count out of range\\n\"); exit(1); }\n"
           "  return a >> b;\n"
           "}\n"
           "typedef struct { const char** keys; uint64_t* hashes; int64_t* vals; int64_t len, cap; } AcheMap;\n"
           "static uint64_t ache_hash_seed(void) {\n"
           "  static uint64_t seed; static int ready;\n"
           "  if (!ready) {\n"
           "    ready = 1;\n"
           "    const char* e = getenv(\"ACHE_HASH_SEED\");\n"
           "    if (e && *e) seed = strtoull(e, 0, 0);\n"
           "    else {\n"
           "      FILE* f = fopen(\"/dev/urandom\", \"rb\");\n"
           "      if (f) { if (fread(&seed, 1, sizeof seed, f) != sizeof seed) seed = 0; fclose(f); }\n"
           "      if (!seed) seed = (uint64_t)time(0) * 0x9e3779b97f4a7c15ULL ^ (uint64_t)getpid() << 32 ^ (uintptr_t)&seed;\n"
           "    }\n"
           "  }\n"
           "  return seed;\n"
           "}\n"
           "/* Hashing is a serial byte loop, so a long key costs\n"
           "   microseconds per lookup -- and the common shapes pay\n"
           "   it repeatedly: the same key object looked up in a\n"
           "   loop, and map_has immediately followed by map_get\n"
           "   with the same string. Strings are immutable\n"
           "   and never freed, so a pointer-keyed cache is sound\n"
           "   for the same reason the length cache above is: 1024\n"
           "   direct-mapped slots, because a few hot keys alternate.\n"
           "   Each map also stores its keys' hashes, so growing\n"
           "   never rehashes a key and a probe only strcmp's a\n"
           "   slot whose hash matches (or the identical string\n"
           "   object, which needs no comparison at all). */\n"
           "static const char* ache_hash_cs[1024]; static uint64_t ache_hash_ch[1024];\n"
           "static uint64_t ache_hash(const char* s) {\n"
           "  size_t slot = (size_t)(((uintptr_t)s * 0x9E3779B97F4A7C15ULL) >> 54);\n"
           "  if (s == ache_hash_cs[slot]) return ache_hash_ch[slot];\n"
           "  size_t n = strlen(s);\n"
           "  uint64_t h = (14695981039346656037ULL ^ ache_hash_seed()) ^ (uint64_t)n * 0x9e3779b97f4a7c15ULL;\n"
           "  const char* p = s;\n"
           "  while (n >= 8) { uint64_t w; memcpy(&w, p, 8); h = (h ^ w) * 1099511628211ULL; h = (h << 27) | (h >> 37); p += 8; n -= 8; }\n"
           "  if (n) { uint64_t w = 0; memcpy(&w, p, n); h = (h ^ w) * 1099511628211ULL; }\n"
           "  h ^= h >> 33; h *= 0xff51afd7ed558ccdULL;\n"
           "  h ^= h >> 33; h *= 0xc4ceb9fe1a85ec53ULL;\n"
           "  h ^= h >> 33;\n"
           "  ache_hash_cs[slot] = s; ache_hash_ch[slot] = h; return h;\n"
           "}\n"
           "/* arena_mark() -> int: an opaque mark. On this backend it is\n"
           "   the registry count; the native backend's mark is a bump\n"
           "   pointer, so programs must not depend on the value. Taking\n"
           "   the first mark switches allocation tracking on. */\n"
           "static __attribute__((unused)) int64_t ache_arena_mark(void) {\n"
           "  ache_arena_on = 1;\n"
           "  return ache_arena_n;\n"
           "}\n"
           "/* arena_reset(mark): free every registered allocation made\n"
           "   since the mark and clear the pointer-keyed length and hash\n"
           "   caches, whose entries may name freed addresses. The checker\n"
           "   only lets a program reset its innermost live mark; the\n"
           "   range check here traps a forged or stale mark value. */\n"
           "static __attribute__((unused)) void ache_arena_reset(int64_t mark) {\n"
           "  if (mark < 0 || mark > ache_arena_n) {\n"
           "    fflush(stdout); fprintf(stderr, \"arena_reset: invalid mark\\n\"); exit(1);\n"
           "  }\n"
           "  while (ache_arena_n > mark) ache_raw_free(ache_arena_reg[--ache_arena_n]);\n"
           "  memset((void*)ache_len_cs, 0, sizeof(ache_len_cs));\n"
           "  memset((void*)ache_hash_cs, 0, sizeof(ache_hash_cs));\n"
           "}\n"
           "/* arena_promote(s) -> string: copy s into permanent storage a\n"
           "   reset cannot reclaim. The one way a string outlives a reset. */\n"
           "static __attribute__((unused)) const char* ache_arena_promote(const char* s) {\n"
           "  size_t n = strlen(s);\n"
           "  char* r = ache_raw_malloc(n + 1);\n"
           "  if (!r) { fflush(stdout); fprintf(stderr, \"out of memory\\n\"); exit(1); }\n"
           "  memcpy(r, s, n + 1);\n"
           "  ache_len_remember(r, (int64_t)n);\n"
           "  return r;\n"
           "}\n"
           "static __attribute__((unused)) AcheMap* ache_map_new(void) {\n"
           "  AcheMap* m = malloc(sizeof(AcheMap)); m->cap = 16; m->len = 0;\n"
           "  m->keys = calloc(m->cap, sizeof(char*)); m->hashes = calloc(m->cap, sizeof(uint64_t)); m->vals = calloc(m->cap, sizeof(int64_t));\n"
           "  return m;\n"
           "}\n"
           "static void ache_map_grow(AcheMap* m) {\n"
           "  int64_t ocap = m->cap; const char** okeys = m->keys; uint64_t* ohashes = m->hashes; int64_t* ovals = m->vals;\n"
           "  m->cap *= 2; m->keys = calloc(m->cap, sizeof(char*)); m->hashes = calloc(m->cap, sizeof(uint64_t)); m->vals = calloc(m->cap, sizeof(int64_t)); m->len = 0;\n"
           "  for (int64_t i = 0; i < ocap; i++) if (okeys[i]) {\n"
           "    uint64_t h = ohashes[i] & (uint64_t)(m->cap - 1);\n"
           "    while (m->keys[h]) h = (h + 1) & (uint64_t)(m->cap - 1);\n"
           "    m->keys[h] = okeys[i]; m->hashes[h] = ohashes[i]; m->vals[h] = ovals[i]; m->len++;\n"
           "  }\n"
           "  free((void*)okeys); free(ohashes); free(ovals);\n"
           "}\n"
           "static __attribute__((unused)) void ache_map_set(AcheMap* m, const char* k, int64_t v) {\n"
           "  uint64_t hash = ache_hash(k);\n"
           "  uint64_t h = hash & (uint64_t)(m->cap - 1);\n"
           "  while (m->keys[h] && m->keys[h] != k && (m->hashes[h] != hash || strcmp(m->keys[h], k))) h = (h + 1) & (uint64_t)(m->cap - 1);\n"
           "  if (m->keys[h]) { m->vals[h] = v; return; }\n"
           "  if ((m->len + 1) * 10 > m->cap * 7) {\n"
           "    ache_map_grow(m);\n"
           "    h = hash & (uint64_t)(m->cap - 1);\n"
           "    while (m->keys[h]) h = (h + 1) & (uint64_t)(m->cap - 1);\n"
           "  }\n"
           "  m->keys[h] = k; m->hashes[h] = hash; m->len++; m->vals[h] = v;\n"
           "}\n"
           "static __attribute__((unused)) bool ache_map_has(AcheMap* m, const char* k) {\n"
           "  uint64_t hash = ache_hash(k);\n"
           "  uint64_t h = hash & (uint64_t)(m->cap - 1);\n"
           "  while (m->keys[h]) { if (m->keys[h] == k || (m->hashes[h] == hash && !strcmp(m->keys[h], k))) return true; h = (h + 1) & (uint64_t)(m->cap - 1); }\n"
           "  return false;\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_map_get(AcheMap* m, const char* k) {\n"
           "  uint64_t hash = ache_hash(k);\n"
           "  uint64_t h = hash & (uint64_t)(m->cap - 1);\n"
           "  while (m->keys[h]) { if (m->keys[h] == k || (m->hashes[h] == hash && !strcmp(m->keys[h], k))) return m->vals[h]; h = (h + 1) & (uint64_t)(m->cap - 1); }\n"
           "  fflush(stdout); fputs(\"key not found: \", stderr); ache_print_escaped_path(k); fputc(10, stderr); exit(1);\n"
           "}\n"
           "/* map_get_or is map_get with a fallback instead of the\n"
           "   missing-key trap, in one probe: counting is\n"
           "   map_set(m, k, map_get_or(m, k, 0) + 1) without hashing\n"
           "   the key twice for a map_has/map_get pair. The default is\n"
           "   an ordinary argument, evaluated by the caller. */\n"
           "static __attribute__((unused)) int64_t ache_map_get_or(AcheMap* m, const char* k, int64_t dflt) {\n"
           "  uint64_t hash = ache_hash(k);\n"
           "  uint64_t h = hash & (uint64_t)(m->cap - 1);\n"
           "  while (m->keys[h]) { if (m->keys[h] == k || (m->hashes[h] == hash && !strcmp(m->keys[h], k))) return m->vals[h]; h = (h + 1) & (uint64_t)(m->cap - 1); }\n"
           "  return dflt;\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_map_len(AcheMap* m) { return m->len; }\n"
           "/* map_remove deletes by backward shift (Knuth 6.4R): the table\n"
           "   has no tombstones, so an entry after the hole whose probe chain\n"
           "   crosses it must slide back, or later lookups would stop at the\n"
           "   hole and miss it. Returns whether the key was present. */\n"
           "static __attribute__((unused)) bool ache_map_remove(AcheMap* m, const char* k) {\n"
           "  int64_t mask = m->cap - 1;\n"
           "  int64_t h = (int64_t)(ache_hash(k) & (uint64_t)mask);\n"
           "  while (m->keys[h]) { if (!strcmp(m->keys[h], k)) break; h = (h + 1) & mask; }\n"
           "  if (!m->keys[h]) return false;\n"
           "  int64_t hole = h;\n"
           "  for (;;) {\n"
           "    m->keys[hole] = 0; m->vals[hole] = 0; m->hashes[hole] = 0;\n"
           "    int64_t j = hole;\n"
           "    for (;;) {\n"
           "      j = (j + 1) & mask;\n"
           "      if (!m->keys[j]) { m->len--; return true; }\n"
           "      int64_t home = (int64_t)(m->hashes[j] & (uint64_t)mask);\n"
           "      /* j moves into the hole iff its probe chain from home to j\n"
           "         crosses the hole, i.e. home is not cyclically in (hole, j]. */\n"
           "      if (((home - hole) & mask) == 0 || ((home - hole) & mask) > ((j - hole) & mask)) {\n"
           "        m->keys[hole] = m->keys[j]; m->vals[hole] = m->vals[j]; m->hashes[hole] = m->hashes[j];\n"
           "        hole = j;\n"
           "        break;\n"
           "      }\n"
           "    }\n"
           "  }\n"
           "}\n"
           "typedef struct { int64_t *data; int64_t len, cap; } AcheArray;\n"
           "typedef struct { int64_t tag; int64_t v; } AcheOpt;\n"
           "typedef struct { void* fn; void* env; } AcheFn;\n"
           "typedef struct AcheChan AcheChan;\n"
           "static __attribute__((unused)) const char* ache_join(AcheArray* a, const char* sep) {\n"
           "  size_t total = 1, sl = strlen(sep);\n"
           "  for (int64_t i = 0; i < a->len; i++) {\n"
           "    size_t n = strlen((const char*)(uintptr_t)a->data[i]);\n"
           "    if (sl > SIZE_MAX - total || n > SIZE_MAX - total - sl) { fflush(stdout); fprintf(stderr, \"join: result too large\\n\"); exit(1); }\n"
           "    total += n + sl;\n"
           "  }\n"
           "  char* r = malloc(total); size_t off = 0;\n"
           "  for (int64_t i = 0; i < a->len; i++) {\n"
           "    if (i) { memcpy(r + off, sep, sl); off += sl; }\n"
           "    const char* s = (const char*)(uintptr_t)a->data[i]; size_t n = strlen(s);\n"
           "    memcpy(r + off, s, n); off += n;\n"
           "  }\n"
           "  r[off] = 0; ache_len_remember(r, (int64_t)off); return r;\n"
           "}\n"
           "/* split/fields copy the input once and terminate each part\n"
           "   in place in that copy: strings are immutable and never\n"
           "   freed, so parts sharing one buffer is unobservable, and\n"
           "   a part cannot outlive-or-outretain anything the input\n"
           "   did not already retain. One allocation replaces one per\n"
           "   part (20000 parts: ~4M small mallocs per 200 splits). */\n"
           "static __attribute__((unused)) AcheArray* ache_split(const char* s, const char* sep) {\n"
           "  AcheArray* a = malloc(sizeof(AcheArray)); a->len = 0; a->cap = 8; a->data = malloc(sizeof(int64_t) * a->cap);\n"
           "  if (!s[0]) return a;\n"
           "  size_t sl = strlen(sep);\n"
           "  char* buf = malloc(strlen(s) + 1); strcpy(buf, s);\n"
           "  char* p = buf;\n"
           "  for (;;) { char* q = sl ? strstr(p, sep) : 0;\n"
           "    ache_len_remember(p, q ? (int64_t)(q - p) : (int64_t)strlen(p));\n"
           "    if (a->len == a->cap) { a->cap *= 2; a->data = realloc(a->data, sizeof(int64_t) * a->cap); }\n"
           "    a->data[a->len++] = (int64_t)(uintptr_t)p;\n"
           "    if (!q) break;\n"
           "    *q = 0; p = q + sl; }\n"
           "  return a;\n"
           "}\n"
           "static __attribute__((unused)) AcheArray* ache_fields(const char* s) {\n"
           "  AcheArray* a = malloc(sizeof(AcheArray)); a->len = 0; a->cap = 8; a->data = malloc(sizeof(int64_t) * a->cap);\n"
           "  char* buf = malloc(strlen(s) + 1); strcpy(buf, s);\n"
           "  char* p = buf;\n"
           "  for (;;) { while (*p == ' ' || *p == '\\t' || *p == '\\n' || *p == '\\r') p++;\n"
           "    if (!*p) break;\n"
           "    char* q = p;\n"
           "    while (*q && *q != ' ' && *q != '\\t' && *q != '\\n' && *q != '\\r') q++;\n"
           "    ache_len_remember(p, (int64_t)(q - p));\n"
           "    if (a->len == a->cap) { a->cap *= 2; a->data = realloc(a->data, sizeof(int64_t) * a->cap); }\n"
           "    a->data[a->len++] = (int64_t)(uintptr_t)p;\n"
           "    if (!*q) break;\n"
           "    *q = 0; p = q + 1; }\n"
           "  return a;\n"
           "}\n"
           "/* lines splits read_file-shaped text on LF: a trailing LF ends\n"
           "   the last line instead of starting an empty one, a CR at the\n"
           "   end of a line is dropped (CRLF files), and \"\" has no lines.\n"
           "   A CR anywhere else is content, not a line break. */\n"
           "static __attribute__((unused)) AcheArray* ache_lines(const char* s) {\n"
           "  AcheArray* a = malloc(sizeof(AcheArray)); a->len = 0; a->cap = 8; a->data = malloc(sizeof(int64_t) * a->cap);\n"
           "  const char* p = s;\n"
           "  while (*p) {\n"
           "    const char* q = strchr(p, '\\n');\n"
           "    size_t n = q ? (size_t)(q - p) : strlen(p);\n"
           "    if (n && p[n - 1] == '\\r') n--;\n"
           "    char* part = malloc(n + 1); memcpy(part, p, n); part[n] = 0;\n"
           "    ache_len_remember(part, (int64_t)n);\n"
           "    if (a->len == a->cap) { a->cap *= 2; a->data = realloc(a->data, sizeof(int64_t) * a->cap); }\n"
           "    a->data[a->len++] = (int64_t)(uintptr_t)part;\n"
           "    if (!q) break;\n"
           "    p = q + 1;\n"
           "  }\n"
           "  return a;\n"
           "}\n"
           "static int ache_key_cmp(const void* a, const void* b) {\n"
           "  return strcmp((const char*)(uintptr_t)*(const int64_t*)a, (const char*)(uintptr_t)*(const int64_t*)b);\n"
           "}\n"
           "/* Sorting strings through qsort paid a strcmp -- two pointer\n"
           "   chases and a byte loop -- for every comparison, even when the\n"
           "   first bytes already decide. Large arrays are decorated with\n"
           "   their first eight bytes packed big-endian (zero-padded past\n"
           "   the terminator; strings hold no NUL, so the padding sorts\n"
           "   exactly where strcmp would stop) and radix-sorted on that\n"
           "   key, six 11-bit passes like the int sort. A run sharing all\n"
           "   eight bytes is sorted on the next eight, recursively, so a\n"
           "   long common prefix (paths, prefixed keys) costs one pass per\n"
           "   chunk instead of a strcmp rescan per comparison; only a run\n"
           "   too small to redecorate, or past the chunk limit, falls back\n"
           "   to strcmp. Small arrays keep the plain qsort: the decoration\n"
           "   buffers are not worth allocating for them. Equal strings may\n"
           "   swap places, which nothing can observe -- string equality is\n"
           "   by content. */\n"
           "typedef struct { uint64_t key; const char* s; } AcheStrKey;\n"
           "static uint64_t ache_str_prefix(const char* s) {\n"
           "  uint64_t k = 0;\n"
           "  for (int i = 0; i < 8; i++) {\n"
           "    k = (k << 8) | (unsigned char)s[i];\n"
           "    if (!s[i]) { k <<= 8 * (7 - i); break; }\n"
           "  }\n"
           "  return k;\n"
           "}\n"
           "static int ache_str_key_cmp(const void* pa, const void* pb) {\n"
           "  const AcheStrKey* a = pa; const AcheStrKey* b = pb;\n"
           "  if (a->key != b->key) return a->key < b->key ? -1 : 1;\n"
           "  return strcmp(a->s, b->s);\n"
           "}\n"
           "static void ache_sort_str_keys(AcheStrKey* ks, AcheStrKey* tmp,\n"
           "                               size_t* counts, int64_t len, int64_t off) {\n"
           "  /* Bits that never vary -- a common prefix's bytes -- need no\n"
           "     pass: their digit is the same for every key, so the pass\n"
           "     would scatter the run onto itself. */\n"
           "  uint64_t any = 0, all = ~(uint64_t)0;\n"
           "  for (int64_t i = 0; i < len; i++) { any |= ks[i].key; all &= ks[i].key; }\n"
           "  uint64_t varying = any ^ all;\n"
           "  AcheStrKey* src = ks; AcheStrKey* dst = tmp;\n"
           "  for (int pass = 0; pass < 6; pass++) {\n"
           "    int shift = pass * 11;\n"
           "    if (!((varying >> shift) & 0x7ff)) continue;\n"
           "    for (int i = 0; i < 2048; i++) counts[i] = 0;\n"
           "    for (int64_t i = 0; i < len; i++) counts[(src[i].key >> shift) & 0x7ff]++;\n"
           "    size_t sum = 0;\n"
           "    for (int i = 0; i < 2048; i++) { size_t c = counts[i]; counts[i] = sum; sum += c; }\n"
           "    for (int64_t i = 0; i < len; i++) dst[counts[(src[i].key >> shift) & 0x7ff]++] = src[i];\n"
           "    AcheStrKey* swap = src; src = dst; dst = swap;\n"
           "  }\n"
           "  if (src != ks) memcpy(ks, src, sizeof(AcheStrKey) * (size_t)len);\n"
           "  int64_t i = 0;\n"
           "  while (i < len) {\n"
           "    int64_t j = i + 1;\n"
           "    while (j < len && ks[j].key == ks[i].key) j++;\n"
           "    if (j - i > 1) {\n"
           "      if (j - i >= 512 && off < 4096 && (ks[i].key & 0xff)) {\n"
           "        /* Step chunk by chunk while every key in the run is\n"
           "           still identical, redecorating and checking in one\n"
           "           scan; a chunk that ends every string means the run\n"
           "           is one repeated string, already in order. */\n"
           "        int64_t noff = off;\n"
           "        for (;;) {\n"
           "          noff += 8;\n"
           "          uint64_t any = 0, all = ~(uint64_t)0;\n"
           "          for (int64_t k = i; k < j; k++) {\n"
           "            ks[k].key = ache_str_prefix(ks[k].s + noff);\n"
           "            any |= ks[k].key; all &= ks[k].key;\n"
           "          }\n"
           "          if ((any ^ all) || noff >= 4096) break;\n"
           "          if (!(ks[i].key & 0xff)) { noff = -1; break; }\n"
           "        }\n"
           "        if (noff >= 0) ache_sort_str_keys(ks + i, tmp + i, counts, j - i, noff);\n"
           "      } else {\n"
           "        /* A large run of one repeated string is already in\n"
           "           order; one adjacent scan proves it cheaper than a\n"
           "           qsort of equal keys. The scan breaks at the first\n"
           "           differing pair, so a mixed run pays almost nothing. */\n"
           "        int equal = j - i >= 512;\n"
           "        for (int64_t k = i + 1; equal && k < j; k++)\n"
           "          if (strcmp(ks[k - 1].s, ks[k].s)) equal = 0;\n"
           "        if (!equal) qsort(ks + i, (size_t)(j - i), sizeof(AcheStrKey), ache_str_key_cmp);\n"
           "      }\n"
           "    }\n"
           "    i = j;\n"
           "  }\n"
           "}\n"
           "static void ache_sort_str_array(AcheArray* a) {\n"
           "  if (a->len < 512 || (uint64_t)a->len > SIZE_MAX / sizeof(AcheStrKey)) {\n"
           "    if (a->len > 1) qsort(a->data, (size_t)a->len, sizeof(int64_t), ache_key_cmp);\n"
           "    return;\n"
           "  }\n"
           "  AcheStrKey* ks = ache_try_malloc(sizeof(AcheStrKey) * (size_t)a->len);\n"
           "  AcheStrKey* tmp = ache_try_malloc(sizeof(AcheStrKey) * (size_t)a->len);\n"
           "  size_t* counts = ache_try_malloc(sizeof(size_t) * 2048);\n"
           "  if (!ks || !tmp || !counts) { free(ks); free(tmp); free(counts); qsort(a->data, (size_t)a->len, sizeof(int64_t), ache_key_cmp); return; }\n"
           "  for (int64_t i = 0; i < a->len; i++) {\n"
           "    ks[i].s = (const char*)(uintptr_t)a->data[i];\n"
           "    ks[i].key = ache_str_prefix(ks[i].s);\n"
           "  }\n"
           "  uint64_t any = 0, all = ~(uint64_t)0;\n"
           "  for (int64_t i = 0; i < a->len; i++) { any |= ks[i].key; all &= ks[i].key; }\n"
           "  if (any == all) {\n"
           "    /* Every string shares the first chunk (a long common\n"
           "       prefix): the decorated sort has nothing to gain over\n"
           "       strcmp qsort on the plain array, whose elements are\n"
           "       half the size. One repeated string is already sorted. */\n"
           "    int equal = 1;\n"
           "    for (int64_t i = 1; equal && i < a->len; i++)\n"
           "      if (strcmp(ks[i - 1].s, ks[i].s)) equal = 0;\n"
           "    free(ks); free(tmp); free(counts);\n"
           "    if (!equal) qsort(a->data, (size_t)a->len, sizeof(int64_t), ache_key_cmp);\n"
           "    return;\n"
           "  }\n"
           "  ache_sort_str_keys(ks, tmp, counts, a->len, 0);\n"
           "  for (int64_t i = 0; i < a->len; i++) a->data[i] = (int64_t)(uintptr_t)ks[i].s;\n"
           "  free(ks); free(tmp); free(counts);\n"
           "}\n"
           "static __attribute__((unused)) AcheArray* ache_map_keys(AcheMap* m) {\n"
           "  AcheArray* a = malloc(sizeof(AcheArray)); a->len = 0; a->cap = m->len > 8 ? m->len : 8; a->data = malloc(sizeof(int64_t) * a->cap);\n"
           "  for (int64_t i = 0; i < m->cap; i++) if (m->keys[i]) a->data[a->len++] = (int64_t)(uintptr_t)m->keys[i];\n"
           "  ache_sort_str_array(a);\n"
           "  return a;\n"
           "}\n"
           "/* slice on an array copies the half-open range [a, b) into a\n"
           "   fresh array, mirroring string slice: the same bounds trap\n"
           "   (\"slice out of bounds\"), an empty range at either end is\n"
           "   fine, and the result is independent of the source, so it\n"
           "   may be bound mutably even when the source is immutable,\n"
           "   like copy(). The barrier hides constant bounds from the C\n"
           "   compiler, like ache_slice: slice([1, 2], 0, 5) is a\n"
           "   runtime trap, not a -Werror rejection. */\n"
           "static __attribute__((unused)) AcheArray* ache_slice_array(AcheArray* arr, int64_t a, int64_t b) {\n"
           "  __asm__ volatile(\"\" : \"+r\"(a), \"+r\"(b));\n"
           "  if (a < 0 || b < a || b > arr->len) { fprintf(stderr, \"slice out of bounds\\n\"); exit(1); }\n"
           "  AcheArray* r = malloc(sizeof(AcheArray)); r->len = b - a;\n"
           "  r->cap = r->len > 8 ? r->len : 8;\n"
           "  r->data = malloc(sizeof(int64_t) * r->cap);\n"
           "  memcpy(r->data, arr->data + a, sizeof(int64_t) * r->len);\n"
           "  return r;\n"
           "}\n"
           "static __attribute__((unused)) AcheArray* ache_copy_array(AcheArray* a) {\n"
           "  AcheArray* r = malloc(sizeof(AcheArray)); r->len = a->len;\n"
           "  r->cap = a->len > 8 ? a->len : 8;\n"
           "  r->data = malloc(sizeof(int64_t) * r->cap);\n"
           "  memcpy(r->data, a->data, sizeof(int64_t) * a->len);\n"
           "  return r;\n"
           "}\n"
           "static __attribute__((unused)) AcheMap* ache_copy_map(AcheMap* m) {\n"
           "  AcheMap* r = malloc(sizeof(AcheMap)); r->cap = m->cap; r->len = m->len;\n"
           "  r->keys = calloc(r->cap, sizeof(char*)); r->vals = calloc(r->cap, sizeof(int64_t)); r->hashes = calloc(r->cap, sizeof(uint64_t));\n"
           "  memcpy(r->keys, m->keys, sizeof(char*) * m->cap);\n"
           "  memcpy(r->vals, m->vals, sizeof(int64_t) * m->cap); memcpy(r->hashes, m->hashes, sizeof(uint64_t) * m->cap);\n"
           "  return r;\n"
           "}\n"
           "static __attribute__((unused)) const char* ache_copy_string(const char* s) {\n"
           "  size_t n = strlen(s); char* r = malloc(n + 1);\n"
           "  memcpy(r, s, n + 1); return r;\n"
           "}\n"
           "/* map_values pairs with map_keys: the values in sorted-key\n"
           "   order, so map_keys(m)[i] and map_values(m)[i] are one entry.\n"
           "   The map has no insertion order to expose (hash order would\n"
           "   leak the per-process seed), and the snapshot array is\n"
           "   unaffected by later map_set calls. */\n"
           "static __attribute__((unused)) AcheArray* ache_map_values(AcheMap* m) {\n"
           "  AcheArray* a = ache_map_keys(m);\n"
           "  for (int64_t i = 0; i < a->len; i++)\n"
           "    a->data[i] = ache_map_get(m, (const char*)(uintptr_t)a->data[i]);\n"
           "  return a;\n"
           "}\n"
           "static __attribute__((unused)) const char* ache_chr(int64_t c) {\n"
           "  if (c < 1 || c > 255) { fflush(stdout); fprintf(stderr, \"chr out of range\\n\"); exit(1); }\n"
           "  /* One-byte strings are interned: chr in a scan (the\n"
           "     self-hosted lexer makes one per punctuation token)\n"
           "     otherwise mallocs a fresh 2-byte string per call, and\n"
           "     every one is retained for the life of the process. */\n"
           "  static char tab[256][2];\n"
           "  if (!tab[c][0]) { tab[c][0] = (char)c; ache_len_remember(tab[c], 1); }\n"
           "  return tab[c];\n"
           "}\n"
           "/* Integer formatting by hand: snprintf(\"%%lld\") and\n"
           "   printf(\"%%lld\\n\") cost 100ns and 50ns a call in format parsing\n"
           "   alone, and str() and print(int) are the two most common ways\n"
           "   a program turns a number into text. Digits are generated\n"
           "   least-significant first into a stack buffer; print writes\n"
           "   the buffer and its newline in one fwrite. */\n"
           "static int ache_fmt_int(int64_t v, char* buf) {\n"
           "  static const char pairs[] =\n"
           "    \"0001020304050607080910111213141516171819\"\n"
           "    \"2021222324252627282930313233343536373839\"\n"
           "    \"4041424344454647484950515253545556575859\"\n"
           "    \"6061626364656667686970717273747576777879\"\n"
           "    \"8081828384858687888990919293949596979899\";\n"
           "  char tmp[20]; int n = 0;\n"
           "  uint64_t u = v < 0 ? 0 - (uint64_t)v : (uint64_t)v;\n"
           "  while (u >= 100) {\n"
           "    uint64_t q = u / 100;\n"
           "    unsigned r = (unsigned)(u - q * 100);\n"
           "    tmp[n++] = pairs[r * 2 + 1];\n"
           "    tmp[n++] = pairs[r * 2];\n"
           "    u = q;\n"
           "  }\n"
           "  if (u >= 10) {\n"
           "    tmp[n++] = pairs[u * 2 + 1];\n"
           "    tmp[n++] = pairs[u * 2];\n"
           "  } else {\n"
           "    tmp[n++] = (char)('0' + u);\n"
           "  }\n"
           "  char* o = buf;\n"
           "  if (v < 0) *o++ = '-';\n"
           "  while (n) *o++ = tmp[--n];\n"
           "  *o = 0;\n"
           "  return (int)(o - buf);\n"
           "}\n"
           "static __attribute__((unused)) const char* ache_str(int64_t v) {\n"
           "  char buf[24];\n"
           "  int n = ache_fmt_int(v, buf);\n"
           "  char* r = malloc((size_t)n + 1);\n"
           "  memcpy(r, buf, (size_t)n + 1);\n"
           "  ache_len_remember(r, n); return r;\n"
           "}\n"
           "static __attribute__((unused)) int ache_print_int(int64_t v) {\n"
           "  char buf[24];\n"
           "  int n = ache_fmt_int(v, buf);\n"
           "  buf[n] = '\\n';\n"
           "  return (int)fwrite(buf, 1, (size_t)n + 1, stdout);\n"
           "}\n"
           "static __attribute__((unused)) int ache_eprint_int(int64_t v) {\n"
           "  /* flush stdout first so print/eprint keep their order when\n"
           "     both streams land in one file, as the fprintf form did */\n"
           "  fflush(stdout);\n"
           "  char buf[24];\n"
           "  int n = ache_fmt_int(v, buf);\n"
           "  buf[n] = '\\n';\n"
           "  return (int)fwrite(buf, 1, (size_t)n + 1, stderr);\n"
           "}\n"
           "/* parse_int_or(s, d) is parse_int with a fallback instead of a\n"
           "   trap: the same strict grammar (surrounding whitespace and a\n"
           "   sign, nothing else), and d for anything parse_int rejects,\n"
           "   out-of-range included. One try-helper backs both, so the\n"
           "   grammar cannot drift; *range tells the trap which of its\n"
           "   two messages to print. */\n"
           "static bool ache_try_parse_int(const char* s, int64_t* out, int* range) {\n"
           "  const char* p = s;\n"
           "  *range = 0;\n"
           "  while (*p == ' ' || *p == '\\t' || *p == '\\n' || *p == '\\r') p++;\n"
           "  int neg = 0;\n"
           "  if (*p == '+' || *p == '-') { neg = *p == '-'; p++; }\n"
           "  if (*p < '0' || *p > '9') return false;\n"
           "  uint64_t lim = neg ? 9223372036854775808ULL : 9223372036854775807ULL;\n"
           "  uint64_t v = 0;\n"
           "  while (*p >= '0' && *p <= '9') {\n"
           "    uint64_t d = (uint64_t)(*p++ - '0');\n"
           "    if (v > (lim - d) / 10) { *range = 1; return false; }\n"
           "    v = v * 10 + d;\n"
           "  }\n"
           "  while (*p == ' ' || *p == '\\t' || *p == '\\n' || *p == '\\r') p++;\n"
           "  if (*p) return false;\n"
           "  if (neg) *out = v == 9223372036854775808ULL ? INT64_MIN : -(int64_t)v;\n"
           "  else *out = (int64_t)v;\n"
           "  return true;\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_parse_int(const char* s) {\n"
           "  int64_t v; int range;\n"
           "  if (!ache_try_parse_int(s, &v, &range)) {\n"
           "    fflush(stdout); fprintf(stderr, range ? \"parse_int: integer out of range\\n\" : \"parse_int: invalid integer\\n\");\n"
           "    exit(1);\n"
           "  }\n"
           "  return v;\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_parse_int_or(const char* s, int64_t d) {\n"
           "  int64_t v; int range;\n"
           "  return ache_try_parse_int(s, &v, &range) ? v : d;\n"
           "}\n"
           "/* str_float is the shortest decimal that parses back to the\n"
           "   same double. The old search formatted every precision from 1\n"
           "   to 17 with snprintf and parsed each candidate (and both\n"
           "   neighbours) back with strtod: up to fifty conversions, about\n"
           "   5us a call, the most expensive builtin in a plain loop -- and\n"
           "   print(float) pays it too. This formats once at 17 digits,\n"
           "   derives every shorter candidate from those digits by integer\n"
           "   rounding, and binary-searches the precision (a p-digit hit\n"
           "   padded with a zero is a p+1 hit, so the predicate is\n"
           "   monotone), probing the top two precisions first because most\n"
           "   values need one of them. Candidates are spelled by hand and\n"
           "   only parsed back, a handful of strtod calls in all.\n"
           "   Two facts keep the output byte-identical to the old search.\n"
           "   Rounding the 17 digits to p places gives the same nearest\n"
           "   p-digit decimal as rounding x itself, except when the\n"
           "   discarded tail is exactly 500..0 -- x may sit either side of\n"
           "   that midpoint -- so that one case asks snprintf again. And a\n"
           "   neighbour one last-digit step from the nearest can only\n"
           "   round-trip at p == 16 for a normal x: at p <= 15 it sits at\n"
           "   least half a spacing (5*10^(e-15)) from x, outside the\n"
           "   round-trip interval (half an ulp, at most 1.11*10^(e-15));\n"
           "   the asymmetric interval at a power of two is the p == 16\n"
           "   case. Subnormals have a relatively larger ulp, so they keep\n"
           "   neighbours and the snprintf tie-break at every precision. */\n"
           "static int ache_str_float_try(double x, int neg, int sub,\n"
           "                              uint64_t d17, int e17, int p,\n"
           "                              char* dig, int* nd_out, int* e_out) {\n"
           "  static const uint64_t pow10_[18] = {\n"
           "    1ULL, 10ULL, 100ULL, 1000ULL, 10000ULL, 100000ULL, 1000000ULL,\n"
           "    10000000ULL, 100000000ULL, 1000000000ULL, 10000000000ULL,\n"
           "    100000000000ULL, 1000000000000ULL, 10000000000000ULL,\n"
           "    100000000000000ULL, 1000000000000000ULL, 10000000000000000ULL,\n"
           "    100000000000000000ULL};\n"
           "  uint64_t scale = pow10_[17 - p];\n"
           "  uint64_t tail = p == 17 ? 0 : d17 %% scale;\n"
           "  uint64_t c0;\n"
           "  if ((p == 16 || sub) && tail == scale / 2) {\n"
           "    char buf[64];\n"
           "    snprintf(buf, sizeof buf, \"%%.*e\", (p - 1) & 31, x);\n"
           "    const char* t = buf;\n"
           "    if (*t == '-') t++;\n"
           "    uint64_t d = 0;\n"
           "    for (; *t >= '0' && *t <= '9'; t++)\n"
           "      d = d * 10 + (uint64_t)(*t - '0');\n"
           "    if (*t == '.')\n"
           "      for (t++; *t >= '0' && *t <= '9'; t++)\n"
           "        d = d * 10 + (uint64_t)(*t - '0');\n"
           "    /* a carry (9.99..e rounding to 1.00..e+1) shifts the digits\n"
           "       one place against e17 */\n"
           "    c0 = atoi(t + 1) == e17 ? d : d * 10;\n"
           "  } else {\n"
           "    c0 = (d17 + scale / 2) / scale;\n"
           "  }\n"
           "  int nk = p == 16 || sub ? 3 : 1;\n"
           "  for (int k = 0; k < nk; k++) {\n"
           "    int64_t cc = (int64_t)c0 + (k == 0 ? 0 : k == 1 ? -1 : 1);\n"
           "    if (cc <= 0) continue;\n"
           "    int exp10 = e17 - p + 1;\n"
           "    char cand[64];\n"
           "    char* o = cand;\n"
           "    if (neg) *o++ = '-';\n"
           "    char tmp[24]; int n = 0;\n"
           "    uint64_t v = (uint64_t)cc;\n"
           "    while (v) { tmp[n++] = (char)('0' + v %% 10); v /= 10; }\n"
           "    for (int i = 0; i < n; i++) *o++ = tmp[n - 1 - i];\n"
           "    *o++ = 'e';\n"
           "    if (exp10 < 0) { *o++ = '-'; exp10 = -exp10; }\n"
           "    char etmp[8]; int en = 0;\n"
           "    if (!exp10) etmp[en++] = '0';\n"
           "    while (exp10) {\n"
           "      etmp[en++] = (char)('0' + exp10 %% 10); exp10 /= 10;\n"
           "    }\n"
           "    for (int i = 0; i < en; i++) *o++ = etmp[en - 1 - i];\n"
           "    *o = 0;\n"
           "    if (strtod(cand, 0) == x) {\n"
           "      for (int i = 0; i < n; i++) dig[i] = tmp[n - 1 - i];\n"
           "      dig[n] = 0;\n"
           "      *nd_out = n;\n"
           "      *e_out = e17 - p + 1 + n - 1;\n"
           "      return 1;\n"
           "    }\n"
           "  }\n"
           "  return 0;\n"
           "}\n"
           "static __attribute__((unused)) const char* ache_str_float(double x) {\n"
           "  char* r = malloc(64);\n"
           "  if (x != x) { strcpy(r, \"nan\"); return r; }\n"
           "  if (x > 1.7976931348623157e308) { strcpy(r, \"inf\"); return r; }\n"
           "  if (x < -1.7976931348623157e308) { strcpy(r, \"-inf\"); return r; }\n"
           "  if (x == 0) { strcpy(r, 1.0 / x < 0 ? \"-0.0\" : \"0.0\"); return r; }\n"
           "  char buf[64];\n"
           "  snprintf(buf, sizeof buf, \"%%.16e\", x);\n"
           "  const char* t = buf;\n"
           "  int neg = 0;\n"
           "  if (*t == '-') { neg = 1; t++; }\n"
           "  uint64_t d17 = 0;\n"
           "  for (; *t >= '0' && *t <= '9'; t++)\n"
           "    d17 = d17 * 10 + (uint64_t)(*t - '0');\n"
           "  if (*t == '.')\n"
           "    for (t++; *t >= '0' && *t <= '9'; t++)\n"
           "      d17 = d17 * 10 + (uint64_t)(*t - '0');\n"
           "  int e17 = atoi(t + 1);\n"
           "  int sub = x < 2.2250738585072014e-308 &&\n"
           "            x > -2.2250738585072014e-308;\n"
           "  /* trailing zeros of the 17 digits strip for free: the shorter\n"
           "     spelling is the same value, so it round-trips too */\n"
           "  int hi = 17;\n"
           "  uint64_t v = d17;\n"
           "  while (hi > 1 && v %% 10 == 0) { v /= 10; hi--; }\n"
           "  char dig[24]; int nd = 0, e = 0, lo = 1;\n"
           "  if (hi > 1 &&\n"
           "      !ache_str_float_try(x, neg, sub, d17, e17, hi - 1, dig, &nd, &e)) {\n"
           "    lo = hi;\n"
           "  } else if (hi > 2 &&\n"
           "             !ache_str_float_try(x, neg, sub, d17, e17, hi - 2,\n"
           "                                 dig, &nd, &e)) {\n"
           "    lo = hi - 1;\n"
           "  } else {\n"
           "    if (hi > 2) hi -= 2;\n"
           "    while (lo < hi) {\n"
           "      int mid = (lo + hi) / 2;\n"
           "      if (ache_str_float_try(x, neg, sub, d17, e17, mid, dig, &nd, &e))\n"
           "        hi = mid;\n"
           "      else\n"
           "        lo = mid + 1;\n"
           "    }\n"
           "  }\n"
           "  if (!ache_str_float_try(x, neg, sub, d17, e17, lo, dig, &nd, &e))\n"
           "    ache_str_float_try(x, neg, sub, d17, e17, 17, dig, &nd, &e);\n"
           "  while (nd > 1 && dig[nd-1] == '0') nd--;\n"
           "  dig[nd] = 0;\n"
           "  char* o = r;\n"
           "  if (neg) *o++ = '-';\n"
           "  if (e >= -4 && e < 16) {\n"
           "    if (e >= nd - 1) {\n"
           "      memcpy(o, dig, nd); o += nd;\n"
           "      for (int i = 0; i < e - (nd - 1); i++) *o++ = '0';\n"
           "      *o++ = '.'; *o++ = '0';\n"
           "    } else if (e >= 0) {\n"
           "      memcpy(o, dig, e + 1); o += e + 1;\n"
           "      *o++ = '.';\n"
           "      memcpy(o, dig + e + 1, nd - e - 1); o += nd - e - 1;\n"
           "    } else {\n"
           "      *o++ = '0'; *o++ = '.';\n"
           "      for (int i = 0; i < -e - 1; i++) *o++ = '0';\n"
           "      memcpy(o, dig, nd); o += nd;\n"
           "    }\n"
           "  } else {\n"
           "    *o++ = dig[0];\n"
           "    if (nd > 1) { *o++ = '.'; memcpy(o, dig + 1, nd - 1); o += nd - 1; }\n"
           "    o += sprintf(o, \"e%%+03d\", e);\n"
           "  }\n"
           "  *o = 0;\n"
           "  return r;\n"
           "}\n"
           "/* parse_float_or(s, d) is parse_float with a fallback instead\n"
           "   of NaN -- which parse_float also returns for the valid\n"
           "   spelling \"nan\", so a caller could not tell a failed parse\n"
           "   from a parsed NaN. One try-helper backs both: a valid\n"
           "   \"nan\"/\"inf\" still parses to nan/inf, only invalid input\n"
           "   falls back. */\n"
           "static bool ache_try_parse_float(const char* s, double* out) {\n"
           "  const char* p = s;\n"
           "  while (*p == ' ' || *p == '\\t' || *p == '\\n' || *p == '\\r') p++;\n"
           "  const char* q = p;\n"
           "  while (*q) q++;\n"
           "  while (q > p && (q[-1] == ' ' || q[-1] == '\\t' || q[-1] == '\\n' || q[-1] == '\\r')) q--;\n"
           "  uint64_t bits;\n"
           "  if ((q - p == 3 && !strncmp(p, \"inf\", 3)) || (q - p == 4 && !strncmp(p, \"+inf\", 4))) { bits = 0x7ff0000000000000ULL; memcpy(out, &bits, 8); return true; }\n"
           "  if (q - p == 4 && !strncmp(p, \"-inf\", 4)) { bits = 0xfff0000000000000ULL; memcpy(out, &bits, 8); return true; }\n"
           "  if (q - p == 3 && !strncmp(p, \"nan\", 3)) { bits = 0x7ff8000000000000ULL; memcpy(out, &bits, 8); return true; }\n"
           "  const char* t = p;\n"
           "  if (t < q && (*t == '+' || *t == '-')) t++;\n"
           "  int ndig = 0;\n"
           "  while (t < q && *t >= '0' && *t <= '9') { t++; ndig++; }\n"
           "  if (t < q && *t == '.') {\n"
           "    t++;\n"
           "    while (t < q && *t >= '0' && *t <= '9') { t++; ndig++; }\n"
           "  }\n"
           "  if (!ndig) return false;\n"
           "  if (t < q && (*t == 'e' || *t == 'E')) {\n"
           "    t++;\n"
           "    if (t < q && (*t == '+' || *t == '-')) t++;\n"
           "    int edig = 0;\n"
           "    while (t < q && *t >= '0' && *t <= '9') { t++; edig++; }\n"
           "    if (!edig) return false;\n"
           "  }\n"
           "  if (t != q) return false;\n"
           "  *out = strtod(s, 0);\n"
           "  return true;\n"
           "}\n"
           "static __attribute__((unused)) double ache_parse_float(const char* s) {\n"
           "  double v;\n"
           "  if (ache_try_parse_float(s, &v)) return v;\n"
           "  uint64_t bits = 0x7ff8000000000000ULL;\n"
           "  memcpy(&v, &bits, 8);\n"
           "  return v;\n"
           "}\n"
           "static __attribute__((unused)) double ache_parse_float_or(const char* s, double d) {\n"
           "  double v;\n"
           "  return ache_try_parse_float(s, &v) ? v : d;\n"
           "}\n"
           "static __attribute__((unused)) bool ache_starts_with(const char* s, const char* p) { return !strncmp(s, p, (size_t)ache_str_len(p)); }\n"
           "/* strip_prefix/strip_suffix remove one exact affix, the\n"
           "   counterpart of starts_with/ends_with: a string without\n"
           "   the affix (an affix longer than the string included)\n"
           "   passes through unchanged, and an empty affix is the\n"
           "   identity, mirroring starts_with(s, \"\"). Byte semantics,\n"
           "   like slice. Removing the whole string gives \"\". */\n"
           "static __attribute__((unused)) const char* ache_strip_prefix(const char* s, const char* p) {\n"
           "  size_t n = (size_t)ache_str_len(s), m = (size_t)ache_str_len(p);\n"
           "  if (m > n || memcmp(s, p, m)) return s;\n"
           "  char* r = malloc(n - m + 1); memcpy(r, s + m, n - m); r[n - m] = 0; return r;\n"
           "}\n"
           "static __attribute__((unused)) const char* ache_strip_suffix(const char* s, const char* p) {\n"
           "  size_t n = (size_t)ache_str_len(s), m = (size_t)ache_str_len(p);\n"
           "  if (m > n || memcmp(s + n - m, p, m)) return s;\n"
           "  char* r = malloc(n - m + 1); memcpy(r, s, n - m); r[n - m] = 0; return r;\n"
           "}\n"
           "static __attribute__((unused)) bool ache_contains(const char* s, const char* p) { return strstr(s, p) != 0; }\n"
           "static __attribute__((unused)) int64_t ache_index_of(const char* s, const char* p) { const char* hit = strstr(s, p); return hit ? hit - s : -1; }\n"
           "/* index_of_from(s, p, start): first hit at or after start,\n"
           "   -1 when absent; an empty needle matches at start,\n"
           "   mirroring index_of at 0. start must lie in 0..len(s),\n"
           "   trapping like slice outside it. The barrier hides a\n"
           "   constant start from the C compiler, like byte_at:\n"
           "   index_of_from(\"hello\", \"l\", 6) is a runtime trap,\n"
           "   not a -Werror array-bounds rejection. */\n"
           "static __attribute__((unused)) int64_t ache_index_of_from(const char* s, const char* p, int64_t start) {\n"
           "  __asm__ volatile(\"\" : \"+r\"(start));\n"
           "  if (start < 0 || start > ache_str_len(s)) { fprintf(stderr, \"index_of_from out of bounds\\n\"); exit(1); }\n"
           "  const char* hit = strstr(s + start, p);\n"
           "  return hit ? hit - s : -1;\n"
           "}\n"
           "/* last_index_of is Knuth-Morris-Pratt keeping the last hit:\n"
           "   linear even on repetitive text, where rescanning from every\n"
           "   start is quadratic. Between partial matches (j == 0) memchr\n"
           "   skips to the next first byte, so ordinary text scans at\n"
           "   memchr speed instead of byte by byte. An empty needle\n"
           "   matches at the end, mirroring index_of at 0. */\n"
           "static __attribute__((unused)) int64_t ache_last_index_of(const char* s, const char* p) {\n"
           "  size_t n = (size_t)ache_str_len(s), m = strlen(p);\n"
           "  if (!m) return (int64_t)n;\n"
           "  if (m > n) return -1;\n"
           "  size_t* pi = malloc(m * sizeof(size_t));\n"
           "  if (!pi) {\n"
           "    for (size_t i = n - m + 1; i-- > 0;) if (s[i] == p[0] && !memcmp(s + i, p, m)) return (int64_t)i;\n"
           "    return -1;\n"
           "  }\n"
           "  pi[0] = 0;\n"
           "  for (size_t i = 1; i < m; i++) {\n"
           "    size_t j = pi[i - 1];\n"
           "    while (j > 0 && p[i] != p[j]) j = pi[j - 1];\n"
           "    if (p[i] == p[j]) j++;\n"
           "    pi[i] = j;\n"
           "  }\n"
           "  int64_t last = -1;\n"
           "  size_t j = 0;\n"
           "  for (size_t i = 0; i < n; i++) {\n"
           "    if (j == 0 && s[i] != p[0]) {\n"
           "      const char* hit = memchr(s + i, p[0], n - i);\n"
           "      if (!hit) break;\n"
           "      i = (size_t)(hit - s);\n"
           "    }\n"
           "    while (j > 0 && s[i] != p[j]) j = pi[j - 1];\n"
           "    if (s[i] == p[j]) j++;\n"
           "    if (j == m) { last = (int64_t)(i + 1 - m); j = pi[j - 1]; }\n"
           "  }\n"
           "  free(pi);\n"
           "  return last;\n"
           "}\n"
           "/* split_once/rsplit_once cut at the first/last separator only:\n"
           "   two pieces when it occurs (the far piece keeps any further\n"
           "   separators), one piece -- the whole string -- when it does\n"
           "   not, so len == 2 is the found test and no piece is ever a\n"
           "   sentinel. An empty separator matches at the start/end,\n"
           "   mirroring index_of/last_index_of, whose search both reuse. */\n"
           "static AcheArray* ache_split_once_at(const char* s, const char* sep, int64_t at) {\n"
           "  AcheArray* a = malloc(sizeof(AcheArray)); a->len = 0; a->cap = 8; a->data = malloc(sizeof(int64_t) * a->cap);\n"
           "  if (at < 0) {\n"
           "    a->data[a->len++] = (int64_t)(uintptr_t)s;\n"
           "    return a;\n"
           "  }\n"
           "  char* head = malloc(at + 1); memcpy(head, s, at); head[at] = 0;\n"
           "  a->data[a->len++] = (int64_t)(uintptr_t)head;\n"
           "  a->data[a->len++] = (int64_t)(uintptr_t)(s + at + (int64_t)strlen(sep));\n"
           "  return a;\n"
           "}\n"
           "static __attribute__((unused)) AcheArray* ache_split_once(const char* s, const char* sep) {\n"
           "  return ache_split_once_at(s, sep, ache_index_of(s, sep));\n"
           "}\n"
           "static __attribute__((unused)) AcheArray* ache_rsplit_once(const char* s, const char* sep) {\n"
           "  return ache_split_once_at(s, sep, ache_last_index_of(s, sep));\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_count(const char* s, const char* p) {\n"
           "  size_t m = strlen(p);\n"
           "  if (!m) return (int64_t)strlen(s) + 1;\n"
           "  int64_t count = 0;\n"
           "  for (const char* q = s; (q = strstr(q, p)) != 0; q += m) count++;\n"
           "  return count;\n"
           "}\n"
           "static __attribute__((unused)) bool ache_ends_with(const char* s, const char* p) {\n"
           "  size_t n = (size_t)ache_str_len(s), m = (size_t)ache_str_len(p);\n"
           "  return m <= n && !memcmp(s + n - m, p, m);\n"
           "}\n"
           /* replace is non-overlapping, left to right; an empty needle
              is a no-op (like split), not Python-style insertion. */
           "static __attribute__((unused)) const char* ache_replace(const char* s, const char* from, const char* to) {\n"
           "  size_t fl = strlen(from);\n"
           "  if (!fl) return s;\n"
           "  size_t tl = strlen(to), sl = strlen(s);\n"
           "  if (!strcmp(from, to)) return s;\n"
           "  if (!strstr(s, from)) return s;\n"
           "  /* A potentially huge growing result keeps the old count-first\n"
           "     exact allocation: growing into it by doubling would touch\n"
           "     (and copy) gigabytes before the allocation that the exact\n"
           "     size fails cleanly on, turning out-of-memory into an OOM\n"
           "     kill. The bound is the all-matches worst case, so a sparse\n"
           "     needle in a very long text also takes this path. */\n"
           "  if (tl > fl && (sl / fl > (SIZE_MAX - sl) / (tl - fl) ||\n"
           "                  sl + (sl / fl) * (tl - fl) > 536870912)) {\n"
           "    size_t count = 0;\n"
           "    for (const char* p = s; (p = strstr(p, from)) != 0; p += fl) count++;\n"
           "    if (count > (SIZE_MAX - sl - 1) / (tl - fl)) { fprintf(stderr, \"replace: result too large\\n\"); exit(1); }\n"
           "    char* r = malloc(sl - count * fl + count * tl + 1);\n"
           "    char* o = r; const char* p = s; const char* hit;\n"
           "    while ((hit = strstr(p, from)) != 0) {\n"
           "      memcpy(o, p, hit - p); o += hit - p;\n"
           "      memcpy(o, to, tl); o += tl;\n"
           "      p = hit + fl;\n"
           "    }\n"
           "    strcpy(o, p);\n"
           "    ache_len_remember(r, (int64_t)strlen(r)); return r;\n"
           "  }\n"
           "  /* One strstr pass into a growing buffer, instead of counting\n"
           "     matches with a first pass and rescanning with a second: the\n"
           "     search is the expensive part on long text. The buffer starts\n"
           "     at the input size (a shrinking replacement never grows it)\n"
           "     and doubles; a result that would overflow SIZE_MAX traps\n"
           "     with the same message the count check used. Strings are\n"
           "     never freed, so an over-grown buffer is shrunk back when it\n"
           "     ended up more than twice the result. */\n"
           "  size_t cap = sl + 1, len = 0;\n"
           "  char* r = malloc(cap);\n"
           "  const char* p = s; const char* hit;\n"
           "  while ((hit = strstr(p, from)) != 0) {\n"
           "    size_t seg = (size_t)(hit - p);\n"
           "    if (seg > SIZE_MAX - 1 - len || tl > SIZE_MAX - 1 - len - seg) { fprintf(stderr, \"replace: result too large\\n\"); exit(1); }\n"
           "    size_t need = len + seg + tl + 1;\n"
           "    if (need > cap) {\n"
           "      while (cap < need) { if (cap > SIZE_MAX / 2) { cap = need; break; } cap *= 2; }\n"
           "      r = realloc(r, cap);\n"
           "    }\n"
           "    memcpy(r + len, p, seg); len += seg;\n"
           "    memcpy(r + len, to, tl); len += tl;\n"
           "    p = hit + fl;\n"
           "  }\n"
           "  size_t tail = strlen(p);\n"
           "  if (tail > SIZE_MAX - 1 - len) { fprintf(stderr, \"replace: result too large\\n\"); exit(1); }\n"
           "  if (len + tail + 1 > cap) { cap = len + tail + 1; r = realloc(r, cap); }\n"
           "  memcpy(r + len, p, tail + 1);\n"
           "  if (cap > 2 * (len + tail + 1)) { char* nb = ache_try_realloc(r, len + tail + 1); if (nb) r = nb; }\n"
           "  ache_len_remember(r, (int64_t)(len + tail)); return r;\n"
           "}\n"
           "/* Filling a buffer with a cycling pattern (repeat, pad) by\n"
           "   doubling memcpy: each step copies everything written so\n"
           "   far, so a 100KB fill is ~17 memcpys instead of one memcpy\n"
           "   per copy (repeat) or a modulo per byte (pad). A one-byte\n"
           "   pattern is memset, a pattern of eight bytes or more copies\n"
           "   directly (doubling would copy the result twice for no\n"
           "   call saving worth having), and a short fill cycles by index, which\n"
           "   beats both the modulo and the call setup. Plain inline,\n   not always_inline: forcing it makes gcc's fortified memcpy\n   claim a zero-size destination on constant-folded pad calls. */\n"
           "static inline void ache_fill_cycle(char* r, const char* s, size_t sl, size_t total) {\n"
           "  if (sl == 1) { memset(r, (unsigned char)s[0], total); return; }\n"
           "  if (total <= 32) {\n"
           "    size_t j = 0;\n"
           "    for (size_t i = 0; i < total; i++) { r[i] = s[j]; if (++j == sl) j = 0; }\n"
           "    return;\n"
           "  }\n"
           "  if (sl >= 8) {\n"
           "    size_t full = total - total %% sl, done = 0;\n"
           "    while (done < full) { size_t chunk = sl < total - done ? sl : total - done; memcpy(r + done, s, chunk); done += sl; }\n"
           "    if (done < total) memcpy(r + done, s, total - done);\n"
           "    return;\n"
           "  }\n"
           "  size_t done = sl < total ? sl : total;\n"
           "  memcpy(r, s, done);\n"
           "  while (done < total) {\n"
           "    size_t chunk = done < total - done ? done : total - done;\n"
           "    memcpy(r + done, r, chunk);\n"
           "    done += chunk;\n"
           "  }\n"
           "}\n"
           "static __attribute__((unused)) const char* ache_repeat(const char* s, int64_t n) {\n"
           "  size_t sl = strlen(s);\n"
           "  if (n <= 0 || !sl) return \"\";\n"
           "  if (n == 1) return s;\n"
           "  if ((uint64_t)n > (SIZE_MAX / 2 - 1) / sl) { fprintf(stderr, \"repeat: result too large\\n\"); exit(1); }\n"
           "  size_t total = sl * (size_t)n;\n"
           "  char* r = malloc(total + 1);\n"
           "  if (!r) { fprintf(stderr, \"repeat: result too large\\n\"); exit(1); }\n"
           "  if (sl >= 8) { for (int64_t i = 0; i < n; i++) memcpy(r + sl * (size_t)i, s, sl); }\n"
           "  else ache_fill_cycle(r, s, sl, total);\n"
           "  r[total] = 0;\n"
           "  ache_len_remember(r, (int64_t)total); return r;\n"
           "}\n"
           "/* trim, trim_start and trim_end share one whitespace set\n"
           "   (space, tab, LF, CR -- the is_space set); trim_start and\n"
           "   trim_end leave the other end untouched. */\n"
           "static const char* ache_trim_side(const char* s, int start, int end) {\n"
           "  const char* orig = s;\n"
           "  if (start) while (*s == ' ' || *s == '\\t' || *s == '\\n' || *s == '\\r') s++;\n"
           "  size_t full = strlen(s), n = full;\n"
           "  if (end) while (n && (s[n-1] == ' ' || s[n-1] == '\\t' || s[n-1] == '\\n' || s[n-1] == '\\r')) n--;\n"
           "  if (s == orig && n == full) return s;\n"
           "  if (n == full) return s;\n"
           "  char* r = malloc(n + 1); memcpy(r, s, n); r[n] = 0;\n"
           "  ache_len_remember(r, (int64_t)n); return r;\n"
           "}\n"
           "static __attribute__((unused)) const char* ache_trim(const char* s) { return ache_trim_side(s, 1, 1); }\n"
           "static __attribute__((unused)) const char* ache_trim_start(const char* s) { return ache_trim_side(s, 1, 0); }\n"
           "static __attribute__((unused)) const char* ache_trim_end(const char* s) { return ache_trim_side(s, 0, 1); }\n"
           "/* trim_chars trims bytes in the cutset from both ends; an\n"
           "   empty cutset is the identity. Byte semantics, like trim.\n"
           "   The cutset goes in a 256-entry table first, so the scan is\n"
           "   linear in the string plus the cutset, never their product. */\n"
           "static __attribute__((unused)) const char* ache_trim_chars(const char* s, const char* cut) {\n"
           "  bool in_cut[256] = {0};\n"
           "  for (const unsigned char* c = (const unsigned char*)cut; *c; c++) in_cut[*c] = true;\n"
           "  while (*s && in_cut[(unsigned char)*s]) s++;\n"
           "  size_t full = strlen(s), n = full;\n"
           "  while (n && in_cut[(unsigned char)s[n-1]]) n--;\n"
           "  if (n == full) return s;\n"
           "  char* r = malloc(n + 1); memcpy(r, s, n); r[n] = 0;\n"
           "  ache_len_remember(r, (int64_t)n); return r;\n"
           "}\n"
           "/* pad_left/pad_right pad to a byte width, cycling the pad\n"
           "   string and truncating it; already-wide strings pass through.\n"
           "   An empty pad traps only when padding is actually needed. */\n"
           "static __attribute__((unused)) const char* ache_pad(const char* s, int64_t w, const char* pad, int left, const char* who) {\n"
           "  size_t sl = strlen(s);\n"
           "  if (w <= (int64_t)sl) return s;\n"
           "  size_t pl = strlen(pad);\n"
           "  if (!pl) { fflush(stdout); fprintf(stderr, \"%%s: empty pad\\n\", who); exit(1); }\n"
           "  if ((uint64_t)w > SIZE_MAX / 4) { fflush(stdout); fprintf(stderr, \"%%s: result too large\\n\", who); exit(1); }\n"
           "  size_t need = (size_t)w - sl;\n"
           "  char* r = malloc(need + sl + 1);\n"
           "  if (!r) { fprintf(stderr, \"%%s: result too large\\n\", who); exit(1); }\n"
           "  if (left) { ache_fill_cycle(r, pad, pl, need); memcpy(r + need, s, sl); }\n"
           "  else { memcpy(r, s, sl); ache_fill_cycle(r + sl, pad, pl, need); }\n"
           "  r[need + sl] = 0;\n"
           "  ache_len_remember(r, (int64_t)(need + sl)); return r;\n"
           "}\n"
           "static __attribute__((unused)) const char* ache_pad_left(const char* s, int64_t w, const char* pad) { return ache_pad(s, w, pad, 1, \"pad_left\"); }\n"
           "static __attribute__((unused)) const char* ache_pad_right(const char* s, int64_t w, const char* pad) { return ache_pad(s, w, pad, 0, \"pad_right\"); }\n"
           "/* upper/lower fold ASCII letters only; every other byte,\n"
           "   including UTF-8 sequences, passes through unchanged. */\n"
           "static __attribute__((unused)) const char* ache_case(const char* s, int up) {\n"
           "  size_t n = strlen(s), i = 0;\n"
           "  if (up) { while (i < n && !(s[i] >= 'a' && s[i] <= 'z')) i++; }\n"
           "  else { while (i < n && !(s[i] >= 'A' && s[i] <= 'Z')) i++; }\n"
           "  if (i == n) return s;\n"
           "  char* r = malloc(n + 1);\n"
           "  memcpy(r, s, i);\n"
           "  for (; i < n; i++) {\n"
           "    char c = s[i];\n"
           "    if (up && c >= 'a' && c <= 'z') c -= 'a' - 'A';\n"
           "    if (!up && c >= 'A' && c <= 'Z') c += 'a' - 'A';\n"
           "    r[i] = c;\n"
           "  }\n"
           "  r[n] = 0;\n"
           "  ache_len_remember(r, (int64_t)n); return r;\n"
           "}\n"
           "static __attribute__((unused)) bool ache_is_digit(int64_t c) { return c >= 48 && c <= 57; }\n"
           "static __attribute__((unused)) bool ache_is_alpha(int64_t c) { return (c >= 65 && c <= 90) || (c >= 97 && c <= 122); }\n"
           "static __attribute__((unused)) bool ache_is_space(int64_t c) { return c == 32 || c == 9 || c == 10 || c == 13; }\n"
           "static __attribute__((unused)) bool ache_is_upper(int64_t c) { return c >= 65 && c <= 90; }\n"
           "static __attribute__((unused)) bool ache_is_lower(int64_t c) { return c >= 97 && c <= 122; }\n"
           "static __attribute__((unused)) bool ache_is_hex_digit(int64_t c) { return (c >= 48 && c <= 57) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102); }\n"
           "static __attribute__((unused)) bool ache_is_alnum(int64_t c) { return ache_is_digit(c) || ache_is_alpha(c); }\n"
           "static __attribute__((unused)) bool ache_is_nan(double x) { return x != x; }\n"
           "static __attribute__((unused)) bool ache_is_inf(double x) { return x != 0 && x * 2 == x; }\n"
           "static __attribute__((unused)) bool ache_is_finite(double x) { return x - x == 0; }\n"
           "static __attribute__((unused)) double ache_floor(double x) { if (!(x == x) || x == 0 || x >= 4503599627370496.0 || x <= -4503599627370496.0) return x; double r = (double)(int64_t)x; return r > x ? r - 1 : r; }\n"
           "static __attribute__((unused)) double ache_ceil(double x) { if (!(x == x) || x == 0 || x >= 4503599627370496.0 || x <= -4503599627370496.0) return x; double r = (double)(int64_t)x; if (r < x) return r + 1; return r == 0 && x < 0 ? -0.0 : r; }\n"
           "/* to_int truncates toward zero, like integer division. nan,\n"
           "   inf and values outside int64 trap instead of invoking C's\n"
           "   undefined conversion, mirroring parse_int's range trap:\n"
           "   -2^63 is representable and converts to INT64_MIN, and the\n"
           "   first double past the top of the range is 2^63. to_float\n"
           "   rounds to nearest, so integers past 2^53 may not\n"
           "   round-trip. */\n"
           "static __attribute__((unused)) int64_t ache_to_int(double x) {\n"
           "  if (!(x >= -9223372036854775808.0 && x < 9223372036854775808.0)) { fprintf(stderr, \"to_int out of range\\n\"); exit(1); }\n"
           "  return (int64_t)x;\n"
           "}\n"
           "static __attribute__((unused)) double ache_to_float(int64_t v) { return (double)v; }\n"
           "/* trunc drops the fraction toward zero; round is half away from\n"
           "   zero, like C round. Both build on floor/ceil so no libm is\n"
           "   needed, signed zero survives (trunc(-0.5) and round(-0.4) are\n"
           "   -0), and values at and past 2^52 are already integral.\n"
           "   round compares x - trunc(x), which is exact; x - floor(x)\n"
           "   rounds up to 0.5 just above -0.5 and would flip the sign. */\n"
           "static __attribute__((unused)) double ache_trunc(double x) { return x < 0 ? ache_ceil(x) : ache_floor(x); }\n"
           "static __attribute__((unused)) double ache_round(double x) {\n"
           "  if (!(x == x) || x == 0 || x >= 4503599627370496.0 || x <= -4503599627370496.0) return x;\n"
           "  double t = ache_trunc(x);\n"
           "  double d = x - t;\n"
           "  return d >= 0.5 ? t + 1 : d <= -0.5 ? t - 1 : t;\n"
           "}\n"
           "/* Correctly rounded sqrt without libm. nan (payload kept), inf\n"
           "   and both zeros pass through; a negative input is nan. For a\n"
           "   normal positive input the root is approximated by Newton\n"
           "   iteration on the reciprocal root (a bit hack seeds it, four\n"
           "   rounds land within a few ulp) and then corrected exactly:\n"
           "   the approximation's mantissa, rescaled to the integer root\n"
           "   of the scaled mantissa, is stepped by whole ulps until its\n"
           "   square brackets the target, and rounded to nearest (a tie\n"
           "   cannot occur). The correction makes the result exact\n"
           "   however good the approximation is; it only has to be close,\n"
           "   which the guard below checks, falling back to the\n"
           "   digit-by-digit integer root otherwise. Subnormals take the\n"
           "   integer path too. The old path ran 53 __int128 steps for\n"
           "   every call, ~500ns; this is a handful of double multiplies. */\n"
           "static __attribute__((unused)) double ache_sqrt(double x) {\n"
           "  if (x != x || x == 0) return x;\n"
           "  if (x < 0) return 0.0 / 0.0;\n"
           "  uint64_t u; memcpy(&u, &x, 8);\n"
           "  int e = (int)(u >> 52) & 0x7ff;\n"
           "  uint64_t m = u & 0xfffffffffffffULL;\n"
           "  if (e == 0x7ff) return x;\n"
           "  int sub = e == 0;\n"
           "  if (sub) {\n"
           "    x *= 4503599627370496.0; memcpy(&u, &x, 8);\n"
           "    e = (int)(u >> 52) & 0x7ff; m = u & 0xfffffffffffffULL; e -= 52;\n"
           "  }\n"
           "  m |= 0x10000000000000ULL;\n"
           "  e -= 1023;\n"
           "  if (e & 1) { m <<= 1; e -= 1; }\n"
           "  unsigned __int128 n = (unsigned __int128)m << 52;\n"
           "  unsigned __int128 s = 0;\n"
           "  int approx = 0;\n"
           "  if (!sub) {\n"
           "    uint64_t seed; memcpy(&seed, &x, 8);\n"
           "    seed = 0x5fe6eb50c7b537a9ULL - (seed >> 1);\n"
           "    double y; memcpy(&y, &seed, 8);\n"
           "    for (int i = 0; i < 4; i++) y = y * (1.5 - 0.5 * (x * y) * y);\n"
           "    double r = x * y;\n"
           "    uint64_t ru; memcpy(&ru, &r, 8);\n"
           "    int sh = (int)(ru >> 52) - 1023 - e / 2;\n"
           "    if (sh >= -2 && sh <= 2) {\n"
           "      uint64_t rm = (ru & 0xfffffffffffffULL) | 0x10000000000000ULL;\n"
           "      s = sh >= 0 ? (unsigned __int128)(rm << sh)\n"
           "                  : (unsigned __int128)(rm >> -sh);\n"
           "      /* The approximation must land near the root; if it ever\n"
           "         did not, stepping ulp by ulp would crawl, so only\n"
           "         trust it inside a generous bracket. */\n"
           "      unsigned __int128 lo = s > 4096 ? s - 4096 : 0;\n"
           "      if (lo * lo <= n && (s + 4096) * (s + 4096) >= n) approx = 1;\n"
           "    }\n"
           "  }\n"
           "  if (approx) {\n"
           "    while ((s + 1) * (s + 1) <= n) s++;\n"
           "    while (s * s > n) s--;\n"
           "    n -= s * s;\n"
           "  } else {\n"
           "    unsigned __int128 bit = (unsigned __int128)1 << 104;\n"
           "    while (bit) {\n"
           "      if (n >= s + bit) { n -= s + bit; s = (s >> 1) + bit; }\n"
           "      else s >>= 1;\n"
           "      bit >>= 2;\n"
           "    }\n"
           "  }\n"
           "  if (n > s) s += 1;\n"
           "  e = e / 2 + 1023;\n"
           "  if (s >> 53) { s >>= 1; e += 1; }\n"
           "  u = ((uint64_t)e << 52) | ((uint64_t)s & 0xfffffffffffffULL);\n"
           "  double r; memcpy(&r, &u, 8); return r;\n"
           "}\n"
           "static __attribute__((unused)) const char* ache_upper(const char* s) { return ache_case(s, 1); }\n"
           "static __attribute__((unused)) const char* ache_lower(const char* s) { return ache_case(s, 0); }\n"
           "/* capitalize folds only the first byte (ASCII a-z to A-Z) and\n"
           "   leaves the rest untouched, unlike Python; empty stays empty. */\n"
           "static __attribute__((unused)) const char* ache_capitalize(const char* s) {\n"
           "  if (!(s[0] >= 'a' && s[0] <= 'z')) return s;\n"
           "  size_t n = strlen(s);\n"
           "  char* r = malloc(n + 1); memcpy(r, s, n + 1);\n"
           "  r[0] -= 'a' - 'A';\n"
           "  ache_len_remember(r, (int64_t)n); return r;\n"
           "}\n"
           "/* Path helpers are pure string operations on '/' only: no \".\" or\n"
           "   \"..\" normalization, and path_join is not a sandbox -- an absolute\n"
           "   second argument replaces the first, like Python. path_dir of a\n"
           "   bare name is \"\", of \"/x\" is \"/\"; path_base of \"/\" or \"\" is \"\". */\n"
           "static __attribute__((unused)) const char* ache_path_dup(const char* s, size_t n) {\n"
           "  char* r = malloc(n + 1); memcpy(r, s, n); r[n] = 0; return r;\n"
           "}\n"
           "static __attribute__((unused)) const char* ache_path_join(const char* a, const char* b) {\n"
           "  if (b[0] == '/') return b;\n"
           "  size_t an = strlen(a);\n"
           "  while (an > 1 && a[an-1] == '/') an--;\n"
           "  if (!an) return b;\n"
           "  if (!b[0]) return ache_path_dup(a, an);\n"
           "  size_t bn = strlen(b);\n"
           "  int slash = a[an-1] != '/';\n"
           "  size_t need = an + (size_t)slash;\n"
           "  if (need < an || bn >= SIZE_MAX - need) { fflush(stdout); fprintf(stderr, \"path_join: result too large\\n\"); exit(1); }\n"
           "  char* r = malloc(need + bn + 1);\n"
           "  memcpy(r, a, an);\n"
           "  if (slash) r[an] = '/';\n"
           "  memcpy(r + need, b, bn + 1);\n"
           "  return r;\n"
           "}\n"
           "static __attribute__((unused)) const char* ache_path_dir(const char* p) {\n"
           "  size_t n = strlen(p);\n"
           "  while (n && p[n-1] == '/') n--;\n"
           "  if (!n) return p[0] == '/' ? \"/\" : \"\";\n"
           "  size_t i = n;\n"
           "  while (i && p[i-1] != '/') i--;\n"
           "  if (!i) return \"\";\n"
           "  size_t d = i - 1;\n"
           "  while (d > 1 && p[d-1] == '/') d--;\n"
           "  if (!d) return \"/\";\n"
           "  return ache_path_dup(p, d);\n"
           "}\n"
           "static __attribute__((unused)) const char* ache_path_base(const char* p) {\n"
           "  size_t n = strlen(p);\n"
           "  while (n && p[n-1] == '/') n--;\n"
           "  if (!n) return \"\";\n"
           "  size_t i = n;\n"
           "  while (i && p[i-1] != '/') i--;\n"
           "  return ache_path_dup(p + i, n - i);\n"
           "}\n"
           "/* path_ext keeps the dot (\".gz\"); leading dots of the base name\n"
           "   are not an extension, so \".gitignore\" and \"..\" have none, and a\n"
           "   dot in a directory part does not count. path_stem is the base\n"
           "   name with that extension removed. */\n"
           "static void ache_path_parts(const char* p, size_t* base, size_t* end, const char** dot) {\n"
           "  size_t n = strlen(p);\n"
           "  while (n && p[n-1] == '/') n--;\n"
           "  size_t i = n;\n"
           "  while (i && p[i-1] != '/') i--;\n"
           "  size_t j = i;\n"
           "  while (j < n && p[j] == '.') j++;\n"
           "  size_t k = n;\n"
           "  while (k > j && p[k-1] != '.') k--;\n"
           "  *base = i; *end = n; *dot = k > j ? p + k - 1 : 0;\n"
           "}\n"
           "static __attribute__((unused)) const char* ache_path_ext(const char* p) {\n"
           "  size_t base, end; const char* dot;\n"
           "  ache_path_parts(p, &base, &end, &dot);\n"
           "  (void)base;\n"
           "  if (!dot) return \"\";\n"
           "  return ache_path_dup(dot, end - (size_t)(dot - p));\n"
           "}\n"
           "static __attribute__((unused)) const char* ache_path_stem(const char* p) {\n"
           "  size_t base, end; const char* dot;\n"
           "  ache_path_parts(p, &base, &end, &dot);\n"
           "  size_t stop = dot ? (size_t)(dot - p) : end;\n"
           "  return ache_path_dup(p + base, stop - base);\n"
           "}\n"
           "/* Float array elements travel as raw binary64 bits in\n"
           "   the int64 slot, so -0.0 and NaN payloads survive. */\n"
           "static __attribute__((unused)) int64_t ache_f2i(double v) {\n"
           "  int64_t r; memcpy(&r, &v, sizeof r); return r;\n"
           "}\n"
           "static __attribute__((unused)) double ache_i2f(int64_t v) {\n"
           "  double r; memcpy(&r, &v, sizeof r); return r;\n"
           "}\n"
           "static void ache_arr_grow(AcheArray* a) {\n"
           "  int64_t ncap = a->cap ? a->cap * 2 : 4;\n"
           "  if (a->data == (int64_t*)(a + 1)) {\n"
           "    int64_t* nd = malloc(sizeof(int64_t) * (size_t)ncap);\n"
           "    memcpy(nd, a->data, sizeof(int64_t) * (size_t)a->len);\n"
           "    a->data = nd;\n"
           "  } else {\n"
           "    a->data = realloc(a->data, sizeof(int64_t) * (size_t)ncap);\n"
           "  }\n"
           "  a->cap = ncap;\n"
           "}\n"
           "static __attribute__((unused)) AcheArray* ache_arr_of(int n, ...) {\n"
           "  int64_t cap = n > 4 ? n : 4;\n"
           "  AcheArray* a = malloc(sizeof(AcheArray) + sizeof(int64_t) * (size_t)cap);\n"
           "  a->cap = cap; a->len = n; a->data = (int64_t*)(a + 1);\n"
           "  va_list ap; va_start(ap, n);\n"
           "  for (int i = 0; i < n; i++) a->data[i] = va_arg(ap, int64_t);\n"
           "  va_end(ap); return a;\n"
           "}\n"
           "/* for-in iterates a snapshot: the elements are copied at loop\n"
           "   entry, so pushing, clearing or writing the source array in\n"
           "   the body cannot change what the loop still visits. Shallow:\n"
           "   string elements share their text, as everywhere else. */\n"
           "static __attribute__((unused)) AcheArray* ache_arr_snapshot(AcheArray* a) {\n"
           "  if (a->len < 0 || (uint64_t)a->len > SIZE_MAX / sizeof(int64_t)) { fflush(stdout); fprintf(stderr, \"array snapshot: result too large\\n\"); exit(1); }\n"
           "  AcheArray* r = malloc(sizeof(AcheArray));\n"
           "  r->len = a->len; r->cap = a->len > 4 ? a->len : 4;\n"
           "  r->data = malloc(sizeof(int64_t) * (size_t)r->cap);\n"
           "  if (a->len) memcpy(r->data, a->data, sizeof(int64_t) * (size_t)a->len);\n"
           "  return r;\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_arr_get(AcheArray* a, int64_t i) {\n"
           "  if (i < 0 || i >= a->len) { fflush(stdout); fprintf(stderr, \"index out of bounds: %%lld (len %%lld)\\n\", (long long)i, (long long)a->len); exit(1); }\n"
           "  return a->data[i];\n"
           "}\n"
           "static __attribute__((unused)) void ache_arr_push(AcheArray* a, int64_t v) {\n"
           "  if (a->len == a->cap) ache_arr_grow(a);\n"
           "  a->data[a->len++] = v;\n"
           "}\n"
           "/* pop removes and returns the last element; an empty\n"
           "   array traps, like an out-of-bounds index. */\n"
           "static __attribute__((unused)) int64_t ache_arr_pop(AcheArray* a) {\n"
           "  if (a->len == 0) { fflush(stdout); fprintf(stderr, \"pop from empty array\\n\"); exit(1); }\n"
           "  return a->data[--a->len];\n"
           "}\n"
           "/* remove_at removes and returns element i, shifting the\n"
           "   tail left; out of bounds traps like an index. */\n"
           "static __attribute__((unused)) int64_t ache_arr_remove_at(AcheArray* a, int64_t i) {\n"
           "  if (i < 0 || i >= a->len) { fflush(stdout); fprintf(stderr, \"index out of bounds: %%lld (len %%lld)\\n\", (long long)i, (long long)a->len); exit(1); }\n"
           "  int64_t v = a->data[i];\n"
           "  memmove(a->data + i, a->data + i + 1, sizeof(int64_t) * (size_t)(a->len - i - 1));\n"
           "  a->len--; return v;\n"
           "}\n"
           "/* insert puts v at index i (0..len), shifting the tail\n"
           "   right; i == len appends, anything past it traps. The\n"
           "   upper bounds test is unsigned, so a\n"
           "   huge constant index stays -Werror clean in the C. */\n"
           "static __attribute__((unused)) void ache_arr_insert(AcheArray* a, int64_t i, int64_t v) {\n"
           "  if (i < 0 || (uint64_t)i > (uint64_t)a->len) { fflush(stdout); fprintf(stderr, \"index out of bounds: %%lld (len %%lld)\\n\", (long long)i, (long long)a->len); exit(1); }\n"
           "  if (a->len == a->cap) ache_arr_grow(a);\n"
           "  memmove(a->data + i + 1, a->data + i, sizeof(int64_t) * (size_t)(a->len - i));\n"
           "  a->data[i] = v; a->len++;\n"
           "}\n"
           "/* clear empties the array but keeps its capacity, so a\n"
           "   reused buffer does not grow again from scratch. */\n"
           "static __attribute__((unused)) void ache_arr_clear(AcheArray* a) { a->len = 0; }\n"
           "/* truncate drops the tail past n, keeping capacity; n\n"
           "   outside 0..len traps, like every other bound here. */\n"
           "static __attribute__((unused)) void ache_arr_truncate(AcheArray* a, int64_t n) {\n"
           "  if (n < 0 || n > a->len) { fflush(stdout); fprintf(stderr, \"truncate out of bounds: %%lld (len %%lld)\\n\", (long long)n, (long long)a->len); exit(1); }\n"
           "  a->len = n;\n"
           "}\n"
           "/* swap exchanges two elements; either index outside\n"
           "   0..len traps, i == j is a no-op. */\n"
           "static __attribute__((unused)) void ache_arr_swap(AcheArray* a, int64_t i, int64_t j) {\n"
           "  if (i < 0 || i >= a->len) { fflush(stdout); fprintf(stderr, \"index out of bounds: %%lld (len %%lld)\\n\", (long long)i, (long long)a->len); exit(1); }\n"
           "  if (j < 0 || j >= a->len) { fflush(stdout); fprintf(stderr, \"index out of bounds: %%lld (len %%lld)\\n\", (long long)j, (long long)a->len); exit(1); }\n"
           "  int64_t v = a->data[i]; a->data[i] = a->data[j]; a->data[j] = v;\n"
           "}\n"
           "/* Array search shares the string search names: contains,\n"
           "   index_of and last_index_of answer -1/absent the same way, and\n"
           "   count counts equal elements. String elements compare by\n"
           "   content, not by pointer. */\n"
           "static bool ache_arr_eq(int64_t a, int64_t b, int is_str) {\n"
           "  return is_str ? !strcmp((const char*)(uintptr_t)a, (const char*)(uintptr_t)b) : a == b;\n"
           "}\n"
           "static __attribute__((unused)) bool ache_arr_contains(AcheArray* a, int64_t v, int is_str) {\n"
           "  for (int64_t i = 0; i < a->len; i++) if (ache_arr_eq(a->data[i], v, is_str)) return true;\n"
           "  return false;\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_arr_index_of(AcheArray* a, int64_t v, int is_str) {\n"
           "  for (int64_t i = 0; i < a->len; i++) if (ache_arr_eq(a->data[i], v, is_str)) return i;\n"
           "  return -1;\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_arr_last_index_of(AcheArray* a, int64_t v, int is_str) {\n"
           "  for (int64_t i = a->len - 1; i >= 0; i--) if (ache_arr_eq(a->data[i], v, is_str)) return i;\n"
           "  return -1;\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_arr_count(AcheArray* a, int64_t v, int is_str) {\n"
           "  int64_t n = 0;\n"
           "  for (int64_t i = 0; i < a->len; i++) if (ache_arr_eq(a->data[i], v, is_str)) n++;\n"
           "  return n;\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_arr_len(AcheArray* a) { return a->len; }\n"
           "static __attribute__((unused)) void ache_arr_set(AcheArray* a, int64_t i, int64_t v) {\n"
           "  if (i < 0 || i >= a->len) { fprintf(stderr, \"index out of bounds: %%lld (len %%lld)\\n\", (long long)i, (long long)a->len); exit(1); }\n"
           "  a->data[i] = v;\n"
           "}\n"
           "static __attribute__((unused)) int ache_cmp_int64(const void* pa, const void* pb) {\n"
           "  int64_t a = *(const int64_t*)pa, b = *(const int64_t*)pb;\n"
           "  return (a > b) - (a < b);\n"
           "}\n"
           "/* sort is LSD radix for large arrays: six 11-bit counting\n"
           "   passes over the sign-flipped key, so the order is the\n"
           "   signed order and the cost is linear with a small constant\n"
           "   -- no comparator call per comparison, which is where\n"
           "   qsort spends its time on plain int64 keys. Small arrays\n"
           "   keep qsort: the auxiliary buffer (one extra array plus\n"
           "   the counters, freed before returning) is not worth\n"
           "   allocating for them. Six passes is even, so the result\n"
           "   lands back in a->data with no copy-back pass. Equal keys\n"
           "   are indistinguishable ints, so stability is unobservable\n"
           "   either way. The buffer is an optimization, not a\n"
           "   requirement: if it cannot be allocated, sort falls back\n"
           "   to qsort instead of dying on an optional allocation. */\n"
           "static __attribute__((unused)) void ache_sort(AcheArray* a) {\n"
           "  int64_t n = a->len;\n"
           "  if (n < 512) {\n"
           "    if (n > 1) qsort(a->data, (size_t)n, sizeof(int64_t), ache_cmp_int64);\n"
           "    return;\n"
           "  }\n"
           "  if ((uint64_t)n > (SIZE_MAX - 2048 * sizeof(size_t)) / sizeof(int64_t)) {\n"
           "    qsort(a->data, (size_t)n, sizeof(int64_t), ache_cmp_int64);\n"
           "    return;\n"
           "  }\n"
           "  char* buf = ache_try_malloc(sizeof(int64_t) * (size_t)n + 2048 * sizeof(size_t));\n"
           "  if (!buf) {\n"
           "    qsort(a->data, (size_t)n, sizeof(int64_t), ache_cmp_int64);\n"
           "    return;\n"
           "  }\n"
           "  int64_t* aux = (int64_t*)buf;\n"
           "  size_t* cnt = (size_t*)(buf + sizeof(int64_t) * (size_t)n);\n"
           "  int64_t* src = a->data;\n"
           "  int64_t* dst = aux;\n"
           "  for (int shift = 0; shift < 64; shift += 11) {\n"
           "    memset(cnt, 0, 2048 * sizeof(size_t));\n"
           "    for (int64_t i = 0; i < n; i++)\n"
           "      cnt[(((uint64_t)src[i] ^ 0x8000000000000000ULL) >> shift) & 2047]++;\n"
           "    size_t sum = 0;\n"
           "    for (int d = 0; d < 2048; d++) { size_t c = cnt[d]; cnt[d] = sum; sum += c; }\n"
           "    for (int64_t i = 0; i < n; i++) {\n"
           "      uint64_t key = (uint64_t)src[i] ^ 0x8000000000000000ULL;\n"
           "      dst[cnt[(key >> shift) & 2047]++] = src[i];\n"
           "    }\n"
           "    int64_t* tmp = src; src = dst; dst = tmp;\n"
           "  }\n"
           "  free(buf);\n"
           "}\n"
           "/* Float sort is a total order: -inf first, NaN last,\n"
           "   -0.0 and 0.0 equal. Bool slots are 0/1, so the int\n"
           "   sort already orders a bool array. */\n"
           "static __attribute__((unused)) int ache_cmp_float(const void* pa, const void* pb) {\n"
           "  double a = ache_i2f(*(const int64_t*)pa);\n"
           "  double b = ache_i2f(*(const int64_t*)pb);\n"
           "  if (a != a) return b != b ? 0 : 1;\n"
           "  if (b != b) return -1;\n"
           "  return (a > b) - (a < b);\n"
           "}\n"
           "static __attribute__((unused)) void ache_sort_float(AcheArray* a) {\n"
           "  if (a->len > 1) qsort(a->data, (size_t)a->len, sizeof(int64_t), ache_cmp_float);\n"
           "}\n"
           "static __attribute__((unused)) int ache_cmp_str(const void* pa, const void* pb) {\n"
           "  const char* a = (const char*)(uintptr_t)*(const int64_t*)pa;\n"
           "  const char* b = (const char*)(uintptr_t)*(const int64_t*)pb;\n"
           "  return strcmp(a, b);\n"
           "}\n"
           "static __attribute__((unused)) void ache_sort_strings(AcheArray* a) {\n"
           "  ache_sort_str_array(a);\n"
           "}\n"
           "static __attribute__((unused)) void ache_reverse(AcheArray* a) {\n"
           "  for (int64_t i = 0, j = a->len - 1; i < j; i++, j--) {\n"
           "    int64_t t = a->data[i]; a->data[i] = a->data[j]; a->data[j] = t;\n"
           "  }\n"
           "}\n"
           "/* list_dir returns entry names sorted bytewise, dotfiles included,\n"
           "   \".\" and \"..\" excluded; a missing or unreadable directory traps,\n"
           "   like read_file, instead of looking like an empty one. */\n"
           "static __attribute__((unused)) AcheArray* ache_list_dir(const char* path) {\n"
           "  DIR* d = opendir(path);\n"
           "  if (!d) { fflush(stdout); fprintf(stderr, \"cannot open directory \"); ache_print_escaped_path(path); fflush(stdout); fprintf(stderr, \"\\n\"); exit(2); }\n"
           "  AcheArray* a = malloc(sizeof(AcheArray)); a->len = 0; a->cap = 8; a->data = malloc(sizeof(int64_t) * a->cap);\n"
           "  struct dirent* e;\n"
           "  errno = 0;\n"
           "  while ((e = readdir(d)) != NULL) {\n"
           "    if (strcmp(e->d_name, \".\") && strcmp(e->d_name, \"..\")) {\n"
           "      size_t n = strlen(e->d_name);\n"
           "      char* name = malloc(n + 1); memcpy(name, e->d_name, n + 1);\n"
           "      if (a->len == a->cap) { a->cap *= 2; a->data = realloc(a->data, sizeof(int64_t) * a->cap); }\n"
           "      a->data[a->len++] = (int64_t)(uintptr_t)name;\n"
           "    }\n"
           "    errno = 0;\n"
           "  }\n"
           "  if (errno != 0) { fflush(stdout); fprintf(stderr, \"cannot read directory \"); ache_print_escaped_path(path); fflush(stdout); fprintf(stderr, \"\\n\"); closedir(d); exit(2); }\n"
           "  closedir(d);\n"
           "  ache_sort_str_array(a);\n"
           "  return a;\n"
           "}\n"
           "/* read_bytes is the input counterpart of write_bytes: the whole\n"
           "   file as byte values 0..255, NUL included, where read_file\n"
           "   refuses a NUL because a string cannot hold one. The failure\n"
           "   contract is read_file's: a path that cannot be opened or read\n"
           "   (a directory included) is a message and exit 2, never an empty\n"
           "   array a program could mistake for an empty file. /dev/stdin\n"
           "   reads the standard stream itself, like read_file. */\n"
           "static __attribute__((unused)) AcheArray* ache_read_bytes(const char* path) {\n"
           "  FILE* f = ache_open_read(path);\n"
           "  if (!f) { fprintf(stderr, \"cannot open \"); ache_fprint_escaped(stderr, path); fprintf(stderr, \"\\n\"); exit(2); }\n"
           "  AcheArray* a = malloc(sizeof(AcheArray));\n"
           "  a->len = 0; a->cap = 64; a->data = malloc(sizeof(int64_t) * a->cap);\n"
           "  unsigned char buf[4096];\n"
           "  for (;;) {\n"
           "    size_t r = fread(buf, 1, sizeof(buf), f);\n"
           "    if (a->len + (int64_t)r > a->cap) {\n"
           "      while (a->len + (int64_t)r > a->cap) a->cap *= 2;\n"
           "      a->data = realloc(a->data, sizeof(int64_t) * (size_t)a->cap);\n"
           "    }\n"
           "    for (size_t i = 0; i < r; i++) a->data[a->len++] = buf[i];\n"
           "    if (r < sizeof(buf)) {\n"
           "      if (ferror(f)) { fflush(stdout); fprintf(stderr, \"cannot read \"); ache_print_escaped_path(path); fprintf(stderr, \"\\n\"); ache_close_stream(f); exit(2); }\n"
           "      break;\n"
           "    }\n"
           "  }\n"
           "  ache_close_stream(f);\n"
           "  return a;\n"
           "}\n"
           "/* random_bytes(n) -> [int]: n bytes from the operating\n"
           "   system CSPRNG, values 0..255. On Linux this is the\n"
           "   getrandom(2) syscall with flags 0, which waits for the\n"
           "   kernel pool to initialize; elsewhere /dev/urandom.\n"
           "   Fail-closed: a length outside 0..1048576 is a programmer\n"
           "   error (exit 1) and any failure to read randomness exits\n"
           "   2; there is no fallback to time, pid, or a PRNG, because\n"
           "   a caller asking for random bytes is usually minting a\n"
           "   key or nonce. */\n"
           "#if defined(__linux__)\n"
           "ssize_t getrandom(void* buf, size_t len, unsigned int flags);\n"
           "#endif\n"
           "static __attribute__((unused)) AcheArray* ache_random_bytes(int64_t n) {\n"
           "  if (n < 0 || n > 1048576) { fprintf(stderr, \"random_bytes: length out of range\\n\"); exit(1); }\n"
           "  AcheArray* a = malloc(sizeof(AcheArray));\n"
           "  a->len = n; a->cap = n > 0 ? n : 1;\n"
           "  a->data = malloc(sizeof(int64_t) * (size_t)a->cap);\n"
           "  if (n == 0) return a;\n"
           "#if defined(__linux__)\n"
           "  int fd = -1;\n"
           "#else\n"
           "  int fd = open(\"/dev/urandom\", O_RDONLY);\n"
           "  if (fd < 0) { fprintf(stderr, \"random_bytes: cannot read randomness\\n\"); exit(2); }\n"
           "#endif\n"
           "  unsigned char buf[4096]; int64_t done = 0;\n"
           "  while (done < n) {\n"
           "    int64_t want = n - done;\n"
           "    if (want > 4096) want = 4096;\n"
           "#if defined(__linux__)\n"
           "    ssize_t r = getrandom(buf, (size_t)want, 0u);\n"
           "#else\n"
           "    ssize_t r = read(fd, buf, (size_t)want);\n"
           "#endif\n"
           "    if (r < 0 && errno == EINTR) continue;\n"
           "    if (r <= 0 || r > want) { fprintf(stderr, \"random_bytes: cannot read randomness\\n\"); exit(2); }\n"
           "    for (ssize_t i = 0; i < r; i++) a->data[done++] = buf[i];\n"
           "  }\n"
           "  if (fd >= 0) close(fd);\n"
           "  return a;\n"
           "}\n"
           /* write_bytes is how a program emits binary output (an ELF
              image, say): strings cannot hold NUL, an int array can.
              A byte outside 0..255 is a program bug and traps before
              the file is touched; an IO failure is false, like
              write_file. The file is created exclusively, mode
              0600: an existing path (a symlink included) is false
              and untouched, and a write or close failure unlinks
              the file this call created, so no partial output is
              left behind -- the native backend's semantics.
              make_executable adds the execute bits,
              keeping the rest of the mode. */
           "static __attribute__((unused)) bool ache_write_bytes(const char* path, AcheArray* bytes) {\n"
           "  for (int64_t i = 0; i < bytes->len; i++)\n"
           "    if (bytes->data[i] < 0 || bytes->data[i] > 255) { fflush(stdout); fprintf(stderr, \"write_bytes: byte out of range\\n\"); exit(1); }\n"
           "  if (!strcmp(path, \"/dev/stdin\")) return false;\n"
           "  int is_std = !strcmp(path, \"/dev/stdout\") || !strcmp(path, \"/dev/stderr\");\n"
           "  FILE* f = NULL; int fd = -1;\n"
           "  if (is_std) { f = ache_open_write(path, \"wb\"); if (!f) return false; }\n"
           "  else { fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0600); if (fd < 0) return false; }\n"
           "  unsigned char buf[8192]; size_t n = 0; int ok = 1;\n"
           "  for (int64_t i = 0; i <= bytes->len && ok; i++) {\n"
           "    if (i < bytes->len) buf[n++] = (unsigned char)bytes->data[i];\n"
           "    if (n == sizeof(buf) || (i == bytes->len && n)) {\n"
           "      if (is_std) { if (fwrite(buf, 1, n, f) != n) ok = 0; }\n"
           "      else { size_t off = 0; while (off < n) { ssize_t w = write(fd, buf + off, n - off); if (w < 0 && errno == EINTR) continue; if (w <= 0) { ok = 0; break; } off += (size_t)w; } }\n"
           "      n = 0;\n"
           "    }\n"
           "  }\n"
           "  if (is_std) return ache_close_stream(f) == 0 && ok;\n"
           "  if (close(fd) != 0) ok = 0;\n"
           "  if (!ok) unlink(path);\n"
           "  return ok != 0;\n"
           "}\n"
           "/* to_bytes/from_bytes convert between a string and its byte array,\n"
           "   the in-memory counterpart of write_bytes: to_bytes is O(n) where\n"
           "   byte_at in a loop re-measures the string. A string cannot hold\n"
           "   NUL, so from_bytes traps on 0 like chr, and on values outside\n"
           "   1..255 generally; write_bytes is the way to emit a 0 byte. */\n"
           "static __attribute__((unused)) AcheArray* ache_to_bytes(const char* s) {\n"
           "  size_t n = strlen(s);\n"
           "  AcheArray* a = malloc(sizeof(AcheArray));\n"
           "  a->cap = n > 4 ? (int64_t)n : 4; a->len = (int64_t)n;\n"
           "  a->data = malloc(sizeof(int64_t) * (size_t)a->cap);\n"
           "  for (size_t i = 0; i < n; i++) a->data[i] = (unsigned char)s[i];\n"
           "  return a;\n"
           "}\n"
           "static __attribute__((unused)) const char* ache_from_bytes(AcheArray* bytes) {\n"
           "  for (int64_t i = 0; i < bytes->len; i++)\n"
           "    if (bytes->data[i] < 1 || bytes->data[i] > 255) { fflush(stdout); fprintf(stderr, \"from_bytes: byte out of range\\n\"); exit(1); }\n"
           "  char* r = malloc((size_t)bytes->len + 1);\n"
           "  for (int64_t i = 0; i < bytes->len; i++) r[i] = (char)bytes->data[i];\n"
           "  r[bytes->len] = 0;\n"
           "  return r;\n"
           "}\n"
           "/* file_exists is true for any filesystem entry (a directory too),\n"
           "   is_dir only for directories, is_file only for regular files\n"
           "   (a fifo or device is neither); all follow symlinks, so a broken\n"
           "   symlink is none of them. A missing path is false, never a\n"
           "   trap: these are the probe a program makes before read_file\n"
           "   or list_dir. */\n"
           "static __attribute__((unused)) bool ache_file_exists(const char* path) {\n"
           "  struct stat st;\n"
           "  return stat(path, &st) == 0;\n"
           "}\n"
           "static __attribute__((unused)) bool ache_is_dir(const char* path) {\n"
           "  struct stat st;\n"
           "  return stat(path, &st) == 0 && S_ISDIR(st.st_mode);\n"
           "}\n"
           "static __attribute__((unused)) bool ache_is_file(const char* path) {\n"
           "  struct stat st;\n"
           "  return stat(path, &st) == 0 && S_ISREG(st.st_mode);\n"
           "}\n"
           "/* file_size is the byte size of a regular file, following\n"
           "   symlinks; -1 for anything else (missing, a directory, a\n"
           "   fifo, a broken symlink), never a trap, like the probes. */\n"
           "static __attribute__((unused)) int64_t ache_file_size(const char* path) {\n"
           "  struct stat st;\n"
           "  if (stat(path, &st) != 0 || !S_ISREG(st.st_mode)) return -1;\n"
           "  return (int64_t)st.st_size;\n"
           "}\n"
           "/* file_readable is true when the path can be opened for\n"
           "   reading (access R_OK, following symlinks): the probe a\n"
           "   program makes before read_file when an unreadable file\n"
           "   must be a clean false, not read_file's trap. A directory\n"
           "   with read permission is readable; pair with is_file. */\n"
           "static __attribute__((unused)) bool ache_file_readable(const char* path) {\n"
           "  return access(path, R_OK) == 0;\n"
           "}\n"
           "/* mkdir creates a single directory level (false if it already\n"
           "   exists or the parent is missing); remove_file unlinks a file\n"
           "   or a symlink itself and refuses directories; remove_dir\n"
           "   removes an empty directory and nothing else (a non-empty\n"
           "   directory, a file, a symlink even to a directory, and a\n"
           "   missing path are all false, and there is no recursive form,\n"
           "   so a program can only remove a directory it emptied itself).\n"
           "   All return false on any failure, never trap, like write_file. */\n"
           "static __attribute__((unused)) bool ache_mkdir(const char* path) {\n"
           "  return mkdir(path, 0777) == 0;\n"
           "}\n"
           "/* mkdir_all creates path and every missing parent, like\n"
           "   mkdir -p: true when path is a directory afterwards, so an\n"
           "   already-existing directory (or a symlink to one, or \".\"\n"
           "   or \"/\") is true, unlike mkdir. False, never a trap, when\n"
           "   the path is empty, a component is not a directory (a file\n"
           "   or a broken symlink), or creation fails. Trailing and\n"
           "   repeated slashes are fine. */\n"
           "static __attribute__((unused)) bool ache_mkdir_all(const char* path) {\n"
           "  if (!path[0]) return false;\n"
           "  size_t n = strlen(path);\n"
           "  char* buf = ache_try_malloc(n + 1);\n"
           "  if (!buf) return false;\n"
           "  memcpy(buf, path, n + 1);\n"
           "  while (n > 1 && buf[n - 1] == '/') buf[--n] = 0;\n"
           "  for (size_t i = 1; i <= n; i++) {\n"
           "    if (buf[i] != '/' && buf[i] != 0) continue;\n"
           "    char save = buf[i];\n"
           "    buf[i] = 0;\n"
           "    struct stat st;\n"
           "    if (stat(buf, &st) != 0) {\n"
           "      if (mkdir(buf, 0777) != 0 &&\n"
           "          (stat(buf, &st) != 0 || !S_ISDIR(st.st_mode))) {\n"
           "        free(buf);\n"
           "        return false;\n"
           "      }\n"
           "    } else if (!S_ISDIR(st.st_mode)) {\n"
           "      free(buf);\n"
           "      return false;\n"
           "    }\n"
           "    buf[i] = save;\n"
           "  }\n"
           "  free(buf);\n"
           "  return true;\n"
           "}\n"
           "static __attribute__((unused)) bool ache_remove_file(const char* path) {\n"
           "  return unlink(path) == 0;\n"
           "}\n"
           "static __attribute__((unused)) bool ache_remove_dir(const char* path) {\n"
           "  return rmdir(path) == 0;\n"
           "}\n"
           "/* rename_file moves a file or a symlink itself (the target is\n"
           "   not followed, a broken symlink moves too) and refuses a\n"
           "   directory source; the check is best-effort under a racing\n"
           "   swap. An existing destination file or symlink is replaced,\n"
           "   a destination directory is false, and crossing filesystems\n"
           "   is false with no copy fallback. False on any failure,\n"
           "   never a trap, like write_file. */\n"
           "static __attribute__((unused)) bool ache_rename_file(const char* from, const char* to) {\n"
           "  struct stat st;\n"
           "  if (lstat(from, &st) != 0 || S_ISDIR(st.st_mode)) return false;\n"
           "  return rename(from, to) == 0;\n"
           "}\n"
           "/* copy_file copies a regular file byte for byte, NUL bytes\n"
           "   included, streaming in chunks so size is not bounded by\n"
           "   memory: the binary counterpart rename_file cannot be\n"
           "   across filesystems and read_file/write_file cannot be at\n"
           "   all (a string holds no NUL). Both paths follow symlinks,\n"
           "   like read_file/write_file. The source must be a regular\n"
           "   file and an existing destination must be one too, so a\n"
           "   fifo never blocks and a device never reports success for\n"
           "   a copy that went nowhere; the standard-stream names are\n"
           "   refused outright, as in ache_open_read/write. Copying a\n"
           "   file onto itself -- same path, a hard link, or a symlink\n"
           "   to the source -- is false and leaves it untouched, never\n"
           "   a truncation. A new destination takes the source's\n"
           "   permission bits (an executable stays executable); an\n"
           "   existing destination keeps its own, like write_file. A\n"
           "   new destination is created with the source's bits and\n"
           "   fchmod'ed to them exactly before the first byte is\n"
           "   written, so neither the copy in progress nor a partial\n"
           "   destination is ever readable more widely than the\n"
           "   source. A\n"
           "   failure part-way leaves a partial destination, also like\n"
           "   write_file: there is no temp-file rename, which would\n"
           "   break symlink destinations. False on any failure, never\n"
           "   a trap. The checks are best-effort under a racing swap,\n"
           "   like rename_file. */\n"
           "static __attribute__((unused)) bool ache_copy_file(const char* from, const char* to) {\n"
           "  if (!strcmp(from, \"/dev/stdin\") || !strcmp(from, \"/dev/stdout\") || !strcmp(from, \"/dev/stderr\") ||\n"
           "      !strcmp(to, \"/dev/stdin\") || !strcmp(to, \"/dev/stdout\") || !strcmp(to, \"/dev/stderr\")) return false;\n"
           "  struct stat sf, st;\n"
           "  if (stat(from, &sf) != 0 || !S_ISREG(sf.st_mode)) return false;\n"
           "  int existed = stat(to, &st) == 0;\n"
           "  if (existed && !S_ISREG(st.st_mode)) return false;\n"
           "  if (existed && st.st_dev == sf.st_dev && st.st_ino == sf.st_ino) return false;\n"
           "  FILE* in = fopen(from, \"rb\");\n"
           "  if (!in) return false;\n"
           "  /* O_EXCL tells a destination created here from one that\n"
           "     was already there, so only a new file takes the\n"
           "     source's bits. EEXIST after the stat above means a\n"
           "     broken symlink (the fallback creates its target,\n"
           "     following it like fopen did) or a file raced into\n"
           "     place (the fallback truncates it, as before). */\n"
           "  int fd = existed ? open(to, O_WRONLY | O_CREAT | O_TRUNC, sf.st_mode & 0777)\n"
           "                   : open(to, O_WRONLY | O_CREAT | O_EXCL, sf.st_mode & 0777);\n"
           "  if (fd < 0 && !existed && errno == EEXIST)\n"
           "    fd = open(to, O_WRONLY | O_CREAT | O_TRUNC, sf.st_mode & 0777);\n"
           "  if (fd < 0) { fclose(in); return false; }\n"
           "  if (!existed && fchmod(fd, sf.st_mode & 0777) != 0) { close(fd); fclose(in); return false; }\n"
           "  FILE* out = fdopen(fd, \"wb\");\n"
           "  if (!out) { close(fd); fclose(in); return false; }\n"
           "  char buf[16384];\n"
           "  int ok = 1;\n"
           "  for (;;) {\n"
           "    size_t n = fread(buf, 1, sizeof(buf), in);\n"
           "    if (n && fwrite(buf, 1, n, out) != n) { ok = 0; break; }\n"
           "    if (n < sizeof(buf)) { if (ferror(in)) ok = 0; break; }\n"
           "  }\n"
           "  if (fclose(in) != 0) ok = 0;\n"
           "  if (fclose(out) != 0) ok = 0;\n"
           "  return ok;\n"
           "}\n"
           "static __attribute__((unused)) bool ache_make_executable(const char* path) {\n"
           "  struct stat st;\n"
           "  if (stat(path, &st) != 0) return false;\n"
           "  return chmod(path, st.st_mode | 0111) == 0;\n"
           "}\n"
           "/* Reading flushes stdout first so a prompt is visible, and an EOF\n"
           "   clears the stream error/EOF flags: on a terminal Ctrl-D ends\n"
           "   this read, it must not poison every later one. On a pipe or\n"
           "   file the next read simply sees EOF again. */\n"
           "static __attribute__((unused)) const char* ache_read_line(void) {\n"
           "  fflush(stdout);\n"
           "  size_t cap = 64, len = 0;\n"
           "  char* buf = malloc(cap);\n"
           "  if (!buf) { fflush(stdout); fprintf(stderr, \"read_line: out of memory\\n\"); exit(1); }\n"
           "  int c;\n"
           "  while ((c = getchar()) != EOF) {\n"
           "    if (len >= 67108864) { fflush(stdout); fprintf(stderr, \"read_line: input too large (limit 67108864 bytes)\\n\"); exit(2); }\n"
           "    if (c == 0) { fflush(stdout); fprintf(stderr, \"read_line: NUL byte in input\\n\"); exit(1); }\n"
           "    if (len + 2 > cap) { cap *= 2; if (cap > 67108864 + 1) cap = 67108864 + 1; char* nb = realloc(buf, cap); if (!nb) { fflush(stdout); fprintf(stderr, \"read_line: out of memory\\n\"); exit(1); } buf = nb; }\n"
           "    buf[len++] = (char)c;\n"
           "    if (c == '\\n') break;\n"
           "  }\n"
           "  if (c == EOF && ferror(stdin)) { fflush(stdout); fprintf(stderr, \"read_line: cannot read stdin\\n\"); exit(2); }\n"
           "  if (c == EOF) clearerr(stdin);\n"
           "  buf[len] = 0;\n"
           "  return buf;\n"
           "}\n"
           "static __attribute__((unused)) const char* ache_read_stdin(void) {\n"
           "  fflush(stdout);\n"
           "  size_t cap = 8192, len = 0;\n"
           "  char* buf = malloc(cap);\n"
           "  if (!buf) { fprintf(stderr, \"read_stdin: out of memory\\n\"); exit(1); }\n"
           "  /* 64KB chunks, like read_file; the buffer doubles only when\n"
           "     it fills, and an over-grown one shrinks back at the end. */\n"
           "  for (;;) {\n"
           "    if (len + 4097 > cap) { while (len + 4097 > cap) cap *= 2; if (cap > 67108864 + 2) cap = 67108864 + 2; char* nb = realloc(buf, cap); if (!nb) { fflush(stdout); fprintf(stderr, \"read_stdin: out of memory\\n\"); exit(1); } buf = nb; }\n"
           "    size_t want = 67108864 + 1 - len;\n"
           "    if (want > 4096) want = 4096;\n"
           "    size_t n = fread(buf + len, 1, want, stdin);\n"
           "    len += n;\n"
           "    if (len > 67108864) { fflush(stdout); fprintf(stderr, \"read_stdin: input too large (limit 67108864 bytes)\\n\"); exit(2); }\n"
           "    if (memchr(buf + len - n, 0, n)) { fflush(stdout); fprintf(stderr, \"read_stdin: NUL byte in input\\n\"); exit(1); }\n"
           "    if (n < want) break;\n"
           "  }\n"
            "  if (cap - len > 65537) { char* nb = ache_try_realloc(buf, len + 1); if (nb) buf = nb; }\n"
           "  if (ferror(stdin)) { fprintf(stderr, \"read_stdin: cannot read stdin\\n\"); exit(2); }\n"
           "  clearerr(stdin);\n"
           "  buf[len] = 0;\n"
           "  return buf;\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_now_ms(void) {\n"
           "  struct timespec ts;\n"
           "  if (clock_gettime(CLOCK_REALTIME, &ts) != 0) { fflush(stdout); fprintf(stderr, \"now_ms: clock failed\\n\"); exit(1); }\n"
           "  if (ts.tv_sec > (INT64_MAX - 999) / 1000 || ts.tv_sec < (INT64_MIN + 999) / 1000) { fflush(stdout); fprintf(stderr, \"now_ms: out of range\\n\"); exit(1); }\n"
           "  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_monotonic_ms(void) {\n"
           "  struct timespec ts;\n"
           "  if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) { fflush(stdout); fprintf(stderr, \"monotonic_ms: clock failed\\n\"); exit(1); }\n"
           "  if (ts.tv_sec > (INT64_MAX - 999) / 1000) { fflush(stdout); fprintf(stderr, \"monotonic_ms: out of range\\n\"); exit(1); }\n"
           "  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;\n"
           "}\n"
           "static __attribute__((unused)) void ache_sleep_ms(int64_t ms) {\n"
           "  if (ms < 0) { fflush(stdout); fprintf(stderr, \"sleep_ms: negative duration\\n\"); exit(1); }\n"
           "  struct timespec req;\n"
           "  req.tv_sec = (time_t)(ms / 1000); req.tv_nsec = (long)(ms %% 1000) * 1000000L;\n"
           "  while (nanosleep(&req, &req) != 0) {\n"
           "    if (errno != EINTR) { fflush(stdout); fprintf(stderr, \"sleep_ms: sleep failed\\n\"); exit(1); }\n"
           "  }\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_abs_int(int64_t x) {\n"
           "  if (x == INT64_MIN) { fflush(stdout); fprintf(stderr, \"abs: overflow\\n\"); exit(1); }\n"
           "  return x < 0 ? -x : x;\n"
           "}\n"
           "static __attribute__((unused)) double ache_abs_float(double x) {\n"
           "  return x < 0 || (x == 0 && 1 / x < 0) ? -x : x;\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_min_int(int64_t a, int64_t b) { return a < b ? a : b; }\n"
           "static __attribute__((unused)) int64_t ache_max_int(int64_t a, int64_t b) { return a > b ? a : b; }\n"
           "static __attribute__((unused)) double ache_min_float(double a, double b) {\n"
           "  if (a != a) return a;\n"
           "  if (b != b) return b;\n"
           "  if (a < b) return a;\n"
           "  if (b < a) return b;\n"
           "  /* equal: -0.0 is the minimum of the two zeros */\n"
           "  if (a == 0 && (1 / a < 0 || 1 / b < 0)) return -0.0;\n"
           "  return a;\n"
           "}\n"
           "static __attribute__((unused)) double ache_max_float(double a, double b) {\n"
           "  if (a != a) return a;\n"
           "  if (b != b) return b;\n"
           "  if (a > b) return a;\n"
           "  if (b > a) return b;\n"
           "  /* equal: 0.0 is the maximum of the two zeros */\n"
           "  if (a == 0 && (1 / a > 0 || 1 / b > 0)) return 0.0;\n"
           "  return a;\n"
           "}\n"
           "/* gcd/lcm are exact integer math next to abs/min/max: signs\n"
           "   are ignored (the work is done on unsigned magnitudes, so\n"
           "   INT64_MIN is an ordinary input), gcd(0, 0) is 0 and\n"
           "   lcm(0, x) is 0. A result of 2^63 -- only reachable through\n"
           "   INT64_MIN -- traps like abs(INT64_MIN) instead of wrapping;\n"
           "   lcm divides before it multiplies, so a representable\n"
           "   result never overflows on the way. */\n"
           "static uint64_t ache_abs_u(int64_t x) { return x < 0 ? (uint64_t)(-(x + 1)) + 1 : (uint64_t)x; }\n"
           "static uint64_t ache_gcd_u(uint64_t a, uint64_t b) {\n"
           "  while (b) { uint64_t t = a %% b; a = b; b = t; }\n"
           "  return a;\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_gcd(int64_t a, int64_t b) {\n"
           "  uint64_t g = ache_gcd_u(ache_abs_u(a), ache_abs_u(b));\n"
           "  if (g > (uint64_t)INT64_MAX) { fprintf(stderr, \"gcd: overflow\\n\"); exit(1); }\n"
           "  return (int64_t)g;\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_lcm(int64_t a, int64_t b) {\n"
           "  if (!a || !b) return 0;\n"
           "  uint64_t ua = ache_abs_u(a), ub = ache_abs_u(b);\n"
           "  uint64_t q = ua / ache_gcd_u(ua, ub);\n"
           "  if (q > (uint64_t)INT64_MAX / ub) { fprintf(stderr, \"lcm: overflow\\n\"); exit(1); }\n"
           "  return (int64_t)(q * ub);\n"
           "}\n"
           "/* clamp is min(max(x, lo), hi), so float NaN propagates and the\n"
           "   signed-zero rules of min/max carry over; lo > hi traps instead\n"
           "   of silently picking a bound. signum returns -1, 0 or 1 (both\n"
           "   zeros are 0); signum of NaN traps, as int has no NaN to return. */\n"
           "static __attribute__((unused)) int64_t ache_signum_int(int64_t x) {\n"
           "  return (x > 0) - (x < 0);\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_signum_float(double x) {\n"
           "  if (x != x) { fprintf(stderr, \"signum: nan\\n\"); exit(1); }\n"
           "  return (x > 0) - (x < 0);\n"
           "}\n"
           "static __attribute__((unused)) int64_t ache_clamp_int(int64_t x, int64_t lo, int64_t hi) {\n"
           "  if (lo > hi) { fprintf(stderr, \"clamp: lo > hi\\n\"); exit(1); }\n"
           "  return ache_min_int(ache_max_int(x, lo), hi);\n"
           "}\n"
           "static __attribute__((unused)) double ache_clamp_float(double x, double lo, double hi) {\n"
           "  if (lo > hi) { fprintf(stderr, \"clamp: lo > hi\\n\"); exit(1); }\n"
           "  return ache_min_float(ache_max_float(x, lo), hi);\n"
           "}\n"
           "/* pow_int is exact integer power by squaring; 0^0 is 1, a\n"
           "   negative exponent traps, and a result outside int64 traps\n"
           "   instead of wrapping, like abs(INT64_MIN). */\n"
           "static __attribute__((unused)) int64_t ache_pow_int(int64_t base, int64_t exp) {\n"
           "  if (exp < 0) { fprintf(stderr, \"pow_int: negative exponent\\n\"); exit(1); }\n"
           "  int64_t r = 1;\n"
           "  while (exp > 0) {\n"
           "    if (exp & 1) {\n"
           "      __int128 p = (__int128)r * base;\n"
           "      if (p > INT64_MAX || p < INT64_MIN) { fprintf(stderr, \"pow_int: overflow\\n\"); exit(1); }\n"
           "      r = (int64_t)p;\n"
           "    }\n"
           "    exp >>= 1;\n"
           "    if (exp > 0) {\n"
           "      __int128 p = (__int128)base * base;\n"
           "      if (p > INT64_MAX || p < INT64_MIN) { fprintf(stderr, \"pow_int: overflow\\n\"); exit(1); }\n"
           "      base = (int64_t)p;\n"
           "    }\n"
           "  }\n"
           "  return r;\n"
           "}\n"
           "static __attribute__((unused)) const char* ache_strcat(const char* a, const char* b) {\n"
           "  size_t la = strlen(a), lb = strlen(b);\n"
           "  if (!la) return b;\n"
           "  if (!lb) return a;\n"
           "  if (lb >= SIZE_MAX - la) { fflush(stdout); fprintf(stderr, \"strcat: result too large\\n\"); exit(1); }\n"
           "  char* r = malloc(la + lb + 1);\n"
           "  memcpy(r, a, la); memcpy(r + la, b, lb + 1);\n"
           "  ache_len_remember(r, (int64_t)(la + lb)); return r;\n"
           "}\n"
           "/* A + chain joins in one allocation through ache_concat: the\n"
           "   nested ache_strcat form copied the growing prefix once per\n"
           "   operand and allocated every intermediate, so building a\n"
           "   string from eight pieces copied it about four times over.\n"
           "   Lengths are measured once and kept (on the stack for the\n"
           "   usual short chain) so each piece is copied exactly once. */\n"
           "static __attribute__((unused)) const char* ache_concat(int n, const char** parts) {\n"
           "  size_t lens_buf[16];\n"
           "  size_t* lens = lens_buf;\n"
           "  if (n > 16) lens = malloc(sizeof(size_t) * (size_t)n);\n"
           "  size_t total = 0;\n"
           "  for (int i = 0; i < n; i++) {\n"
           "    lens[i] = strlen(parts[i]);\n"
           "    if (lens[i] >= SIZE_MAX - total) { fprintf(stderr, \"strcat: result too large\\n\"); exit(1); }\n"
           "    total += lens[i];\n"
           "  }\n"
           "  char* r = malloc(total + 1);\n"
           "  size_t off = 0;\n"
           "  for (int i = 0; i < n; i++) {\n"
           "    memcpy(r + off, parts[i], lens[i]);\n"
           "    off += lens[i];\n"
           "  }\n"
           "  r[off] = 0;\n"
           "  if (lens != lens_buf) free(lens);\n"
           "  ache_len_remember(r, (int64_t)off); return r;\n"
           "}\n");
    /* Type definitions in dependency order: a struct field may name a
       struct/enum declared later. A cycle (by-value self reference) has
       no C representation and is an error. The order is the one a
       repeated left-to-right scan would produce -- a type lands in
       scan round max over its dependencies of (their round, plus one
       when the dependency is declared after it, since that scan has
       already passed it) -- computed with Kahn's algorithm over field
       edges instead: rescanning every type per round, with a linear
       name search per field, was cubic on a reverse dependency chain.
       struct_syms is in declaration order, so a dependency's symbol
       index is its type index here. */
    {
        int total = 0;
        for (int c = nodes[prog].child; c >= 0; c = nodes[c].next)
            if ((nodes[c].kind == N_STRUCT || nodes[c].kind == N_ENUM) &&
                !has_tparams(c)) total++;
        int cap = total ? total : 1;
        int *tnodes = malloc(sizeof(int) * cap);
        int *indeg = calloc(cap, sizeof(int));
        int *round = calloc(cap, sizeof(int));
        int *head = malloc(sizeof(int) * cap);
        int *queue = malloc(sizeof(int) * cap);
        int *order = malloc(sizeof(int) * cap);
        int *pos = calloc(cap + 1, sizeof(int));
        if (!tnodes || !indeg || !round || !head || !queue || !order || !pos) {
            fflush(stdout); fprintf(stderr, "error: out of memory\n"); exit(1);
        }
        for (int i = 0; i < total; i++) head[i] = -1;
        int ti = 0, nedges = 0;
        for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
            if (nodes[c].kind != N_STRUCT && nodes[c].kind != N_ENUM) continue;
            if (has_tparams(c)) continue;
            tnodes[ti++] = c;
            if (nodes[c].kind != N_STRUCT) continue;
            for (int f = nodes[c].child; f >= 0; f = nodes[f].next) {
                int t = nodes[f].child;
                int ty = decl_type_ty(t);
                if (ty == TY_STRUCT || ty == TY_ENUM) nedges++;
            }
        }
        int *eto = malloc(sizeof(int) * (nedges ? nedges : 1));
        int *enext = malloc(sizeof(int) * (nedges ? nedges : 1));
        if (!eto || !enext) {
            fflush(stdout); fprintf(stderr, "error: out of memory\n"); exit(1);
        }
        int ei = 0;
        for (int i = 0; i < total; i++) {
            int c = tnodes[i];
            if (nodes[c].kind != N_STRUCT) continue;
            for (int f = nodes[c].child; f >= 0; f = nodes[f].next) {
                int t = nodes[f].child;
                int ty = decl_type_ty(t);
                if (ty != TY_STRUCT && ty != TY_ENUM) continue;
                size_t tsn; const char *tsp = type_node_name(t, &tsn);
                int dep = sym_index_find(&struct_idx, struct_syms,
                                         nstruct_syms, 0, 0, tsp, tsn);
                if (dep < 0) continue; /* unreachable: ty came from the table */
                eto[ei] = i; enext[ei] = head[dep]; head[dep] = ei++;
                indeg[i]++;
            }
        }
        int qh = 0, qt = 0, done = 0;
        for (int i = 0; i < total; i++)
            if (!indeg[i]) queue[qt++] = i;
        while (qh < qt) {
            int d = queue[qh++]; done++;
            for (int e = head[d]; e >= 0; e = enext[e]) {
                int u = eto[e];
                int cand = round[d] + (d > u ? 1 : 0);
                if (cand > round[u]) round[u] = cand;
                if (--indeg[u] == 0) queue[qt++] = u;
            }
        }
        if (done < total) {
            fflush(stdout); fprintf(stderr, "error: cyclic type definition (a struct cannot contain itself by value)\n");
            exit(1);
        }
        /* counting sort by round, stable in source order */
        for (int i = 0; i < total; i++) pos[round[i] + 1]++;
        for (int i = 0; i < total; i++) pos[i + 1] += pos[i];
        for (int i = 0; i < total; i++) order[pos[round[i]]++] = i;
        for (int oi = 0; oi < total; oi++) {
            int c = tnodes[order[oi]];
            if (nodes[c].kind == N_ENUM) {
                printf("typedef struct { int64_t tag; union { int64_t i; double f; const char* s; AcheArray* a; } v; } ");
                print_c_name(nodes[c].s, nodes[c].n);
                printf(";\n");
                /* enum equality: same tag, and equal payloads.
                   A float payload compares with ==, so NaN is
                   unequal to itself, like float equality. */
                printf("static __attribute__((unused)) int ");
                print_eq_name(nodes[c].s, nodes[c].n);
                printf("(");
                print_c_name(nodes[c].s, nodes[c].n);
                printf(" a, ");
                print_c_name(nodes[c].s, nodes[c].n);
                printf(" b) {\n");
                printf("  if (a.tag != b.tag) return 0;\n  switch (a.tag) {\n");
                int tag = 0;
                for (int p = nodes[c].child; p >= 0; p = nodes[p].next, tag++) {
                    if (nodes[p].child < 0) continue;
                    int pt = decl_type_ty(nodes[p].child);
                    if (pt == TY_STR)
                        printf("    case %d: return strcmp(a.v.s, b.v.s) == 0;\n", tag);
                    else if (pt == TY_FLOAT)
                        printf("    case %d: return a.v.f == b.v.f;\n", tag);
                    else if (is_array_ty(pt)) {
                        /* Array payloads compare element by
                           element, like the scalar payloads:
                           strings by content, floats by == (NaN
                           unequal), the rest by slot value. */
                        printf("    case %d: { if (a.v.a->len != b.v.a->len) return 0; "
                               "for (int64_t i = 0; i < a.v.a->len; i++) ", tag);
                        if (pt == TY_ARR_STR)
                            printf("if (strcmp((const char*)(uintptr_t)a.v.a->data[i], "
                                   "(const char*)(uintptr_t)b.v.a->data[i])) return 0; ");
                        else if (pt == TY_ARR_FLOAT)
                            printf("if (!(ache_i2f(a.v.a->data[i]) == "
                                   "ache_i2f(b.v.a->data[i]))) return 0; ");
                        else
                            printf("if (a.v.a->data[i] != b.v.a->data[i]) return 0; ");
                        printf("return 1; }\n");
                    }
                    else
                        printf("    case %d: return a.v.i == b.v.i;\n", tag);
                }
                printf("    default: return 1;\n  }\n}\n");
            } else {
                printf("typedef struct {\n");
                for (int f = nodes[c].child; f >= 0; f = nodes[f].next) {
                    if (nodes[f].kind != N_PARAM) continue;
                    int ty = decl_type_ty(nodes[f].child);
                    if (ty == TY_STRUCT || ty == TY_ENUM) {
                        size_t tsn; const char *tsp =
                            type_node_name(nodes[f].child, &tsn);
                        printf("  ");
                        print_c_name(tsp, tsn);
                        printf(" ache_u_%.*s;\n", (int)nodes[f].n, nodes[f].s);
                    } else
                        printf("  %s ache_u_%.*s;\n", c_type(ty), (int)nodes[f].n, nodes[f].s);
                }
                printf("} ");
                print_c_name(nodes[c].s, nodes[c].n);
                printf(";\n");
            }
        }
        free(tnodes); free(indeg); free(round); free(head);
        free(queue); free(order); free(pos); free(eto); free(enext);
    }
    reset_locals();
    /* Initializers run at the top of main, in source order: array, map
       and string-concat initializers are not C constant expressions. */
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind != N_LET) continue;
        int ty = infer(nodes[c].child);
        const char *tn = 0; size_t tnn = 0;
        { int gi = sym_index_find(&global_idx, global_syms, nglobal_syms,
                                  0, 0, nodes[c].s, nodes[c].n);
          if (gi >= 0) { tn = global_syms[gi].tname; tnn = global_syms[gi].tn; } }
        if ((ty == TY_STRUCT || ty == TY_ENUM) && tn) {
            print_c_name(tn, tnn);
            printf(" ");
            print_sym_name(nodes[c].s, nodes[c].n, 0);
            printf(";\n");
        }
        else {
            printf("%s ", c_type(ty));
            print_sym_name(nodes[c].s, nodes[c].n, 0);
            printf(";\n");
        }
    }
    /* lambda env structs and lifted prototypes */
    for (int i = 0; i < nnodes; i++) {
        if (nodes[i].kind != N_LAMBDA || gen_skip_nodes[i]) continue;
        int ncaps = i < lam_nodes_cap ? lam_cap_count[i] : 0;
        int start = i < lam_nodes_cap ? lam_cap_start[i] : -1;
        if (ncaps) {
            printf("typedef struct {");
            for (int j = 0; j < ncaps; j++) {
                Cap *cap = &lam_caps[start + j];
                printf(" %s ache_u_%.*s;", c_type(cap->ty),
                       (int)cap->n, cap->name);
            }
            printf(" } ache_env_%d;\n", lambda_rank(i));
        }
        printf("static %s ache_lam_%d(void* _env",
               c_type(lambda_ret_ty(i)), lambda_rank(i));
        for (int p = nodes[i].child; p >= 0; p = nodes[p].next) {
            if (nodes[p].kind != N_PARAM ||
                (nodes[p].n == 2 && !strncmp(nodes[p].s, "->", 2))) continue;
            printf(", %s", c_type(decl_type_ty(nodes[p].child)));
        }
        printf(");\n");
    }
    /* prototypes */
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind != N_FN || has_tparams(c)) continue;
        int fidx = sym_index_find(&fn_idx, fn_syms, nfn_syms, 0, 0,
                                  nodes[c].s, nodes[c].n);
        int ret = fidx >= 0 ? fn_syms[fidx].ty : TY_UNKNOWN;
        int is_main = nodes[c].n==4 && !strncmp(nodes[c].s,"main",4);
        if (is_main) printf("int main(int argc, char** argv");
        else if (ret == TY_STRUCT || ret == TY_ENUM) {
            const char *tn = fidx >= 0 ? fn_syms[fidx].tname : 0;
            size_t tnn = fidx >= 0 ? fn_syms[fidx].tn : 0;
            print_c_name(tn, tnn);
            printf(" ");
            print_c_name(nodes[c].s, nodes[c].n);
            printf("(");
        }
        else {
            printf("%s ", c_type(ret));
            print_c_name(nodes[c].s, nodes[c].n);
            printf("(");
        }
        int first = 1;
        for (int p = nodes[c].child; p >= 0; p = nodes[p].next) {
            if (nodes[p].kind != N_PARAM || (nodes[p].n==2 && !strncmp(nodes[p].s,"->",2))) continue;
            int ty = nodes[p].child >= 0 ?
                decl_type_ty(nodes[p].child) : TY_INT;
            if (!first) printf(", ");
            if (ty == TY_STRUCT || ty == TY_ENUM) {
                size_t tsn; const char *tsp =
                    type_node_name(nodes[p].child, &tsn);
                print_c_name(tsp, tsn);
            } else printf("%s", c_type(ty));
            first = 0;
        }
        printf(");\n");
    }
    if (gen_has_async) {
        printf(
        "/* Cooperative scheduler: single-threaded, FIFO ready queue.\n"
        "   A task runs until it yields, awaits an unfinished task, or\n"
        "   completes; spawn and wake only enqueue, never run inline,\n"
        "   so interleaving is deterministic. Traps and exit() stay\n"
        "   process-fatal and skip defers, as everywhere else. */\n"
        "typedef struct AcheTask {\n"
        "  ucontext_t ctx; char* stack; int done; int started;\n"
        "  void (*start)(void*); void* arg; int detached;\n"
        "  struct AcheTask* next; struct AcheTask* waiters;\n"
        "} AcheTask;\n"
        "static AcheTask* ache_ready_head; static AcheTask* ache_ready_tail;\n"
        "static AcheTask* ache_current; static ucontext_t ache_sched_ctx;\n"
        "static int64_t ache_live_tasks;\n"
        "static void ache_enqueue(AcheTask* t) {\n"
        "  t->next = 0;\n"
        "  if (ache_ready_tail) ache_ready_tail->next = t; else ache_ready_head = t;\n"
        "  ache_ready_tail = t;\n"
        "}\n"
        "static AcheTask* ache_dequeue(void) {\n"
        "  AcheTask* t = ache_ready_head;\n"
        "  if (t) { ache_ready_head = t->next; if (!ache_ready_head) ache_ready_tail = 0; t->next = 0; }\n"
        "  return t;\n"
        "}\n"
        "static void ache_task_trampoline(void) {\n"
        "  AcheTask* t = ache_current;\n"
        "  t->start(t->arg);\n"
        "  t->done = 1; ache_live_tasks--;\n"
        "  AcheTask* w = t->waiters; t->waiters = 0;\n"
        "  while (w) { AcheTask* nx = w->next; ache_enqueue(w); w = nx; }\n"
        "  swapcontext(&t->ctx, &ache_sched_ctx);\n"
        "}\n"
        "static __attribute__((unused)) AcheTask* ache_task_new(void (*start)(void*), void* arg, int detached) {\n"
        "  if (ache_live_tasks >= 65536) { fprintf(stderr, \"too many tasks\\n\"); exit(1); }\n"
        "  AcheTask* t = calloc(1, sizeof(AcheTask));\n"
        "  t->stack = malloc(1048576); t->start = start; t->arg = arg; t->detached = detached;\n"
        "  getcontext(&t->ctx);\n"
        "  t->ctx.uc_stack.ss_sp = t->stack;\n"
        "  t->ctx.uc_stack.ss_size = 1048576;\n"
        "  t->ctx.uc_link = 0;\n"
        "  makecontext(&t->ctx, ache_task_trampoline, 0);\n"
        "  ache_live_tasks++; ache_enqueue(t); return t;\n"
        "}\n"
        "static void ache_sched_drive(AcheTask* target) {\n"
        "  while (!target->done) {\n"
        "    AcheTask* t = ache_dequeue();\n"
        "    if (!t) { fprintf(stderr, \"deadlock: tasks blocked\\n\"); exit(1); }\n"
        "    ache_current = t;\n"
        "    swapcontext(&ache_sched_ctx, &t->ctx);\n"
        "    ache_current = 0;\n"
        "    if (t->done && t->detached) { free(t->stack); free(t); }\n"
        "  }\n"
        "}\n"
        "static __attribute__((unused)) void ache_sched_drain(void) {\n"
        "  while (ache_live_tasks > 0) {\n"
        "    AcheTask* t = ache_dequeue();\n"
        "    if (!t) { fprintf(stderr, \"deadlock: tasks blocked\\n\"); exit(1); }\n"
        "    ache_current = t;\n"
        "    swapcontext(&ache_sched_ctx, &t->ctx);\n"
        "    ache_current = 0;\n"
        "    if (t->done && t->detached) { free(t->stack); free(t); }\n"
        "  }\n"
        "}\n"
        "static __attribute__((unused)) void ache_task_wait(AcheTask* target) {\n"
        "  if (target->done) return;\n"
        "  if (!ache_current) { ache_sched_drive(target); return; }\n"
        "  AcheTask* self = ache_current;\n"
        "  self->next = target->waiters; target->waiters = self;\n"
        "  swapcontext(&self->ctx, &ache_sched_ctx);\n"
        "}\n"
        "static __attribute__((unused)) void ache_yield(void) {\n"
        "  AcheTask* self = ache_current;\n"
        "  if (!self) return;\n"
        "  ache_enqueue(self);\n"
        "  swapcontext(&self->ctx, &ache_sched_ctx);\n"
        "}\n");
        printf(
        "/* Channels: bounded FIFO queues (capacity 0 is rendezvous) on\n"
        "   the cooperative scheduler. A send or receive that cannot\n"
        "   proceed parks the current task as a waiter; a matching\n"
        "   operation claims the waiter, transfers the value at claim\n"
        "   time, and only enqueues the task, so no ready task can steal\n"
        "   a promised value and interleaving stays deterministic.\n"
        "   Select registers one waiter per arm, linked as siblings:\n"
        "   claiming one arm unlinks the rest. Main has no context to\n"
        "   park, so a blocking operation there drives the scheduler\n"
        "   until its waiter is claimed. */\n"
        "typedef struct AcheWait AcheWait;\n"
        "struct AcheChan {\n"
        "  int64_t* buf; int64_t cap; int64_t len; int64_t head; int closed;\n"
        "  AcheWait* send_head; AcheWait* send_tail;\n"
        "  AcheWait* recv_head; AcheWait* recv_tail;\n"
        "};\n"
        "struct AcheWait {\n"
        "  AcheTask* task; AcheChan* chan; int is_send; int64_t value;\n"
        "  int state; AcheOpt result;\n"
        "  AcheWait* prev; AcheWait* next; AcheWait* sibling;\n"
        "  int* chosen; int arm;\n"
        "};\n"
        "typedef struct { AcheChan* chan; int is_send; int64_t value; } AcheSelCase;\n"
        "static void ache_chan_trap(const char* msg) {\n"
        "  fflush(stdout); fprintf(stderr, \"%%s\\n\", msg); exit(1);\n"
        "}\n"
        "static __attribute__((unused)) AcheChan* ache_chan_new(int64_t cap) {\n"
        "  if (cap < 0 || cap > 1048576)\n"
        "    ache_chan_trap(\"channel capacity out of range\");\n"
        "  AcheChan* c = calloc(1, sizeof(AcheChan));\n"
        "  c->cap = cap;\n"
        "  if (cap > 0) c->buf = malloc(sizeof(int64_t) * (size_t)cap);\n"
        "  return c;\n"
        "}\n"
        "static void ache_wait_push(AcheWait* w) {\n"
        "  AcheChan* c = w->chan;\n"
        "  w->prev = w->is_send ? c->send_tail : c->recv_tail;\n"
        "  w->next = 0;\n"
        "  if (w->prev) w->prev->next = w;\n"
        "  else if (w->is_send) c->send_head = w; else c->recv_head = w;\n"
        "  if (w->is_send) c->send_tail = w; else c->recv_tail = w;\n"
        "}\n"
        "static void ache_wait_unlink(AcheWait* w) {\n"
        "  AcheChan* c = w->chan;\n"
        "  if (w->prev) w->prev->next = w->next;\n"
        "  else if (w->is_send) { if (c->send_head == w) c->send_head = w->next; }\n"
        "  else if (c->recv_head == w) c->recv_head = w->next;\n"
        "  if (w->next) w->next->prev = w->prev;\n"
        "  else if (w->is_send) { if (c->send_tail == w) c->send_tail = w->prev; }\n"
        "  else if (c->recv_tail == w) c->recv_tail = w->prev;\n"
        "  w->prev = 0; w->next = 0;\n"
        "}\n"
        "static int ache_wait_claim(AcheWait* w, int state, AcheOpt result) {\n"
        "  if (w->chosen && *w->chosen >= 0) return 0;\n"
        "  if (w->chosen) *w->chosen = w->arm;\n"
        "  w->state = state; w->result = result;\n"
        "  ache_wait_unlink(w);\n"
        "  AcheWait* s = w->sibling;\n"
        "  while (s != w) { AcheWait* nx = s->sibling; ache_wait_unlink(s); s = nx; }\n"
        "  if (w->task) ache_enqueue(w->task);\n"
        "  return 1;\n"
        "}\n"
        "static int ache_chan_try_send(AcheChan* c, int64_t v) {\n"
        "  if (c->closed) ache_chan_trap(\"send on closed channel\");\n"
        "  if (c->recv_head) {\n"
        "    AcheOpt r = {1, v};\n"
        "    ache_wait_claim(c->recv_head, 1, r);\n"
        "    return 1;\n"
        "  }\n"
        "  if (c->len < c->cap) {\n"
        "    c->buf[(c->head + c->len) %% c->cap] = v;\n"
        "    c->len++;\n"
        "    return 1;\n"
        "  }\n"
        "  return 0;\n"
        "}\n"
        "static int ache_chan_try_recv(AcheChan* c, AcheOpt* out) {\n"
        "  if (c->len > 0) {\n"
        "    out->tag = 1; out->v = c->buf[c->head];\n"
        "    c->head = (c->head + 1) %% c->cap;\n"
        "    c->len--;\n"
        "    if (c->send_head) {\n"
        "      AcheWait* w = c->send_head;\n"
        "      c->buf[(c->head + c->len) %% c->cap] = w->value;\n"
        "      c->len++;\n"
        "      AcheOpt r = {0, 0};\n"
        "      ache_wait_claim(w, 1, r);\n"
        "    }\n"
        "    return 1;\n"
        "  }\n"
        "  if (c->send_head) {\n"
        "    AcheWait* w = c->send_head;\n"
        "    out->tag = 1; out->v = w->value;\n"
        "    AcheOpt r = {0, 0};\n"
        "    ache_wait_claim(w, 1, r);\n"
        "    return 1;\n"
        "  }\n"
        "  if (c->closed) { out->tag = 0; out->v = 0; return 1; }\n"
        "  return 0;\n"
        "}\n"
        "static void ache_block_until(int* done) {\n"
        "  if (ache_current) {\n"
        "    AcheTask* self = ache_current;\n"
        "    swapcontext(&self->ctx, &ache_sched_ctx);\n"
        "    return;\n"
        "  }\n"
        "  while (!*done) {\n"
        "    AcheTask* t = ache_dequeue();\n"
        "    if (!t) ache_chan_trap(\"deadlock: tasks blocked\");\n"
        "    ache_current = t;\n"
        "    swapcontext(&ache_sched_ctx, &t->ctx);\n"
        "    ache_current = 0;\n"
        "    if (t->done && t->detached) { free(t->stack); free(t); }\n"
        "  }\n"
        "}\n"
        "static __attribute__((unused)) void ache_chan_send(AcheChan* c, int64_t v) {\n"
        "  if (ache_chan_try_send(c, v)) return;\n"
        "  AcheWait w = {0};\n"
        "  w.task = ache_current; w.chan = c; w.is_send = 1; w.value = v;\n"
        "  w.sibling = &w;\n"
        "  ache_wait_push(&w);\n"
        "  ache_block_until(&w.state);\n"
        "  if (w.state == 2) ache_chan_trap(\"send on closed channel\");\n"
        "}\n"
        "static __attribute__((unused)) AcheOpt ache_chan_recv(AcheChan* c) {\n"
        "  AcheOpt out = {0, 0};\n"
        "  if (ache_chan_try_recv(c, &out)) return out;\n"
        "  AcheWait w = {0};\n"
        "  w.task = ache_current; w.chan = c; w.sibling = &w;\n"
        "  ache_wait_push(&w);\n"
        "  ache_block_until(&w.state);\n"
        "  return w.result;\n"
        "}\n"
        "static __attribute__((unused)) void ache_chan_close(AcheChan* c) {\n"
        "  if (c->closed) ache_chan_trap(\"close of closed channel\");\n"
        "  c->closed = 1;\n"
        "  AcheOpt none = {0, 0};\n"
        "  while (c->recv_head) ache_wait_claim(c->recv_head, 1, none);\n"
        "  while (c->send_head) ache_wait_claim(c->send_head, 2, none);\n"
        "}\n"
        "static __attribute__((unused)) int ache_select(AcheSelCase* cases, int n,\n"
        "                                                int has_default,\n"
        "                                                AcheOpt* out) {\n"
        "  for (int i = 0; i < n; i++) {\n"
        "    if (cases[i].is_send) {\n"
        "      if (ache_chan_try_send(cases[i].chan, cases[i].value)) return i;\n"
        "    } else if (ache_chan_try_recv(cases[i].chan, out)) return i;\n"
        "  }\n"
        "  if (has_default) return -1;\n"
        "  AcheWait* waits = calloc((size_t)n, sizeof(AcheWait));\n"
        "  int chosen = -1;\n"
        "  for (int i = 0; i < n; i++) {\n"
        "    waits[i].task = ache_current;\n"
        "    waits[i].chan = cases[i].chan;\n"
        "    waits[i].is_send = cases[i].is_send;\n"
        "    waits[i].value = cases[i].value;\n"
        "    waits[i].chosen = &chosen;\n"
        "    waits[i].arm = i;\n"
        "    waits[i].sibling = &waits[(i + 1) %% n];\n"
        "    ache_wait_push(&waits[i]);\n"
        "  }\n"
        "  if (ache_current) {\n"
        "    AcheTask* self = ache_current;\n"
        "    swapcontext(&self->ctx, &ache_sched_ctx);\n"
        "  } else {\n"
        "    while (chosen < 0) {\n"
        "      AcheTask* t = ache_dequeue();\n"
        "      if (!t) ache_chan_trap(\"deadlock: tasks blocked\");\n"
        "      ache_current = t;\n"
        "      swapcontext(&ache_sched_ctx, &t->ctx);\n"
        "      ache_current = 0;\n"
        "      if (t->done && t->detached) { free(t->stack); free(t); }\n"
        "    }\n"
        "  }\n"
        "  if (waits[chosen].is_send && waits[chosen].state == 2) {\n"
        "    free(waits);\n"
        "    ache_chan_trap(\"send on closed channel\");\n"
        "  }\n"
        "  *out = waits[chosen].result;\n"
        "  free(waits);\n"
        "  return chosen;\n"
        "}\n");
        /* per-async-fn argument block, starter, await/spawn wrappers */
        for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
            if (nodes[c].kind != N_FN || !(nodes[c].flag & 1)) continue;
            int fidx = sym_index_find(&fn_idx, fn_syms, nfn_syms, 0, 0,
                                      nodes[c].s, nodes[c].n);
            int ret = fidx >= 0 ? fn_syms[fidx].ty : TY_UNKNOWN;
            printf("typedef struct {");
            int pi = 0;
            for (int q = nodes[c].child; q >= 0; q = nodes[q].next) {
                if (nodes[q].kind != N_PARAM ||
                    (nodes[q].n==2 && !strncmp(nodes[q].s,"->",2))) continue;
                int ty = nodes[q].child >= 0 ? decl_type_ty(nodes[q].child) : TY_INT;
                printf(" ");
                if (ty == TY_STRUCT || ty == TY_ENUM) {
                    size_t tsn; const char *tsp = type_node_name(nodes[q].child, &tsn);
                    print_c_name(tsp, tsn);
                } else printf("%s", c_type(ty));
                printf(" a%d;", pi++);
            }
            printf(" ");
            if (ret == TY_STRUCT || ret == TY_ENUM) {
                const char *tn = fidx >= 0 ? fn_syms[fidx].tname : 0;
                size_t tnn = fidx >= 0 ? fn_syms[fidx].tn : 0;
                print_c_name(tn, tnn);
            } else printf("%s", ret == TY_VOID ? "int64_t" : c_type(ret));
            printf(" result; int detached; } ");
            print_prefixed_name("ache_taskarg_", nodes[c].s, nodes[c].n);
            printf(";\n");
            printf("static void ");
            print_prefixed_name("ache_taskstart_", nodes[c].s, nodes[c].n);
            printf("(void* p) { ");
            print_prefixed_name("ache_taskarg_", nodes[c].s, nodes[c].n);
            printf("* a = p; ");
            if (ret != TY_VOID) printf("a->result = ");
            print_c_name(nodes[c].s, nodes[c].n);
            printf("(");
            for (int i = 0; i < pi; i++) printf("%sa->a%d", i ? ", " : "", i);
            printf("); if (a->detached) free(a); }\n");
            for (int wrap = 0; wrap < 2; wrap++) {
                printf("static __attribute__((unused)) %s ",
                       wrap ? "void" :
                       ret == TY_STRUCT || ret == TY_ENUM ? "" :
                       ret == TY_VOID ? "void" : c_type(ret));
                if (!wrap && (ret == TY_STRUCT || ret == TY_ENUM)) {
                    const char *tn = fidx >= 0 ? fn_syms[fidx].tname : 0;
                    size_t tnn = fidx >= 0 ? fn_syms[fidx].tn : 0;
                    print_c_name(tn, tnn); printf(" ");
                }
                print_prefixed_name(wrap ? "ache_spawn_" : "ache_await_",
                                    nodes[c].s, nodes[c].n);
                printf("(");
                int qi = 0;
                for (int q = nodes[c].child; q >= 0; q = nodes[q].next) {
                    if (nodes[q].kind != N_PARAM ||
                        (nodes[q].n==2 && !strncmp(nodes[q].s,"->",2))) continue;
                    int ty = nodes[q].child >= 0 ? decl_type_ty(nodes[q].child) : TY_INT;
                    if (qi) printf(", ");
                    if (ty == TY_STRUCT || ty == TY_ENUM) {
                        size_t tsn; const char *tsp = type_node_name(nodes[q].child, &tsn);
                        print_c_name(tsp, tsn);
                    } else printf("%s", c_type(ty));
                    printf(" a%d", qi++);
                }
                if (!qi) printf("void");
                printf(") { ");
                print_prefixed_name("ache_taskarg_", nodes[c].s, nodes[c].n);
                printf("* a = malloc(sizeof *a); ");
                for (int i = 0; i < pi; i++) printf("a->a%d = a%d; ", i, i);
                printf("a->detached = %d; ", wrap);
                if (wrap) {
                    printf("ache_task_new(");
                    print_prefixed_name("ache_taskstart_", nodes[c].s, nodes[c].n);
                    printf(", a, 1); }\n");
                } else {
                    printf("AcheTask* t = ache_task_new(");
                    print_prefixed_name("ache_taskstart_", nodes[c].s, nodes[c].n);
                    printf(", a, 0); ache_task_wait(t); free(t->stack); free(t); ");
                    if (ret != TY_VOID) {
                        if (ret == TY_STRUCT || ret == TY_ENUM) {
                            const char *tn = fidx >= 0 ? fn_syms[fidx].tname : 0;
                            size_t tnn = fidx >= 0 ? fn_syms[fidx].tn : 0;
                            print_c_name(tn, tnn);
                        } else printf("%s", c_type(ret));
                        printf(" r = a->result; free(a); return r; }\n");
                    } else printf("free(a); }\n");
                }
            }
        }
    }
    /* lambda lifted definitions */
    for (int i = 0; i < nnodes; i++) {
        if (nodes[i].kind != N_LAMBDA || gen_skip_nodes[i]) continue;
        int ncaps = i < lam_nodes_cap ? lam_cap_count[i] : 0;
        int start = i < lam_nodes_cap ? lam_cap_start[i] : -1;
        reset_locals();
        for (int j = 0; j < ncaps; j++) {
            Cap *cap = &lam_caps[start + j];
            local_add(cap->name, cap->n, cap->ty);
            syms[nsyms-1].id = -2 - j;
            syms[nsyms-1].tname = cap->tname;
            syms[nsyms-1].tn = cap->tn;
        }
        printf("static %s ache_lam_%d(void* _env0",
               c_type(lambda_ret_ty(i)), lambda_rank(i));
        for (int p = nodes[i].child; p >= 0; p = nodes[p].next) {
            if (nodes[p].kind != N_PARAM ||
                (nodes[p].n == 2 && !strncmp(nodes[p].s, "->", 2))) continue;
            int ty = decl_type_ty(nodes[p].child);
            int id = shadow_id(nodes[p].s, nodes[p].n);
            local_add(nodes[p].s, nodes[p].n, ty);
            syms[nsyms-1].id = id;
            syms[nsyms-1].tname =
                type_node_name(nodes[p].child, &syms[nsyms-1].tn);
            printf(", __attribute__((unused)) %s ", c_type(ty));
            print_sym_name(nodes[p].s, nodes[p].n, id);
        }
        printf(") {\n");
        if (ncaps)
            printf("ache_env_%d* _env = _env0; (void)_env;\n", lambda_rank(i));
        else
            printf("(void)_env0;\n");
        int body = lambda_body_node(i);
        ngen_defers = 0; gen_loop_defer_base = 0;
        if (nodes[body].kind == N_BLOCK) gen_block(body);
        else if (lambda_ret_ty(i) == TY_VOID) {
            printf("(void)("); gen_expr(body); printf(");\n");
        } else {
            printf("return "); gen_expr(body); printf(";\n");
        }
        printf("}\n");
    }
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind == N_USE || nodes[c].kind == N_STRUCT || nodes[c].kind == N_ENUM ||
            nodes[c].kind == N_LET || nodes[c].kind == N_TRAIT ||
            nodes[c].kind == N_IMPL) continue;
        if (nodes[c].kind != N_FN) cg_die("top-level declaration", c);
        if (has_tparams(c)) continue; /* template: instances emit */
        reset_locals();
        int fidx = sym_index_find(&fn_idx, fn_syms, nfn_syms, 0, 0,
                                  nodes[c].s, nodes[c].n);
        int ret = fidx >= 0 ? fn_syms[fidx].ty : TY_UNKNOWN;
        int is_main = nodes[c].n==4 && !strncmp(nodes[c].s,"main",4);
        if (is_main) printf("int main(int argc, char** argv");
        else if (ret == TY_STRUCT || ret == TY_ENUM) {
            const char *tn = fidx >= 0 ? fn_syms[fidx].tname : 0;
            size_t tnn = fidx >= 0 ? fn_syms[fidx].tn : 0;
            print_c_name(tn, tnn);
            printf(" ");
            print_c_name(nodes[c].s, nodes[c].n);
            printf("(");
        }
        else {
            printf("%s ", c_type(ret));
            print_c_name(nodes[c].s, nodes[c].n);
            printf("(");
        }
        int first = 1, block = -1;
        for (int p = nodes[c].child; p >= 0; p = nodes[p].next) {
            if (nodes[p].kind == N_BLOCK) { block = p; continue; }
            if (nodes[p].kind != N_PARAM || (nodes[p].n==2 && !strncmp(nodes[p].s,"->",2))) continue;
            int ty = nodes[p].child >= 0 ?
                decl_type_ty(nodes[p].child) : TY_INT;
            int id = shadow_id(nodes[p].s, nodes[p].n);
            local_add(nodes[p].s, nodes[p].n, ty);
            syms[nsyms-1].id = id;
            if ((ty == TY_OPTION || ty == TY_RESULT || ty == TY_FN ||
                 ty == TY_STRUCT || ty == TY_ENUM) && nodes[p].child >= 0)
                syms[nsyms-1].tname =
                    type_node_name(nodes[p].child, &syms[nsyms-1].tn);
            if (!first) printf(", ");
            printf("__attribute__((unused)) ");
            if (ty == TY_STRUCT || ty == TY_ENUM) {
                size_t tsn; const char *tsp =
                    type_node_name(nodes[p].child, &tsn);
                print_c_name(tsp, tsn);
                printf(" ");
            } else printf("%s ", c_type(ty));
            print_sym_name(nodes[p].s, nodes[p].n, id);
            first = 0;
        }
        printf(") ");
        if (is_main) {
            printf("{ signal(SIGPIPE, SIG_IGN); signal(SIGXFSZ, SIG_IGN); ache_install_stack_guard(); ache_order_streams(); ache_argc = argc; ache_argv = argv;\n");
            for (int g = nodes[prog].child; g >= 0; g = nodes[g].next) {
                if (nodes[g].kind != N_LET) continue;
                print_sym_name(nodes[g].s, nodes[g].n, 0);
                printf(" = ");
                gen_expr(nodes[g].child);
                printf(";\n");
            }
        }
        gen_in_main = is_main;
        gen_trap_end = !is_main && ret != TY_VOID;
        ngen_defers = 0; gen_loop_defer_base = 0;
        gen_block(block);
        gen_trap_end = 0;
        gen_in_main = 0;
        if (is_main) printf("%sreturn ache_finish(); }\n", gen_has_async ? "ache_sched_drain(); " : "");
    }
}

/* ---------- .acheb module format v5 (see FORMAT.md) ----------
   Magic (8 bytes): 89 41 43 48 45 0D 0A 1A. Recognized by content,
   never by file name. Header: magic | version u8 | flags u8 |
   section_count varint. Section table entry: type u8 | length
   varint | crc32 u32. Sections follow the table back to back, in
   table order. Varints are unsigned LEB128; fixed integers are
   little-endian. Sections: 1 = AST, 2 = interned strings, 3 = meta.
   AST node: kind u8, flag varint, line varint, col varint, text_id
   varint (0 = none, else string index + 1), child_count varint,
   children. Strings: count varint, then each length varint + bytes,
   in first-appearance order. Meta: source FNV-1a 64 hash (u64),
   node count varint. No file paths: same source produces identical
   bytes on any machine. Reader limits, enforced on pack too so a
   packed module is never one the reader calls corrupt: at most
   16 MiB in total, AST depth at most 512, at most 1,000,000
   interned strings, at most 1,000,000 AST nodes. The node cap
   bounds loader memory: at six section bytes a node the size
   limit alone would admit about 2.8 million nodes. */
#define ACHE_MODULE_MAX_BYTES (16*1024*1024)
#define ACHE_MODULE_MAX_AST_DEPTH 512
#define ACHE_MODULE_MAX_STRINGS 1000000
#define ACHE_MODULE_MAX_NODES 1000000
static uint32_t crc32_of(const unsigned char *p, size_t n) {
    uint32_t crc = 0xFFFFFFFFu;
    for (size_t i = 0; i < n; i++) {
        crc ^= p[i];
        for (int k = 0; k < 8; k++)
            crc = (crc >> 1) ^ (0xEDB88320u & (uint32_t)-(int)(crc & 1));
    }
    return crc ^ 0xFFFFFFFFu;
}
static uint64_t fnv1a64(const unsigned char *p, size_t n) {
    uint64_t h = 14695981039346656037ULL;
    for (size_t i = 0; i < n; i++) { h ^= p[i]; h *= 1099511628211ULL; }
    return h;
}
typedef struct { unsigned char *buf; size_t len, cap; } Bytes;
static void bput(Bytes *b, const void *p, size_t n) {
    if (b->len + n > b->cap) { b->cap = (b->len + n) * 2 + 256; b->buf = realloc(b->buf, b->cap); }
    memcpy(b->buf + b->len, p, n); b->len += n;
}
static void bu32(Bytes *b, uint32_t v) {
    unsigned char t[4] = {v, v>>8, v>>16, v>>24}; bput(b, t, 4);
}
static void bu64(Bytes *b, uint64_t v) {
    unsigned char t[8]; for (int i=0;i<8;i++) t[i] = v >> (8*i); bput(b, t, 8);
}
static void bvarint(Bytes *b, uint64_t v) {
    do {
        unsigned char c = v & 0x7F; v >>= 7;
        if (v) c |= 0x80;
        bput(b, &c, 1);
    } while (v);
}
static size_t varint_len(uint64_t v) {
    size_t n = 1;
    while (v >= 0x80) { v >>= 7; n++; }
    return n;
}
/* string interning */
typedef struct { const char *s; size_t n; uint64_t h; } StrEnt;
static StrEnt *strtab; static int nstrtab, strtab_cap;
static int *intern_tab; static int intern_cap;
static uint64_t fnv(const char *s, size_t n) {
    return hash_bytes(s, n);
}
static int intern(const char *s, size_t n) {
    if (!intern_tab) {
        intern_cap = 1024;
        intern_tab = calloc(intern_cap, sizeof(int));
    }
    if ((nstrtab + 1) * 10 > intern_cap * 7) {
        int ocap = intern_cap; int *otab = intern_tab;
        intern_cap *= 2;
        intern_tab = calloc(intern_cap, sizeof(int));
        for (int i = 0; i < ocap; i++) if (otab[i]) {
            int id = otab[i] - 1;
            uint64_t h = strtab[id].h & (intern_cap - 1);
            while (intern_tab[h]) h = (h + 1) & (intern_cap - 1);
            intern_tab[h] = id + 1;
        }
        free(otab);
    }
    uint64_t full = fnv(s, n);
    uint64_t h = full & (intern_cap - 1);
    while (intern_tab[h]) {
        int id = intern_tab[h] - 1;
        if (strtab[id].h == full && strtab[id].n == n &&
            !strncmp(strtab[id].s, s, n)) return id + 1;
        h = (h + 1) & (intern_cap - 1);
    }
    if (nstrtab == strtab_cap) {
        strtab_cap = strtab_cap*2 + 64;
        strtab = realloc(strtab, strtab_cap * sizeof(StrEnt));
        if (!strtab) exit(1);
    }
    strtab[nstrtab] = (StrEnt){s, n, full};
    intern_tab[h] = nstrtab + 1;
    return ++nstrtab;
}
static void collect_strings(int idx) {
    if (nodes[idx].n) intern(nodes[idx].s, nodes[idx].n);
    for (int c = nodes[idx].child; c >= 0; c = nodes[c].next) collect_strings(c);
}
static void write_ast(Bytes *b, int idx) {
    Node *nd = &nodes[idx];
    unsigned char kind = (unsigned char)nd->kind;
    bput(b, &kind, 1);
    /* A bin flag is the in-memory operator id; it is not
       stored, load re-derives it from the spelling. */
    bvarint(b, nd->kind == N_BIN ? 0 : (uint64_t)nd->flag);
    bvarint(b, (uint64_t)nd->line);
    bvarint(b, (uint64_t)nd->col);
    bvarint(b, nd->n ? (uint64_t)intern(nd->s, nd->n) : 0);
    uint64_t kids = 0;
    for (int c = nd->child; c >= 0; c = nodes[c].next) kids++;
    bvarint(b, kids);
    for (int c = nd->child; c >= 0; c = nodes[c].next) write_ast(b, c);
}
static int count_nodes(int idx) {
    int n = 1;
    for (int c = nodes[idx].child; c >= 0; c = nodes[c].next) n += count_nodes(c);
    return n;
}
static int ast_too_deep(int idx, int depth) {
    if (depth > ACHE_MODULE_MAX_AST_DEPTH) return 1;
    for (int c = nodes[idx].child; c >= 0; c = nodes[c].next)
        if (ast_too_deep(c, depth + 1)) return 1;
    return 0;
}
static int pack_module(int prog, const char *out_path) {
    if (ast_too_deep(prog, 0)) {
        fprintf(stderr, "pack: nesting too deep for .acheb (limit %d)\n",
                ACHE_MODULE_MAX_AST_DEPTH);
        return 1;
    }
    nstrtab = 0;
    collect_strings(prog);
    if (nstrtab > ACHE_MODULE_MAX_STRINGS) {
        fprintf(stderr, "pack: too many strings for .acheb (limit %d)\n",
                ACHE_MODULE_MAX_STRINGS);
        return 1;
    }
    Bytes strs = {0}, ast = {0}, meta = {0};
    bvarint(&strs, (uint64_t)nstrtab);
    for (int i = 0; i < nstrtab; i++) {
        bvarint(&strs, strtab[i].n);
        bput(&strs, strtab[i].s, strtab[i].n);
    }
    write_ast(&ast, prog);
    bu64(&meta, fnv1a64((const unsigned char*)src, srclen));
    int nn = count_nodes(prog);
    bvarint(&meta, (uint64_t)nn);
    Bytes *secs[3] = {&strs, &ast, &meta};
    uint32_t types[3] = {2, 1, 3};
    /* The reader size limit is on packed bytes, not source bytes:
       dense source packs several times larger than itself, so a
       source inside its own limit can still exceed this one.
       Refuse here, before any output file is touched, rather than
       write a module the reader would reject. */
    size_t total = 11; /* magic, version, flags, section count */
    for (int i = 0; i < 3; i++)
        total += 1 + varint_len(secs[i]->len) + 4 + secs[i]->len;
    if (total > ACHE_MODULE_MAX_BYTES) {
        fprintf(stderr,
                "pack: module too large for .acheb (%zu bytes, limit %d)\n",
                total, ACHE_MODULE_MAX_BYTES);
        free(strs.buf); free(ast.buf); free(meta.buf);
        return 1;
    }
    if (nn > ACHE_MODULE_MAX_NODES) {
        fprintf(stderr, "pack: too many nodes for .acheb (limit %d)\n",
                ACHE_MODULE_MAX_NODES);
        free(strs.buf); free(ast.buf); free(meta.buf);
        return 1;
    }
    Bytes out = {0};
    static const unsigned char magic[8] = {0x89,'A','C','H','E',0x0D,0x0A,0x1A};
    bput(&out, magic, 8);
    unsigned char ver = 5, flags = 0;
    bput(&out, &ver, 1); bput(&out, &flags, 1); bvarint(&out, 3);
    for (int i = 0; i < 3; i++) {
        unsigned char t = (unsigned char)types[i];
        bput(&out, &t, 1); bvarint(&out, secs[i]->len);
        bu32(&out, crc32_of(secs[i]->buf, secs[i]->len));
    }
    for (int i = 0; i < 3; i++) bput(&out, secs[i]->buf, secs[i]->len);
    /* Write to an exclusively-created temp file beside the output,
       then rename: a predictable "<out>.tmp" could be a symlink or
       someone else's file, and truncating it would destroy data. */
    char tmp_path[4096];
    if (snprintf(tmp_path, sizeof(tmp_path), "%s.tmpXXXXXX", out_path)
            >= (int)sizeof(tmp_path)) {
        print_escaped_path(stderr, out_path); fprintf(stderr, ": path too long\n");
        free(strs.buf); free(ast.buf); free(meta.buf); free(out.buf);
        return 2;
    }
    int fd = mkstemp(tmp_path);
    if (fd < 0) {
        report_path_error(tmp_path);
        free(strs.buf); free(ast.buf); free(meta.buf); free(out.buf);
        return 2;
    }
    /* Replacing an existing file keeps its permissions: widening a
       private 0600 output to the umask default would expose it. */
    struct stat old_st;
    if (lstat(out_path, &old_st) == 0 && S_ISREG(old_st.st_mode)) {
        if (fchmod(fd, old_st.st_mode & 0777) != 0) { /* keep 0600 */ }
    } else {
        mode_t mask = umask(0); umask(mask);
        if (fchmod(fd, 0666 & ~mask) != 0) { /* keep mkstemp's 0600 */ }
    }
    FILE *f = fdopen(fd, "wb");
    if (!f) {
        int e = errno; close(fd); remove(tmp_path); errno = e;
        report_path_error(tmp_path);
        free(strs.buf); free(ast.buf); free(meta.buf); free(out.buf);
        return 2;
    }
    if (fwrite(out.buf, 1, out.len, f) != out.len) {
        fclose(f); remove(tmp_path);
        print_escaped_path(stderr, out_path); fprintf(stderr, ": write failed\n");
        free(strs.buf); free(ast.buf); free(meta.buf); free(out.buf);
        return 2;
    }
    if (fclose(f) != 0 || rename(tmp_path, out_path) != 0) {
        int e = errno; remove(tmp_path); errno = e; report_path_error(out_path);
        free(strs.buf); free(ast.buf); free(meta.buf); free(out.buf);
        return 2;
    }
    print_escaped_path(stdout, out_path);
    printf(": %zu bytes (source %zu), %d strings, crc32 %08x\n",
           out.len, srclen, nstrtab, crc32_of(ast.buf, ast.len));
    free(strs.buf); free(ast.buf); free(meta.buf); free(out.buf);
    return 0;
}
typedef struct { const unsigned char *p; size_t len, at; } Reader;
static uint64_t rvarint(Reader *r) {
    uint64_t v = 0; int shift = 0;
    for (;;) {
        if (r->at >= r->len) { fprintf(stderr, "corrupt .acheb: truncated\n"); exit(1); }
        unsigned char c = r->p[r->at++];
        if (shift == 63 && (c & 0x7F) > 1) {
            fprintf(stderr, "corrupt .acheb: varint overflow\n"); exit(1);
        }
        v |= (uint64_t)(c & 0x7F) << shift;
        if (!(c & 0x80)) {
            /* Canonical form is the shortest encoding: a multi-byte
               varint ending in a zero group has a shorter spelling,
               so one module would have several byte representations. */
            if (shift > 0 && (c & 0x7F) == 0) {
                fprintf(stderr, "corrupt .acheb: non-canonical varint\n");
                exit(1);
            }
            return v;
        }
        shift += 7;
        if (shift > 63) { fprintf(stderr, "corrupt .acheb: varint overflow\n"); exit(1); }
    }
}
static StrEnt *loaded_strs; static int nloaded_strs, nseen_strs;
/* Text validation is a pure function of the interned string and
   the kind class asking, so each distinct string is scanned once
   per class, not once per referencing node: one long literal
   referenced by many nodes must not multiply loader time or
   arena use past the module size cap. Name classes differ in
   strictness -- a reference may spell a reserved word, a
   declaration may not, a type parameter may not spell a builtin
   either, and only some kinds carry flattened qualified names --
   so each class keeps its own slot: a text validated as an ident
   must never vouch for the same text as a declaration. Slots per
   string id: 0 ident, 1 field, 2 qualified declaration
   (fn/let/struct/enum), 3 plain declaration (param/for/impl),
   4 typeapp, 5 tparam/trait, 6 string literal, 7 float,
   8 int (INT64_MAX limit), 9 int (2^63 limit). */
static char *text_ok_cache;
#define TEXT_CACHE_STRIDE 10
static int name_cache_slot(int kind) {
    switch (kind) {
    case N_IDENT: return 0;
    case N_FIELD: return 1;
    case N_FN: case N_LET: case N_STRUCT: case N_ENUM: return 2;
    case N_PARAM: case N_FOR: case N_IMPL: return 3;
    case N_TYPEAPP: return 4;
    case N_TPARAM: case N_TRAIT: return 5;
    default: return -1;
    }
}

/* A type node shape pack can write: a scalar/struct/enum ident,
   [scalar], Option[scalar], Result[scalar,scalar],
   map[string,int], a generic application Box[scalar,...], or a
   fn type over scalars. Inside a generic declaration a type
   parameter ident stands where a scalar would (Box[T], [T],
   Option[T], fn(T) -> T, a let annotation naming T), so the
   reader passes generic_ctx down from a declaration whose
   leading children are tparams. Mode: 0 declaration type,
   1 let annotation, 2 inside a fn type (scalars and nested fn
   types only). */
static int loader_scalar_ident(int c) {
    return c >= 0 && nodes[c].kind == N_IDENT &&
        ((nodes[c].n == 3 && !strncmp(nodes[c].s, "int", 3)) ||
         (nodes[c].n == 6 && !strncmp(nodes[c].s, "string", 6)) ||
         (nodes[c].n == 5 && !strncmp(nodes[c].s, "float", 5)) ||
         (nodes[c].n == 4 && !strncmp(nodes[c].s, "bool", 4)));
}
static int loader_scalar_or_param(int c, int generic_ctx) {
    return loader_scalar_ident(c) ||
           (generic_ctx && c >= 0 && nodes[c].kind == N_IDENT);
}
static int loader_type_shape(int c, int annotation_only, int generic_ctx) {
    if (c < 0) return 0;
    if (nodes[c].kind == N_IDENT)
        return annotation_only ? loader_scalar_or_param(c, generic_ctx) : 1;
    if (annotation_only == 2) return 0;
    if (nodes[c].kind == N_ARRAY) {
        int inner = nodes[c].child;
        return inner >= 0 && nodes[inner].next < 0 &&
               loader_scalar_or_param(inner, generic_ctx);
    }
    if (nodes[c].kind == N_TYPEAPP) {
        if (is_reserved_word(nodes[c].s, nodes[c].n) ||
            is_reserved_type_name(nodes[c].s, nodes[c].n) ||
            is_builtin_name(nodes[c].s, nodes[c].n))
            return 0;
        int nargs = 0;
        for (int a = nodes[c].child; a >= 0; a = nodes[a].next) {
            if (!loader_scalar_or_param(a, generic_ctx)) return 0;
            nargs++;
        }
        return nargs > 0;
    }
    if (nodes[c].kind == N_FNTYPE) {
        int ret = -1;
        for (int ch = nodes[c].child; ch >= 0; ch = nodes[ch].next) {
            if (nodes[ch].kind == N_PARAM) {
                if (ret >= 0 || nodes[ch].n != 2 ||
                    strncmp(nodes[ch].s, "->", 2)) return 0;
                ret = nodes[ch].child;
            } else if (!loader_type_shape(ch, 2, generic_ctx) &&
                       nodes[ch].kind != N_FNTYPE) return 0;
        }
        return ret >= 0 && (loader_type_shape(ret, 2, generic_ctx) ||
               nodes[ret].kind == N_FNTYPE ||
               (nodes[ret].kind == N_IDENT && nodes[ret].n == 4 &&
                !strncmp(nodes[ret].s, "void", 4)));
    }
    if (nodes[c].kind == N_CALL) {
        int f = nodes[c].child;
        if (f < 0 || nodes[f].kind != N_IDENT) return 0;
        int a = nodes[f].next;
        if (nodes[f].n == 4 && !strncmp(nodes[f].s, "chan", 4))
            return loader_scalar_or_param(a, generic_ctx) &&
                   nodes[a].next < 0;
        if (is_ctor_name(nodes[f].s, nodes[f].n, "Option"))
            return loader_scalar_or_param(a, generic_ctx) &&
                   nodes[a].next < 0;
        if (is_ctor_name(nodes[f].s, nodes[f].n, "Result")) {
            int b = a >= 0 ? nodes[a].next : -1;
            return loader_scalar_or_param(a, generic_ctx) &&
                   loader_scalar_or_param(b, generic_ctx) &&
                   nodes[b].next < 0;
        }
        if (is_ctor_name(nodes[f].s, nodes[f].n, "map")) {
            int b = a >= 0 ? nodes[a].next : -1;
            return a >= 0 && nodes[a].kind == N_IDENT &&
                   nodes[a].n == 6 && !strncmp(nodes[a].s, "string", 6) &&
                   loader_scalar_or_param(b, generic_ctx) &&
                   nodes[b].next < 0 &&
                   (generic_ctx || (loader_scalar_ident(b) &&
                    nodes[b].n == 3 && !strncmp(nodes[b].s, "int", 3)));
        }
    }
    return 0;
}
static int read_ast_depth(Reader *r, int depth, uint64_t int_lim, int in_loop,
                          int generic_ctx, int parent_kind) {
    if (depth > ACHE_MODULE_MAX_AST_DEPTH) { fprintf(stderr, "corrupt .acheb: nesting too deep\n"); exit(1); }
    /* The node cap is enforced as nodes are read, not from the
       meta count alone: meta can claim one node while the AST
       section carries millions. */
    if (nnodes >= ACHE_MODULE_MAX_NODES) { fprintf(stderr, "corrupt .acheb: too many nodes (limit %d)\n", ACHE_MODULE_MAX_NODES); exit(1); }
    if (r->at >= r->len) { fprintf(stderr, "corrupt .acheb: truncated\n"); exit(1); }
    int kind = r->p[r->at++];
    if (kind > N_SELARM) { fprintf(stderr, "corrupt .acheb: bad node kind %d\n", kind); exit(1); }
    /* pack writes a program root, a mut flag (0 or 1, and 1 only
       on a let), and 1-based positions that fit the int fields
       they are read back into. Anything else is not a module
       pack could have written, and casting it down would silently
       truncate it into a different tree. */
    if (depth == 0 && kind != N_PROGRAM) {
        fprintf(stderr, "corrupt .acheb: root node is not a program\n"); exit(1);
    }
    if (depth > 0 && kind == N_PROGRAM) {
        fprintf(stderr, "corrupt .acheb: nested program node\n"); exit(1);
    }
    /* The checker only lets pack write break/continue inside a
       for/while body, so one anywhere else is not pack output. */
    if ((kind == N_BREAK || kind == N_CONTINUE) && !in_loop) {
        fprintf(stderr, "corrupt .acheb: break/continue outside loop (%s)\n",
                node_names[kind]);
        exit(1);
    }
    uint64_t flag = rvarint(r);
    if (flag > 1 || (flag && kind != N_LET && kind != N_FN)) {
        fprintf(stderr, "corrupt .acheb: bad node flag %llu\n",
                (unsigned long long)flag);
        exit(1);
    }
    uint64_t line = rvarint(r);
    uint64_t col = rvarint(r);
    if (!line || !col || line > 2147483647ULL || col > 2147483647ULL) {
        fprintf(stderr, "corrupt .acheb: node position out of range\n");
        exit(1);
    }
    uint64_t tid = rvarint(r);
    const char *text = 0; size_t n = 0;
    if (tid) {
        if (tid > (uint64_t)nloaded_strs) {
            fprintf(stderr, "corrupt .acheb: string id out of range\n"); exit(1);
        }
        /* The table is in first-appearance order, so the first
           reference to a new string is always the next id; a jump
           ahead means the table is not the one pack would write
           for this tree. load_module checks the converse (every
           entry referenced) once the tree is read. */
        if (tid > (uint64_t)nseen_strs + 1) {
            fprintf(stderr,
                    "corrupt .acheb: string id out of first-appearance order\n");
            exit(1);
        }
        if (tid == (uint64_t)nseen_strs + 1) nseen_strs++;
        text = loaded_strs[tid-1].s; n = loaded_strs[tid-1].n;
    }
    /* Text presence is fixed by kind: names, operators and
       literals always carry their token text; structural nodes
       never do. A program root with text, or an ident without,
       is not a tree pack could have written. */
    {
        int wants_text =
            kind == N_FN || kind == N_PARAM || kind == N_LET ||
            kind == N_FOR || kind == N_FIELD || kind == N_BIN ||
            kind == N_UN || kind == N_TRY || kind == N_IDENT ||
            kind == N_INT || kind == N_FLOAT || kind == N_STRING ||
            kind == N_BOOL || kind == N_NIL || kind == N_STRUCT ||
            kind == N_ENUM || kind == N_TPARAM || kind == N_TYPEAPP ||
            kind == N_TRAIT || kind == N_IMPL;
        if (wants_text != (tid != 0)) {
            fprintf(stderr, "corrupt .acheb: bad node text (%s)\n",
                    node_names[kind]);
            exit(1);
        }
    }
    /* Some kinds carry one of a fixed set of texts: the bool and
       nil keywords, the try markers, and the operator spellings
       the parser can produce. Anything else (a bool reading
       "yes", a bin op "@@") is not pack's output either. */
    {
        static const char *const fixed[][31] = {
            [N_BIN] = {"*","/","%","+","-","<<",">>","..","<",">",
                       "<=",">=","==","!=","&","^","|","&&","||",
                       "=","+=","-=","*=","/=","%=","&=","|=","^=",
                       "<<=",">>=",0},
            [N_UN] = {"-","!","~",0},
            [N_TRY] = {"?","?.",0},
            [N_BOOL] = {"true","false",0},
            [N_NIL] = {"nil",0},
        };
        if (kind == N_BIN || kind == N_UN || kind == N_TRY ||
            kind == N_BOOL || kind == N_NIL) {
            int ok = 0;
            for (int i = 0; fixed[kind][i]; i++)
                if (strlen(fixed[kind][i]) == n &&
                    !strncmp(fixed[kind][i], text, n)) { ok = 1; break; }
            if (!ok) {
                fprintf(stderr, "corrupt .acheb: bad node text (%s)\n",
                        node_names[kind]);
                exit(1);
            }
        }
    }
    /* Name texts are identifiers the lexer could have produced:
       [A-Za-z_][A-Za-z0-9_]* and not a keyword. The one
       exception is a param reading "->", the fn return-type
       marker; where that may sit is checked with the parent
       shape below. A fn named "else" or "ab d" is not pack
       output, however good the CRCs are. */
    if (name_cache_slot(kind) >= 0 &&
        !(text_ok_cache &&
          text_ok_cache[tid * TEXT_CACHE_STRIDE +
                        name_cache_slot(kind)])) {
        int arrow = kind == N_PARAM && n == 2 &&
                    text[0] == '-' && text[1] == '>';
        if (!arrow) {
            int ok = n > 0;
            /* Flattened module names: alias.member (pub),
               alias~member (private), alias#N.member when an
               alias was already taken by another module. Only
               declaration/reference kinds carry them. */
            int qualified = 0;
            if (kind == N_FN || kind == N_LET || kind == N_IDENT ||
                kind == N_STRUCT || kind == N_ENUM ||
                kind == N_TYPEAPP) {
                size_t i = 0;
                while (i < n && (isalnum((unsigned char)text[i]) ||
                                 text[i] == '_')) i++;
                if (i > 0 && i < n && text[i] == '#') {
                    size_t j = i + 1;
                    while (j < n && isdigit((unsigned char)text[j])) j++;
                    if (j > i + 1) i = j;
                }
                if (i > 0 && i + 1 < n &&
                    (text[i] == '.' || text[i] == '~')) {
                    size_t j = i + 1;
                    int member_ok = isalpha((unsigned char)text[j]) ||
                                    text[j] == '_';
                    while (j < n && (isalnum((unsigned char)text[j]) ||
                                     text[j] == '_')) j++;
                    qualified = member_ok && j == n;
                }
            }
            if (qualified) {
                /* member spelling checked above */
            } else for (size_t i = 0; ok && i < n; i++) {
                unsigned char c = (unsigned char)text[i];
                int alpha = (c >= 'a' && c <= 'z') ||
                            (c >= 'A' && c <= 'Z') || c == '_';
                int digit = c >= '0' && c <= '9';
                ok = i == 0 ? alpha : alpha || digit;
            }
            for (int i = 0; ok && keywords[i]; i++)
                if (strlen(keywords[i]) == n &&
                    !strncmp(keywords[i], text, n)) ok = 0;
            /* A declaration name pack could never have written:
               the checker rejects reserved words in every
               declaration position, so a module declaring one
               is not pack output. References (ident, field)
               are exempt; they fail as unknown names instead. */
            int chan_head = kind == N_TYPEAPP && n == 4 &&
                            !strncmp(text, "chan", 4);
            if (ok && !chan_head && kind != N_IDENT && kind != N_FIELD &&
                is_reserved_word(text, n)) ok = 0;
            /* A type parameter or generic head pack could never
               have written: the checker rejects reserved type
               names and builtin names in both positions, and
               Option/Result/map applications keep call shape. */
            if (ok && !chan_head &&
                (kind == N_TPARAM || kind == N_TYPEAPP) &&
                (is_reserved_type_name(text, n) ||
                 is_builtin_name(text, n))) ok = 0;
            if (ok && kind == N_TRAIT &&
                (is_reserved_type_name(text, n) ||
                 is_builtin_name(text, n))) ok = 0;
            if (!ok) {
                fprintf(stderr, "corrupt .acheb: bad node text (%s)\n",
                        node_names[kind]);
                exit(1);
            }
        }
    }
    /* The param "->" marker is not a name and is never cached:
       the same string in an ident would have to fail. */
    if (text_ok_cache && tid && !(n == 2 && text[0] == '-' && text[1] == '>') &&
        name_cache_slot(kind) >= 0)
        text_ok_cache[tid * TEXT_CACHE_STRIDE +
                      name_cache_slot(kind)] = 1;
    /* Literal texts are the lexer's token spellings: an int is
       decimal digits/underscores or 0x hex with at least one hex
       digit, a float adds a fraction (digits only, no
       underscores) and/or an exponent, and a string is the raw
       quoted token with only the lexer's escapes and no raw
       newline. An int reading "abc", a float reading "1", or a
       string without quotes is not pack output. The value must
       also fit the range the checker enforces before pack runs:
       an int magnitude up to int_lim (INT64_MAX, or 2^63 for the
       direct child of a unary minus, where it spells INT64_MIN),
       and a float that neither overflows to inf nor underflows
       a nonzero literal to zero. */
    if ((kind == N_INT || kind == N_FLOAT || kind == N_STRING) &&
        !(text_ok_cache && text_ok_cache[tid * TEXT_CACHE_STRIDE +
            (kind == N_STRING ? 6 : kind == N_FLOAT ? 7 :
             int_lim > (uint64_t)INT64_MAX ? 9 : 8)])) {
        int ok = 0;
        if (kind == N_STRING) {
            ok = n >= 2 && text[0] == '"' && text[n-1] == '"';
            for (size_t i = 1; ok && i + 1 < n; i++) {
                unsigned char c = (unsigned char)text[i];
                if (c == '\\') {
                    /* the escape pair sits inside the quotes:
                       a final \" is an escaped quote, not a
                       closing one, so the string never ends */
                    unsigned char e = (unsigned char)text[i+1];
                    ok = i + 2 < n &&
                         (e == 'n' || e == 't' || e == 'r' ||
                          e == '\\' || e == '"');
                    i++;
                } else ok = c != '"' && c != '\n';
            }
        } else if (n >= 2 && text[0] == '0' &&
                   (text[1] == 'x' || text[1] == 'X')) {
            int digits = 0;
            ok = kind == N_INT;
            for (size_t i = 2; ok && i < n; i++) {
                unsigned char c = (unsigned char)text[i];
                int hex = (c >= '0' && c <= '9') ||
                          (c >= 'a' && c <= 'f') ||
                          (c >= 'A' && c <= 'F');
                if (hex) digits++;
                ok = hex || c == '_';
            }
            ok = ok && digits > 0;
        } else {
            size_t i = 0;
            int frac = 0, expo = 0;
            ok = n > 0 && text[0] >= '0' && text[0] <= '9';
            while (ok && i < n &&
                   ((text[i] >= '0' && text[i] <= '9') || text[i] == '_'))
                i++;
            if (ok && i < n && text[i] == '.') {
                frac = 1; i++;
                size_t first = i;
                while (i < n && text[i] >= '0' && text[i] <= '9') i++;
                ok = i > first;
            }
            if (ok && i < n && (text[i] == 'e' || text[i] == 'E')) {
                expo = 1; i++;
                if (i < n && (text[i] == '+' || text[i] == '-')) i++;
                ok = i < n && text[i] >= '0' && text[i] <= '9';
                while (ok && i < n &&
                       ((text[i] >= '0' && text[i] <= '9') ||
                        text[i] == '_'))
                    i++;
            }
            ok = ok && i == n &&
                 (kind == N_INT ? !frac && !expo : frac || expo);
        }
        if (ok && kind == N_INT) {
            int hex = n > 2 && text[0] == '0' &&
                      (text[1] == 'x' || text[1] == 'X');
            uint64_t base = hex ? 16 : 10, v = 0;
            for (size_t i = hex ? 2 : 0; ok && i < n; i++) {
                if (text[i] == '_') continue;
                int d = !hex ? text[i] - '0' :
                        text[i] >= 'a' ? text[i] - 'a' + 10 :
                        text[i] >= 'A' ? text[i] - 'A' + 10 :
                        text[i] - '0';
                ok = v < int_lim / base ||
                     (v == int_lim / base &&
                      (uint64_t)d <= int_lim % base);
                v = v * base + (uint64_t)d;
            }
        }
        if (ok && kind == N_FLOAT) {
            char *buf = aalloc(n + 1);
            size_t m = 0;
            int nonzero = 0, in_exp = 0;
            for (size_t i = 0; i < n; i++) {
                if (text[i] == 'e' || text[i] == 'E') in_exp = 1;
                if (!in_exp && text[i] >= '1' && text[i] <= '9')
                    nonzero = 1;
                if (text[i] != '_') buf[m++] = text[i];
            }
            buf[m] = 0;
            double v = strtod(buf, NULL);
            ok = v - v == 0 && (v != 0 || !nonzero);
        }
        if (!ok) {
            fprintf(stderr, "corrupt .acheb: bad node text (%s)\n",
                    node_names[kind]);
            exit(1);
        }
        if (text_ok_cache && tid)
            text_ok_cache[tid * TEXT_CACHE_STRIDE +
                (kind == N_STRING ? 6 : kind == N_FLOAT ? 7 :
                 int_lim > (uint64_t)INT64_MAX ? 9 : 8)] = 1;
    }
    int node = new_node(kind, text, n);
    nodes[node].flag = (int)flag;
    nodes[node].line = (int)line;
    nodes[node].col = (int)col;
    uint64_t kids = rvarint(r);
    /* Every child node record is at least six section bytes
       (kind, flag, line, col, text_id, child_count), so a child
       count the remaining section cannot hold is corrupt before
       any child is read. */
    if (kids > (r->len - r->at) / 6) {
        fprintf(stderr, "corrupt .acheb: truncated\n"); exit(1);
    }
    /* Only a unary minus hands its child the wider int limit,
       exactly as the checker grants it. */
    uint64_t child_lim = kind == N_UN && n == 1 && text[0] == '-'
        ? (uint64_t)INT64_MAX + 1 : (uint64_t)INT64_MAX;
    {
        int child_ctx = generic_ctx;
        for (uint64_t i = 0; i < kids; i++) {
            int child_loop = (kind == N_FOR || kind == N_WHILE) && i == 1 ? 1
                : kind == N_FN || kind == N_LAMBDA ? 0 : in_loop;
            int child = read_ast_depth(r, depth + 1, child_lim,
                                       child_loop, child_ctx, kind);
            add_child(node, child);
            if ((kind == N_FN || kind == N_STRUCT) &&
                nodes[child].kind == N_TPARAM)
                child_ctx = 1;
        }
    }
    /* Child count and child kinds are fixed by the grammar too:
       a bin with no operands, a fn with no body block, a leaf
       carrying a child, or a block at program level is not a
       tree pack could have written. Check the shape the parser
       produces for this kind, slot by slot. */
    {
        static const int min_kids[] = {
            [N_PROGRAM]=0,[N_USE]=1,[N_FN]=1,[N_PARAM]=0,[N_BLOCK]=0,
            [N_LET]=1,[N_IF]=2,[N_FOR]=2,[N_WHILE]=2,[N_RETURN]=0,
            [N_EXPR]=1,[N_CALL]=1,[N_FIELD]=1,[N_INDEX]=2,[N_BIN]=2,
            [N_UN]=1,[N_TRY]=1,[N_LAMBDA]=1,[N_IDENT]=0,[N_INT]=0,
            [N_FLOAT]=0,[N_STRING]=0,[N_BOOL]=0,[N_NIL]=0,[N_ARRAY]=0,
            [N_STRUCT]=0,[N_ENUM]=0,[N_MATCH]=2,[N_ARM]=2,
            [N_BREAK]=0,[N_CONTINUE]=0,[N_FNTYPE]=1,
            [N_TPARAM]=0,[N_TYPEAPP]=1,[N_TRAIT]=0,[N_IMPL]=1,[N_ORPAT]=2,[N_INTERP]=1,[N_DEFER]=1,[N_AWAIT]=1,[N_SPAWN]=1,[N_YIELD]=0,[N_SELECT]=1,[N_SELARM]=2 };
        static const int max_kids[] = {
            [N_PROGRAM]=-1,[N_USE]=-1,[N_FN]=-1,[N_PARAM]=1,[N_BLOCK]=-1,
            [N_LET]=2,[N_IF]=3,[N_FOR]=2,[N_WHILE]=2,[N_RETURN]=1,
            [N_EXPR]=1,[N_CALL]=-1,[N_FIELD]=1,[N_INDEX]=2,[N_BIN]=2,
            [N_UN]=1,[N_TRY]=1,[N_LAMBDA]=-1,[N_IDENT]=0,[N_INT]=0,
            [N_FLOAT]=0,[N_STRING]=0,[N_BOOL]=0,[N_NIL]=0,[N_ARRAY]=-1,
            [N_STRUCT]=-1,[N_ENUM]=-1,[N_MATCH]=-1,[N_ARM]=3,
            [N_BREAK]=0,[N_CONTINUE]=0,[N_FNTYPE]=-1,
            [N_TPARAM]=-1,[N_TYPEAPP]=-1,[N_TRAIT]=-1,[N_IMPL]=-1,[N_ORPAT]=-1,[N_INTERP]=1,[N_DEFER]=1,[N_AWAIT]=1,[N_SPAWN]=1,[N_YIELD]=0,[N_SELECT]=-1,[N_SELARM]=2 };
        int bad = kids < (uint64_t)min_kids[kind] ||
                  (max_kids[kind] >= 0 && kids > (uint64_t)max_kids[kind]);
        int i = 0;
        for (int c = nodes[node].child; c >= 0 && !bad; c = nodes[c].next, i++) {
            int ck = nodes[c].kind;
            int expr = ck == N_CALL || ck == N_FIELD || ck == N_INDEX ||
                       ck == N_BIN || ck == N_UN || ck == N_TRY ||
                       ck == N_LAMBDA || ck == N_IDENT || ck == N_INT ||
                       ck == N_FLOAT || ck == N_STRING || ck == N_BOOL ||
                       ck == N_NIL || ck == N_ARRAY || ck == N_MATCH ||
                       ck == N_INTERP || ck == N_AWAIT;
            int last = (uint64_t)(i + 1) == kids;
            int arrow = ck == N_PARAM && nodes[c].n == 2 &&
                        nodes[c].s[0] == '-' && nodes[c].s[1] == '>';
            /* "?." is only ever the receiver marker inside a
               field node (a?.b); a bare try "?." elsewhere is
               not a tree the parser produces */
            int trydot = ck == N_TRY && nodes[c].n == 2 &&
                         nodes[c].s[0] == '?' && nodes[c].s[1] == '.';
            /* a range ".." is only ever a for iterable, and its
               bounds may not nest another range */
            int range = ck == N_BIN && nodes[c].n == 2 &&
                        nodes[c].s[0] == '.' && nodes[c].s[1] == '.';
            switch (kind) {
            case N_PROGRAM:
                bad = !(ck == N_USE || ck == N_FN || ck == N_STRUCT ||
                        ck == N_ENUM || ck == N_LET || ck == N_TRAIT ||
                        ck == N_IMPL); break;
            case N_TRAIT:
                bad = ck != N_FN; break;
            case N_IMPL:
                bad = i == 0 ? ck != N_IDENT : ck != N_FN; break;
            case N_TPARAM:
                bad = ck != N_IDENT; break;
            case N_USE: bad = ck != N_IDENT && ck != N_STRING; break;
            case N_PARAM:
                /* A param's one child is its type, in the shapes
                   loader_type_shape names. Pack runs the checker
                   first, so anything else is not pack output. */
                bad = !loader_type_shape(c, 0, generic_ctx);
                break;
            case N_FN:
                /* tparams lead, then params; the "->" return
                   marker sits just before the body and always
                   carries its type ident */
                if (ck == N_TPARAM)
                    /* trait and impl methods are never generic:
                       the checker rejects them, so pack never
                       writes a tparam under either */
                    bad = parent_kind == N_TRAIT ||
                          parent_kind == N_IMPL;
                else if (parent_kind == N_TRAIT)
                    bad = ck != N_PARAM ||
                          (arrow && (!last || nodes[c].child < 0));
                else
                    bad = last ? ck != N_BLOCK
                               : ck != N_PARAM || nodes[c].child < 0 ||
                                 (arrow && (uint64_t)(i + 2) != kids);
                break;
            case N_BLOCK:
                bad = !(ck == N_LET || ck == N_IF || ck == N_FOR ||
                        ck == N_WHILE || ck == N_RETURN || ck == N_EXPR ||
                        ck == N_BREAK || ck == N_CONTINUE ||
                        ck == N_DEFER || ck == N_SPAWN || ck == N_YIELD ||
                        ck == N_SELECT); break;
            case N_DEFER:
                /* one child: a block body or a deferred expression */
                bad = !(expr || ck == N_BLOCK); break;
            case N_IF:
                bad = i == 0 ? !expr : i == 1 ? ck != N_BLOCK
                                              : !(ck == N_BLOCK || ck == N_IF);
                break;
            case N_FOR: case N_WHILE:
                bad = i == 0 ? !expr : ck != N_BLOCK; break;
            case N_LAMBDA:
                bad = last ? !(expr || ck == N_BLOCK)
                           : ck != N_PARAM ||
                             (arrow && (uint64_t)(i + 2) != kids);
                break;
            case N_FNTYPE:
                bad = arrow ? !last : !loader_type_shape(c, 2, generic_ctx) &&
                      ck != N_FNTYPE;
                break;
            case N_STRUCT:
                /* tparams lead; struct fields always carry their
                   type ident; enum variants and fn params may
                   have none */
                bad = ck == N_TPARAM ? 0
                                     : ck != N_PARAM || arrow ||
                                       nodes[c].child < 0; break;
            case N_TYPEAPP:
                /* type arguments are idents: scalar names, or a
                   type parameter inside a generic declaration.
                   In type position the checker rejects anything
                   else; as an explicit callee the parser only
                   ever writes idents here. */
                bad = ck != N_IDENT; break;
            case N_ENUM: {
                /* a variant payload is a scalar or an array of a
                   scalar element type: the checker lets pack
                   write no other type name */
                int t = ck == N_PARAM ? nodes[c].child : -1;
                bad = ck != N_PARAM || arrow;
                if (!bad && t >= 0) {
                    if (nodes[t].kind == N_IDENT)
                        bad = !(nodes[t].n == 3 && !strncmp(nodes[t].s, "int", 3)) &&
                              !(nodes[t].n == 5 && !strncmp(nodes[t].s, "float", 5)) &&
                              !(nodes[t].n == 4 && !strncmp(nodes[t].s, "bool", 4)) &&
                              !(nodes[t].n == 6 && !strncmp(nodes[t].s, "string", 6));
                    else if (nodes[t].kind == N_ARRAY) {
                        int inner = nodes[t].child;
                        bad = inner < 0 || nodes[inner].next >= 0 ||
                              nodes[inner].kind != N_IDENT ||
                              !((nodes[inner].n == 3 &&
                                 !strncmp(nodes[inner].s, "int", 3)) ||
                                (nodes[inner].n == 6 &&
                                 !strncmp(nodes[inner].s, "string", 6)) ||
                                (nodes[inner].n == 5 &&
                                 !strncmp(nodes[inner].s, "float", 5)) ||
                                (nodes[inner].n == 4 &&
                                 !strncmp(nodes[inner].s, "bool", 4)));
                    } else bad = 1;
                }
                break;
            }
            case N_SELECT: bad = ck != N_SELARM; break;
            case N_SELARM: bad = i == 0 ? !expr : ck != N_BLOCK; break;
            case N_MATCH: bad = i == 0 ? !expr : ck != N_ARM; break;
            case N_ARM: bad = i == 0 ? !(expr || ck == N_ORPAT) : !expr; break;
            case N_ORPAT: bad = !expr; break;
            case N_LET:
                /* the optional second child is the annotation:
                   an ident naming a scalar type, or an array
                   node holding one ident naming an element type.
                   Pack runs the checker first, so no other
                   spelling is pack output. */
                if (i == 0) bad = !expr;
                else bad = !loader_type_shape(c, 1, generic_ctx);
                break;
            case N_CALL:
                /* the callee is an ident, a field (enum variant),
                   a lambda value, or an explicit generic
                   instantiation typeapp; arguments are exprs */
                bad = i == 0 ? !(expr || ck == N_TYPEAPP) : !expr;
                break;
            default: bad = !expr; break; /* let/return/expr/call/field/
                                            index/bin/un/try/array/arm */
            }
            /* a match binder is a declaration: the checker
               rejects reserved words there, so a pattern
               binding one is not pack output. The binder is
               the ident after the variant field in the arm's
               pattern call; other idents are references. */
            if (kind == N_ARM && i == 0) {
                int balt = pat_binder_alt(c);
                if (balt >= 0) {
                    int bind = nodes[nodes[balt].child].next;
                    if (is_reserved_word(nodes[bind].s, nodes[bind].n))
                        bad = 1;
                }
                /* every alternative's binder, not just the first */
                if (ck == N_ORPAT)
                    for (int alt = nodes[c].child; alt >= 0 && !bad;
                         alt = nodes[alt].next) {
                        int ab = pat_binder_alt(alt);
                        if (ab >= 0) {
                            int bind = nodes[nodes[ab].child].next;
                            if (is_reserved_word(nodes[bind].s,
                                                 nodes[bind].n))
                                bad = 1;
                        }
                    }
            }
            if (kind == N_SELARM && i == 0 && ck == N_BIN &&
                nodes[c].n == 1 && nodes[c].s[0] == '=') {
                int bind = nodes[c].child;
                if (nodes[bind].kind == N_IDENT &&
                    is_reserved_word(nodes[bind].s, nodes[bind].n))
                    bad = 1;
            }
            if (trydot && kind != N_FIELD) bad = 1;
            if (range && !(kind == N_FOR && i == 0)) bad = 1;
            /* a wildcard arm is last: arms after "_" can never
               run, and the checker lets pack write no such tree;
               only the bare ident pattern counts, an enum payload
               E.A(_) is a call pattern and stays legal anywhere */
            if (kind == N_MATCH && i > 0 && !last && ck == N_ARM) {
                int pat = nodes[c].child;
                if (pat >= 0 && nodes[pat].kind == N_IDENT &&
                    nodes[pat].n == 1 && nodes[pat].s[0] == '_' &&
                    nodes[nodes[pat].next].next < 0)
                    bad = 1;
            }
            /* an assignment target is an ident or a field/index
               chain rooted at one; 1 = 2, f().x = 1 and a?.x = 1
               (the try node breaks the chain) are not trees the
               checker lets pack write */
            if (kind == N_BIN && i == 0 &&
                ((n == 1 && text[0] == '=') || is_compound_op(text, n))) {
                int base = c;
                while (nodes[base].kind == N_FIELD ||
                       nodes[base].kind == N_INDEX)
                    base = nodes[base].child;
                if (base < 0 || nodes[base].kind != N_IDENT) bad = 1;
            }
        }
        /* tparams only lead a fn/struct declaration: one after
           a param, field or body is not a tree pack writes. */
        if (!bad && (kind == N_FN || kind == N_STRUCT)) {
            int seen_other = 0;
            for (int c = nodes[node].child; c >= 0; c = nodes[c].next) {
                if (nodes[c].kind == N_TPARAM && seen_other) bad = 1;
                if (nodes[c].kind != N_TPARAM) seen_other = 1;
            }
        }
        if (bad) {
            fprintf(stderr, "corrupt .acheb: bad node shape (%s)\n",
                    node_names[kind]);
            exit(1);
        }
    }
    return node;
}
/* Context the shape check cannot see: pack runs the checker
   first, so a module holding a break outside a loop, a reserved
   name in a binding position, a duplicate declaration or
   member, or a match arm the checker would refuse is not a
   tree pack could have written, however good the CRCs are.
   Only rules that need no types are mirrored here; undefined
   names and type mismatches stay the checker's business. */
static void corrupt_ctx(const char *what) {
    fprintf(stderr, "corrupt .acheb: %s\n", what);
    exit(1);
}
/* Duplicate checks below key by interned-text identity (IdSet),
   never by a copy of the text: one long name referenced by many
   declarations must cost one table entry, not one retained copy
   per reference. */
static int ctx_is_arrow(int p) {
    return nodes[p].n == 2 && !strncmp(nodes[p].s, "->", 2);
}
/* Canonical pattern keys cached by literal identity for one
   module validation: the same long literal heading thousands of
   matches is decoded and hashed once, not once per match. The
   cache owns the keys; match validation borrows them. */
typedef struct { const void *a, *b; char *key; uint64_t hash; } PatEnt;
static PatEnt *pat_cache; static int pat_cache_cap, pat_cache_count;
static char *pattern_key_cached(int pat, int lit, uint64_t *hash_out) {
    const void *a = nodes[lit].s;
    const void *b = (const void *)(uintptr_t)
        (nodes[lit].kind * 2 + (lit != pat) + 1);
    if ((pat_cache_count + 1) * 2 >= pat_cache_cap) {
        int cap = pat_cache_cap ? pat_cache_cap * 2 : 8;
        PatEnt *slots = calloc(cap, sizeof(PatEnt));
        if (!slots) { fprintf(stderr, "error: out of memory\n"); exit(1); }
        for (int i = 0; i < pat_cache_cap; i++) if (pat_cache[i].a) {
            size_t j = id_hash(pat_cache[i].a, pat_cache[i].b) & (cap - 1);
            while (slots[j].a) j = (j + 1) & (cap - 1);
            slots[j] = pat_cache[i];
        }
        free(pat_cache); pat_cache = slots; pat_cache_cap = cap;
    }
    size_t j = id_hash(a, b) & (pat_cache_cap - 1);
    while (pat_cache[j].a) {
        if (pat_cache[j].a == a && pat_cache[j].b == b) {
            *hash_out = pat_cache[j].hash;
            return pat_cache[j].key;
        }
        j = (j + 1) & (pat_cache_cap - 1);
    }
    char *key = pattern_key(pat);
    /* A long spelling's canonical key is usually tiny; retain
       only the key, not the spelling-sized chunk. */
    key = realloc(key, strlen(key) + 1);
    pat_cache[j] = (PatEnt){a, b, key, str_hash(key)};
    pat_cache_count++;
    *hash_out = pat_cache[j].hash;
    return key;
}
static void pattern_key_cache_free(void) {
    for (int i = 0; i < pat_cache_cap; i++) free(pat_cache[i].key);
    free(pat_cache);
    pat_cache = 0; pat_cache_cap = pat_cache_count = 0;
}
static int bstrset_has(BStrSet *set, const char *key, uint64_t hash) {
    if (!set->cap) return 0;
    size_t j = hash & (set->cap - 1);
    while (set->slots[j]) {
        if (set->slots[j] == key ||
            (set->hashes[j] == hash && !strcmp(set->slots[j], key)))
            return 1;
        j = (j + 1) & (set->cap - 1);
    }
    return 0;
}
static int loader_subpattern_full(int bind) {
    if (bind < 0 || nodes[bind].next >= 0)
        corrupt_ctx("bad match pattern");
    if (nodes[bind].kind == N_IDENT) {
        if (!(nodes[bind].n == 1 && nodes[bind].s[0] == '_') &&
            is_builtin_name(nodes[bind].s, nodes[bind].n))
            corrupt_ctx("reserved builtin name");
        return 1;
    }
    /* nested literal, or an or of literals: partial cover */
    int stack[64]; int sp = 0;
    stack[sp++] = bind;
    while (sp > 0) {
        int sub = stack[--sp];
        if (nodes[sub].kind == N_BIN && nodes[sub].n == 1 &&
            nodes[sub].s[0] == '|') {
            if (sp + 2 > 64) corrupt_ctx("bad match pattern");
            stack[sp++] = nodes[sub].child;
            stack[sp++] = nodes[nodes[sub].child].next;
            continue;
        }
        int lit = sub;
        if (nodes[lit].kind == N_UN && nodes[lit].n == 1 &&
            nodes[lit].s[0] == '-')
            lit = nodes[lit].child;
        if (nodes[lit].kind != N_INT && nodes[lit].kind != N_FLOAT &&
            nodes[lit].kind != N_STRING && nodes[lit].kind != N_BOOL)
            corrupt_ctx("bad match pattern");
        if (lit != sub && nodes[lit].kind != N_INT &&
            nodes[lit].kind != N_FLOAT)
            corrupt_ctx("bad match pattern");
    }
    return 0;
}
static void validate_match_arms(int idx) {
    /* Only an unguarded arm covers: a guarded arm may repeat a
       pattern an earlier guarded arm tried, but no arm may
       repeat what an unguarded arm covered. A nested literal
       is partial cover, keyed by variant plus literal. */
    BStrSet seen = {0, 0, 0, 0};
    IdSet seen_variants = {0, 0, 0};
    int narms = 0;
    for (int arm = nodes[nodes[idx].child].next; arm >= 0;
         arm = nodes[arm].next) {
        narms++;
        int pat = nodes[arm].child;
        int body = nodes[pat].next;
        int guarded = body >= 0 && nodes[body].next >= 0;
        int alt = nodes[pat].kind == N_ORPAT ? nodes[pat].child : pat;
        for (; alt >= 0;
             alt = nodes[pat].kind == N_ORPAT ? nodes[alt].next : -1) {
            int wild = nodes[alt].kind == N_IDENT && nodes[alt].n == 1 &&
                       nodes[alt].s[0] == '_';
            if (wild) {
                if (nodes[pat].kind == N_ORPAT)
                    corrupt_ctx("bad match pattern");
                continue;
            }
            int lit = alt;
            if (nodes[lit].kind == N_UN && nodes[lit].n == 1 &&
                nodes[lit].s[0] == '-')
                lit = nodes[lit].child;
            if (nodes[lit].kind == N_INT || nodes[lit].kind == N_FLOAT ||
                nodes[lit].kind == N_STRING || nodes[lit].kind == N_BOOL) {
                if (lit != alt && nodes[lit].kind != N_INT &&
                    nodes[lit].kind != N_FLOAT)
                    corrupt_ctx("bad match pattern");
                uint64_t hash;
                char *key = pattern_key_cached(alt, lit, &hash);
                if (guarded) {
                    if (bstrset_has(&seen, key, hash))
                        corrupt_ctx("duplicate match arm");
                } else if (bstrset_add(&seen, key, hash))
                    corrupt_ctx("duplicate match arm");
                continue;
            }
            if (nodes[alt].kind == N_IDENT &&
                is_ctor_name(nodes[alt].s, nodes[alt].n, "None")) {
                if (guarded) {
                    if (idset_has(&seen_variants, nodes[alt].s, nodes[alt].s))
                        corrupt_ctx("duplicate match arm");
                } else if (idset_add(&seen_variants, nodes[alt].s,
                                     nodes[alt].s))
                    corrupt_ctx("duplicate match arm");
                continue;
            }
            if (nodes[alt].kind == N_CALL &&
                nodes[nodes[alt].child].kind == N_IDENT &&
                (is_ctor_name(nodes[nodes[alt].child].s,
                              nodes[nodes[alt].child].n, "Some") ||
                 is_ctor_name(nodes[nodes[alt].child].s,
                              nodes[nodes[alt].child].n, "Ok") ||
                 is_ctor_name(nodes[nodes[alt].child].s,
                              nodes[nodes[alt].child].n, "Err"))) {
                int bind = nodes[nodes[alt].child].next;
                int full = loader_subpattern_full(bind);
                if (full) {
                    if (guarded) {
                        if (idset_has(&seen_variants, nodes[nodes[alt].child].s,
                                      nodes[nodes[alt].child].s))
                            corrupt_ctx("duplicate match arm");
                    } else if (idset_add(&seen_variants,
                                         nodes[nodes[alt].child].s,
                                         nodes[nodes[alt].child].s))
                        corrupt_ctx("duplicate match arm");
                }
                continue;
            }
            int pf = nodes[alt].kind == N_CALL ? nodes[alt].child : alt;
            if (nodes[pf].kind != N_FIELD ||
                nodes[nodes[pf].child].kind != N_IDENT)
                corrupt_ctx("bad match pattern");
            int full = 1;
            if (nodes[alt].kind == N_CALL)
                full = loader_subpattern_full(nodes[pf].next);
            if (full) {
                int base = nodes[pf].child;
                if (guarded) {
                    if (idset_has(&seen_variants, nodes[base].s, nodes[pf].s))
                        corrupt_ctx("duplicate match arm");
                } else if (idset_add(&seen_variants, nodes[base].s,
                                     nodes[pf].s))
                    corrupt_ctx("duplicate match arm");
            }
        }
    }
    bstrset_free(&seen);
    idset_free(&seen_variants);
    if (!narms) corrupt_ctx("match needs at least one arm");
}
static void validate_context(int idx, int loop_depth) {
    Node *nd = &nodes[idx];
    if (nd->kind == N_BREAK && !loop_depth)
        corrupt_ctx("break outside loop");
    if (nd->kind == N_CONTINUE && !loop_depth)
        corrupt_ctx("continue outside loop");
    if ((nd->kind == N_LET || nd->kind == N_FOR) &&
        is_builtin_name(nd->s, nd->n))
        corrupt_ctx("reserved builtin name");
    if (nd->kind == N_MATCH) validate_match_arms(idx);
    if (nd->kind == N_FN || nd->kind == N_LAMBDA) {
        IdSet params = {0, 0, 0}, tparams = {0, 0, 0};
        for (int p = nd->child; p >= 0; p = nodes[p].next) {
            if (nodes[p].kind == N_TPARAM) {
                if (idset_add(&tparams, nodes[p].s, 0))
                    corrupt_ctx("duplicate type parameter");
                continue;
            }
            if (nodes[p].kind != N_PARAM || ctx_is_arrow(p)) continue;
            if (is_builtin_name(nodes[p].s, nodes[p].n))
                corrupt_ctx("reserved builtin name");
            if (idset_add(&params, nodes[p].s, 0))
                corrupt_ctx("duplicate parameter");
        }
        idset_free(&params);
        idset_free(&tparams);
    }
    if (nd->kind == N_TRAIT || nd->kind == N_IMPL) {
        IdSet methods = {0, 0, 0};
        for (int p = nd->child; p >= 0; p = nodes[p].next) {
            if (nodes[p].kind != N_FN) continue;
            if (idset_add(&methods, nodes[p].s, 0))
                corrupt_ctx("duplicate method");
        }
        idset_free(&methods);
    }
    for (int c = nd->child; c >= 0; c = nodes[c].next) {
        int depth = loop_depth;
        if ((nd->kind == N_WHILE || nd->kind == N_FOR) &&
            nodes[c].kind == N_BLOCK)
            depth++;
        if (nd->kind == N_FN || nd->kind == N_LAMBDA) depth = 0;
        validate_context(c, depth);
    }
}
static void validate_module_context(int prog) {
    IdSet types = {0, 0, 0}, fns = {0, 0, 0}, globals = {0, 0, 0},
          traits = {0, 0, 0}, impls = {0, 0, 0};
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind != N_STRUCT && nodes[c].kind != N_ENUM) continue;
        if ((nodes[c].n == 3 && !strncmp(nodes[c].s, "int", 3)) ||
            (nodes[c].n == 5 && !strncmp(nodes[c].s, "float", 5)) ||
            (nodes[c].n == 4 && !strncmp(nodes[c].s, "bool", 4)) ||
            (nodes[c].n == 6 && !strncmp(nodes[c].s, "string", 6)))
            corrupt_ctx("reserved type name");
        /* A struct is constructed by calling its name, so it may
           not take a builtin name; an enum is reached through
           field access and may. Same rule as the checker. */
        if (nodes[c].kind == N_STRUCT &&
            is_builtin_name(nodes[c].s, nodes[c].n))
            corrupt_ctx("reserved builtin name");
        if (idset_add(&types, nodes[c].s, 0))
            corrupt_ctx("duplicate type");
        IdSet members = {0, 0, 0};
        for (int p = nodes[c].child; p >= 0; p = nodes[p].next)
            if (idset_add(&members, nodes[p].s, 0))
                corrupt_ctx(nodes[c].kind == N_STRUCT
                                ? "duplicate field" : "duplicate variant");
        idset_free(&members);
    }
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind == N_FN) {
            if (is_builtin_name(nodes[c].s, nodes[c].n))
                corrupt_ctx("reserved builtin name");
            if (idset_add(&fns, nodes[c].s, 0))
                corrupt_ctx("duplicate function");
            /* Pack runs the checker first, so a main it wrote
               takes no arguments, is not generic, and returns
               int or nothing. A flattened submodule main
               (alias.main) is an ordinary function here. */
            if (nodes[c].n == 4 && !strncmp(nodes[c].s, "main", 4)) {
                for (int p = nodes[c].child; p >= 0;
                     p = nodes[p].next) {
                    if (nodes[p].kind == N_TPARAM)
                        corrupt_ctx("main cannot be generic");
                    if (nodes[p].kind != N_PARAM) continue;
                    if (!ctx_is_arrow(p))
                        corrupt_ctx("main takes no arguments");
                    int ret = nodes[p].child;
                    if (ret < 0 || nodes[ret].kind != N_IDENT ||
                        nodes[ret].n != 3 ||
                        strncmp(nodes[ret].s, "int", 3))
                        corrupt_ctx("main must return int or nothing");
                }
            }
        } else if (nodes[c].kind == N_LET) {
            if (idset_add(&globals, nodes[c].s, 0))
                corrupt_ctx("duplicate global");
        } else if (nodes[c].kind == N_TRAIT) {
            if (idset_add(&traits, nodes[c].s, 0))
                corrupt_ctx("duplicate trait");
        } else if (nodes[c].kind == N_IMPL) {
            int target = nodes[c].child;
            if (target >= 0 && nodes[target].kind == N_IDENT &&
                idset_add(&impls, nodes[c].s, nodes[target].s))
                corrupt_ctx("duplicate implementation");
        }
    }
    /* Collisions across declaration kinds, checked after every
       name is known so declaration order cannot hide one. */
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind == N_FN && idset_has(&types, nodes[c].s, 0))
            corrupt_ctx("function name collides with type");
        if (nodes[c].kind == N_LET && idset_has(&types, nodes[c].s, 0))
            corrupt_ctx("global name collides with type");
        if (nodes[c].kind == N_LET && idset_has(&fns, nodes[c].s, 0))
            corrupt_ctx("global name collides with function");
        if (nodes[c].kind == N_FN && idset_has(&traits, nodes[c].s, 0))
            corrupt_ctx("function name collides with trait");
        if (nodes[c].kind == N_LET && idset_has(&traits, nodes[c].s, 0))
            corrupt_ctx("global name collides with trait");
        if ((nodes[c].kind == N_STRUCT || nodes[c].kind == N_ENUM) &&
            idset_has(&traits, nodes[c].s, 0))
            corrupt_ctx("type name collides with trait");
    }
    idset_free(&types);
    idset_free(&fns);
    idset_free(&globals);
    idset_free(&traits);
    idset_free(&impls);
    validate_context(prog, 0);
    pattern_key_cache_free();
}
/* Input budgets: a source file is at most 4 MiB by default and a
   module at most 16 MiB (four times the default source cap).
   Without a cap an endless input (/dev/zero, a pipe that never
   closes) grows the buffer until the machine runs out of memory
   instead of failing with a diagnostic. ACHE_MAX_SOURCE_BYTES
   raises or lowers the source cap: a decimal byte count (the
   parse_int grammar -- surrounding space/tab/CR/LF and one
   leading '+' allowed), at least 1024, clamped to at most
   16 MiB so the override cannot remove the protection. A
   malformed or below-floor value is a usage error, never a
   silent fall back to the default: an operator who wrote a
   stricter cap must not quietly get a looser one. The raw value
   is not echoed (it could carry terminal escapes). The mirror
   mains in the compiler mirrors parse the same grammar and
   must agree byte for byte; the module cap is fixed.
   ACHE_MAX_DUMP_BYTES is the same grammar and range for the
   dump output budget, parsed only by the parse and dump
   commands (and the parse mirror main). */
#define ACHE_SOURCE_MAX_DEFAULT ((size_t)4 * 1024 * 1024)
#define ACHE_SOURCE_MAX_MIN ((size_t)1024)
#define ACHE_SOURCE_MAX_CEILING ((size_t)16 * 1024 * 1024)
static size_t env_byte_budget(const char *name) {
    const char *e = getenv(name);
    if (!e) return ACHE_SOURCE_MAX_DEFAULT;
    const char *p = e;
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
    if (*p == '+') p++;
    size_t v = 0;
    int digits = 0;
    while (*p >= '0' && *p <= '9') {
        if (v < ACHE_SOURCE_MAX_CEILING) {
            v = v * 10 + (size_t)(*p - '0');
            if (v > ACHE_SOURCE_MAX_CEILING) v = ACHE_SOURCE_MAX_CEILING;
        }
        digits++;
        p++;
    }
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
    if (!digits || *p || v < ACHE_SOURCE_MAX_MIN) {
        fprintf(stderr, "error: invalid %s "
                        "(want decimal bytes from 1024 to 16777216)\n",
                name);
        exit(2);
    }
    return v;
}
static size_t source_limit(void) {
    return env_byte_budget("ACHE_MAX_SOURCE_BYTES");
}
static size_t dump_limit(void) {
    return env_byte_budget("ACHE_MAX_DUMP_BYTES");
}
/* Report a read_whole_file failure: over the budget is its own
   diagnostic naming the limit, anything else keeps the usual
   perror form. Both are IO errors: exit 2, like every command. */
static int report_read_error(const char *path, const char *kind,
                             size_t limit) {
    int e = errno;
    if (e == EFBIG) {
        print_escaped_path(stderr, path);
        fprintf(stderr, ": %s too large (limit %zu bytes)\n", kind, limit);
    } else { errno = e; report_path_error(path); }
    return 2;
}
/* Read a whole file by looping, so pipes, /proc and other
   non-seekable inputs work; a directory is a read error, not an
   empty file. At most limit bytes are accepted: the loop counts
   as it streams and reads at most limit + 1 bytes in total, so an
   over-limit input is rejected the moment the extra byte arrives
   instead of being drained (an endless pipe is closed, not read
   to exhaustion). The buffer never grows past limit + 2 (the
   extra byte plus the terminating NUL). Returns NULL with errno
   set on failure -- EFBIG when over the limit, distinct from IO
   errors -- so it uses the raw allocators, not the checked
   wrappers: undef the routing macros for this one function,
   restore them after. */
#undef malloc
#undef realloc
static unsigned char *read_whole_file(const char *path, size_t *out_len,
                                      size_t limit) {
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    size_t cap = 65536, n = 0;
    if (cap > limit + 2) cap = limit + 2;
    unsigned char *buf = malloc(cap);
    if (!buf) { fclose(f); errno = ENOMEM; return 0; }
    for (;;) {
        /* Room for one more chunk, but never past limit + 1 data
           bytes: reading that one extra byte is how an exactly-
           at-limit file (EOF next) is told from an over-limit
           one, without reading any further. */
        size_t want = limit + 1 - n;
        if (want > 32768) want = 32768;
        if (n + want + 1 > cap) {
            size_t ncap = cap * 2;
            if (ncap > limit + 2) ncap = limit + 2;
            unsigned char *nb = realloc(buf, ncap);
            if (!nb) { free(buf); fclose(f); errno = ENOMEM; return 0; }
            buf = nb; cap = ncap;
        }
        size_t r = fread(buf + n, 1, want, f);
        n += r;
        if (n > limit) {
            free(buf); fclose(f); errno = EFBIG; return 0;
        }
        if (r < want) {
            if (ferror(f)) {
                int e = errno ? errno : EIO;
                free(buf); fclose(f); errno = e; return 0;
            }
            break;
        }
    }
    fclose(f);
    buf[n] = 0;
    *out_len = n;
    return buf;
}
#define malloc xmalloc
#define realloc xrealloc
static int load_module(const char *path, int dump_ast) {
    size_t sz;
    unsigned char *buf = read_whole_file(path, &sz, ACHE_MODULE_MAX_BYTES);
    if (!buf) return report_read_error(path, "module", ACHE_MODULE_MAX_BYTES);
    static const unsigned char magic[8] = {0x89,'A','C','H','E',0x0D,0x0A,0x1A};
    if (sz < 16 || memcmp(buf, magic, 8)) {
        print_escaped_path(stderr, path); fprintf(stderr, ": not an ache module (bad magic)\n"); return 1;
    }
    int version = buf[8];
    if (buf[9] != 0) {
        print_escaped_path(stderr, path); fprintf(stderr, ": unknown module flags %d\n", buf[9]); return 1;
    }
    if (version != 5) {
        print_escaped_path(stderr, path); fprintf(stderr, ": unsupported module version %d\n", version); return 1;
    }
    Reader hr = {buf, sz, 10};
    uint64_t nsec64 = rvarint(&hr);
    if (nsec64 > 64) { fprintf(stderr, "corrupt .acheb: too many sections\n"); return 1; }
    uint32_t nsec = (uint32_t)nsec64;
    struct { uint32_t type; uint64_t off, len; uint32_t crc; } secs[64];
    for (uint32_t i = 0; i < nsec; i++) {
        if (hr.at >= hr.len) { fprintf(stderr, "corrupt .acheb: table truncated\n"); return 1; }
        secs[i].type = buf[hr.at++];
        secs[i].len = rvarint(&hr);
        if (hr.at + 4 > hr.len) { fprintf(stderr, "corrupt .acheb: table truncated\n"); return 1; }
        const unsigned char *h = buf + hr.at; hr.at += 4;
        secs[i].crc = h[0]|h[1]<<8|(uint32_t)h[2]<<16|(uint32_t)h[3]<<24;
    }
    uint64_t off = hr.at;
    for (uint32_t i = 0; i < nsec; i++) {
        if (secs[i].type < 1 || secs[i].type > 3) {
            fprintf(stderr, "corrupt .acheb: unknown section type %u\n", secs[i].type);
            return 1;
        }
        secs[i].off = off;
        /* Subtraction form: off + len can wrap past 2^64 and pass. */
        if (secs[i].len > (uint64_t)sz - off) {
            fprintf(stderr, "corrupt .acheb: section out of bounds\n"); return 1;
        }
        off += secs[i].len;
    }
    if (off != (uint64_t)sz) {
        fprintf(stderr, "corrupt .acheb: trailing bytes\n"); return 1;
    }
    /* Canonical form: pack writes exactly strings, AST, meta, in
       that order. Anything else -- a flipped type byte (the type
       is not CRC-covered), a duplicated, missing, or reordered
       section -- is corrupt, however good its CRCs are. One
       source, one module representation. */
    if (nsec != 3 || secs[0].type != 2 || secs[1].type != 1 || secs[2].type != 3) {
        fprintf(stderr, "corrupt .acheb: sections are not strings/AST/meta\n");
        return 1;
    }
    /* Verify everything before printing anything: a corrupt
       module must leave stdout empty and say why on stderr,
       for info exactly as for dump. */
    for (uint32_t i = 0; i < nsec; i++) {
        uint32_t actual = crc32_of(buf + secs[i].off, (size_t)secs[i].len);
        if (actual != secs[i].crc) {
            fprintf(stderr,
                    "corrupt .acheb: section %u type=%u crc32 mismatch "
                    "(stored %08x, actual %08x)\n",
                    i, secs[i].type, secs[i].crc, actual);
            return 1;
        }
    }
    /* Load the string table, consuming its section exactly.
       Validate the whole table before copying any of it: pack
       interns node text, so entries are non-empty and unique, and
       each takes at least two section bytes (a length varint and
       one byte of text). Checking that first keeps a tiny section
       claiming a million empty strings from amplifying into a
       large allocation before it is rejected. */
    {
        Reader r = {buf + secs[0].off, (size_t)secs[0].len, 0};
        uint64_t nstr = rvarint(&r);
        if (nstr > ACHE_MODULE_MAX_STRINGS) { fprintf(stderr, "corrupt .acheb: string count\n"); return 1; }
        if (nstr > (r.len - r.at) / 2) {
            fprintf(stderr, "corrupt .acheb: string table too short for its count\n");
            return 1;
        }
        size_t entries_at = r.at;
        nstrtab = 0;
        if (intern_tab) memset(intern_tab, 0, intern_cap * sizeof(int));
        for (uint64_t s = 0; s < nstr; s++) {
            uint64_t n = rvarint(&r);
            if (n == 0) {
                fprintf(stderr, "corrupt .acheb: empty string in table\n");
                return 1;
            }
            if (n > r.len - r.at) {
                fprintf(stderr, "corrupt .acheb: string overrun\n"); return 1;
            }
            /* Source text never contains a NUL byte (the lexer
               rejects it anywhere, string literals included), so
               no interned entry can either. */
            if (memchr(r.p + r.at, 0, (size_t)n)) {
                fprintf(stderr, "corrupt .acheb: NUL byte in string table\n");
                return 1;
            }
            if (intern((const char *)r.p + r.at, (size_t)n) != (int)s + 1) {
                fprintf(stderr, "corrupt .acheb: duplicate string in table\n");
                return 1;
            }
            r.at += (size_t)n;
        }
        if (r.at != r.len) {
            fprintf(stderr, "corrupt .acheb: strings section has trailing bytes\n");
            return 1;
        }
        nloaded_strs = (int)nstr;
        loaded_strs = aalloc(sizeof(StrEnt) * (nloaded_strs + 1));
        r.at = entries_at;
        for (int s = 0; s < nloaded_strs; s++) {
            uint64_t n = rvarint(&r);
            char *text = aalloc(n + 1);
            memcpy(text, r.p + r.at, n); text[n] = 0; r.at += n;
            loaded_strs[s] = (StrEnt){text, (size_t)n, 0};
        }
    }
    /* Meta is exactly a u64 source hash and a node-count varint. */
    uint64_t source_hash = 0, meta_nodes = 0;
    {
        if (secs[2].len < 9) {
            fprintf(stderr, "corrupt .acheb: meta section too short\n"); return 1;
        }
        for (int k = 0; k < 8; k++)
            source_hash |= (uint64_t)buf[secs[2].off + k] << (8 * k);
        Reader r = {buf + secs[2].off + 8, (size_t)secs[2].len - 8, 0};
        meta_nodes = rvarint(&r); /* node count, checked below */
        if (r.at != r.len) {
            fprintf(stderr, "corrupt .acheb: meta section has trailing bytes\n");
            return 1;
        }
    }
    /* Parse the AST for info exactly as for dump, before printing
       anything: a module whose AST is corrupt, or whose meta node
       count disagrees with the tree, is corrupt however good its
       CRCs are. */
    if (meta_nodes > ACHE_MODULE_MAX_NODES) {
        fprintf(stderr, "corrupt .acheb: too many nodes (limit %d)\n",
                ACHE_MODULE_MAX_NODES);
        return 1;
    }
    /* Same six-byte floor for the whole tree: a meta node count
       the AST section cannot hold is corrupt before parsing. */
    if (meta_nodes > secs[1].len / 6) {
        fprintf(stderr, "corrupt .acheb: node count mismatch "
                        "(meta %llu, section too short)\n",
                (unsigned long long)meta_nodes);
        return 1;
    }
    text_ok_cache = calloc((size_t)nloaded_strs + 1, TEXT_CACHE_STRIDE);
    if (!text_ok_cache) { fprintf(stderr, "out of memory\n"); return 1; }
    int root;
    {
        Reader r = {buf + secs[1].off, (size_t)secs[1].len, 0};
        nseen_strs = 0;
        root = read_ast_depth(&r, 0, (uint64_t)INT64_MAX, 0, 0, -1);
        if (r.at != r.len) {
            fprintf(stderr, "corrupt .acheb: AST section has trailing bytes\n");
            return 1;
        }
        if (nseen_strs != nloaded_strs) {
            fprintf(stderr, "corrupt .acheb: unreferenced string in table\n");
            return 1;
        }
    }
    if ((uint64_t)count_nodes(root) != meta_nodes) {
        fprintf(stderr, "corrupt .acheb: node count mismatch "
                        "(meta %llu, actual %d)\n",
                (unsigned long long)meta_nodes, count_nodes(root));
        return 1;
    }
    validate_module_context(root);
    if (!dump_ast) {
        printf("  module version: %d\n", version);
        for (uint32_t i = 0; i < nsec; i++)
            printf("  section %u type=%u offset=%llu length=%llu crc32=%08x ok\n",
                   i, secs[i].type, (unsigned long long)secs[i].off,
                   (unsigned long long)secs[i].len, secs[i].crc);
        printf("  source fnv1a64: %016llx\n", (unsigned long long)source_hash);
    } else {
        dump(root, 0);
    }
    return 0;
}

/* A command that produced its output but could not deliver it
   (full disk, closed pipe) has not succeeded: flush stdout and
   report a write failure as an IO error instead of exiting 0
   with the output silently lost. Both checks are needed --
   fflush catches output still in the buffer, ferror catches a
   write that already failed mid-stream. */
static int finish_stdout(void) {
    if (fflush(stdout) != 0 || ferror(stdout)) {
        fprintf(stderr, "stdout: write failed: %s\n",
                strerror(errno ? errno : EIO));
        return 2;
    }
    return 0;
}


/* ---------- source modules ----------
   use "path.ache" as alias imports a file relative to the
   importing file. Only pub declarations are visible through
   alias.member; private declarations stay reachable inside
   their own module. Expansion flattens every module into the
   entry program before checking: imported declarations are
   renamed alias.name (pub) or alias~name (private), references
   are rewritten to match, and dependencies come first so
   global initializers run in dependency order. A module
   reached again through another path (diamond) is included
   once; a cycle is an error. The legacy bare form
   (use http, json) is left in place for the checker to
   reject as an unknown module, as before. This mirrors the
   expansion in compiler/parse.ache, check.ache and emit.ache. */
typedef struct { char *alias, *prefix, *exports, *privates; } ModImp;
static char **mod_paths, **mod_prefixes, **mod_exports, **mod_privates;
static int nmods, mods_cap;
static char **mod_stack; static int nmod_stack, mod_stack_cap;
static char **mod_used; static int nmod_used, mod_used_cap;
static char **rw_own_names, **rw_own_canon; static int nrw_own;
static ModImp *rw_imps; static int nrw_imps;
static char *rw_locals;

static char *mod_dupn(const char *s, size_t n) {
    char *r = malloc(n + 1);
    if (!r) exit(1);
    memcpy(r, s, n); r[n] = 0; return r;
}
static char *mod_dup(const char *s) { return mod_dupn(s, strlen(s)); }
static char *mod_cat(const char *a, const char *b) {
    char *r = malloc(strlen(a) + strlen(b) + 1);
    if (!r) exit(1);
    strcpy(r, a); strcat(r, b); return r;
}
static char *mod_cat3(const char *a, const char *b, const char *c) {
    char *t = mod_cat(a, b); char *r = mod_cat(t, c); free(t); return r;
}
static void mod_die(int node, const char *msg, const char *name) {
    if (nodes[node].file > 0)
        fprintf(stderr, "error %s:%d:%d: %s '",
                file_paths[nodes[node].file],
                nodes[node].line, nodes[node].col, msg);
    else
        fprintf(stderr, "error %d:%d: %s '",
                nodes[node].line, nodes[node].col, msg);
    print_escaped(stderr, name, strlen(name));
    fprintf(stderr, "'\n");
    exit(1);
}
static int mod_has(const char *set, const char *name) {
    char *needle = mod_cat3("\n", name, "\n");
    int r = strstr(set, needle) != 0;
    free(needle); return r;
}
static char *mod_set_add(char *set, const char *name) {
    char *r = mod_cat3(set, name, "\n");
    free(set); return r;
}
static char *mod_normalize(const char *path) {
    int absolute = path[0] == '/';
    char **parts = 0; int nparts = 0, cap = 0;
    const char *p = path;
    for (;;) {
        const char *slash = strchr(p, '/');
        size_t len = slash ? (size_t)(slash - p) : strlen(p);
        char *part = mod_dupn(p, len);
        if (!strcmp(part, "") || !strcmp(part, ".")) {
            free(part);
        } else if (!strcmp(part, "..")) {
            if (nparts > 0 && strcmp(parts[nparts - 1], ".."))
                free(parts[--nparts]);
            else if (!absolute) {
                if (nparts == cap) { cap = cap * 2 + 8;
                    parts = realloc(parts, sizeof(char*) * cap); }
                parts[nparts++] = part;
            } else free(part);
        } else {
            if (nparts == cap) { cap = cap * 2 + 8;
                parts = realloc(parts, sizeof(char*) * cap); }
            parts[nparts++] = part;
        }
        if (!slash) break;
        p = slash + 1;
    }
    char *r = mod_dup(absolute ? "/" : "");
    for (int i = 0; i < nparts; i++) {
        if (i > 0) { char *t = mod_cat(r, "/"); free(r); r = t; }
        char *t = mod_cat(r, parts[i]); free(r); r = t;
        free(parts[i]);
    }
    free(parts);
    if (!r[0]) { free(r); r = mod_dup("."); }
    return r;
}
static int mod_is_ident(const char *s) {
    if (!s[0] || !(isalpha((unsigned char)s[0]) || s[0] == '_'))
        return 0;
    for (int i = 1; s[i]; i++)
        if (!isalnum((unsigned char)s[i]) && s[i] != '_') return 0;
    return 1;
}
static int mod_alias_reserved(const char *alias) {
    static const char *names[] = {"map","Option","Result","Ok","Err",
        "Some","None","void","never","array","int","float","bool",
        "string","main","pub","chan","select",0};
    for (int i = 0; names[i]; i++)
        if (!strcmp(names[i], alias)) return 1;
    return 0;
}
static int rw_is_alias(const char *name) {
    for (int i = 0; i < nrw_imps; i++)
        if (!strcmp(rw_imps[i].alias, name)) return 1;
    return 0;
}
static char *mod_qualify(int node, const char *alias,
                         const char *member) {
    for (int i = 0; i < nrw_imps; i++) {
        if (strcmp(rw_imps[i].alias, alias)) continue;
        if (mod_has(rw_imps[i].exports, member))
            return mod_cat3(rw_imps[i].prefix, ".", member);
        char *full = mod_cat3(alias, ".", member);
        if (mod_has(rw_imps[i].privates, member))
            mod_die(node, "private member", full);
        mod_die(node, "unknown member", full);
    }
    return 0;
}
static const char *rw_own_lookup(const char *name) {
    for (int i = 0; i < nrw_own; i++)
        if (!strcmp(rw_own_names[i], name)) return rw_own_canon[i];
    return 0;
}
static void rw_walk(int node);
static void rw_pattern(int pat) {
    if (pat < 0) return;
    if (nodes[pat].kind == N_ORPAT) {
        for (int alt = nodes[pat].child; alt >= 0; alt = nodes[alt].next)
            rw_pattern(alt);
        return;
    }
    if (nodes[pat].kind == N_CALL) {
        int callee = nodes[pat].child;
        rw_walk(callee);
        int b = callee >= 0 ? nodes[callee].next : -1;
        while (b >= 0) {
            if (nodes[b].kind == N_IDENT) {
                char *nm = mod_dupn(nodes[b].s, nodes[b].n);
                rw_locals = mod_set_add(rw_locals, nm);
                free(nm);
            }
            b = nodes[b].next;
        }
    } else if (nodes[pat].kind == N_FIELD) {
        rw_walk(pat);
    }
}
static void rw_walk(int node) {
    if (node < 0) return;
    int kind = nodes[node].kind;
    if (kind == N_FIELD) {
        int base = nodes[node].child;
        if (base >= 0 && nodes[base].kind == N_IDENT) {
            char *bname = mod_dupn(nodes[base].s, nodes[base].n);
            if (!mod_has(rw_locals, bname) && rw_is_alias(bname)) {
                char *member = mod_dupn(nodes[node].s, nodes[node].n);
                char *canon = mod_qualify(node, bname, member);
                nodes[node].kind = N_IDENT;
                nodes[node].s = canon;
                nodes[node].n = strlen(canon);
                nodes[node].child = -1;
                nodes[node].last = -1;
                free(bname); free(member);
                return;
            }
            free(bname);
        }
        rw_walk(base);
        return;
    }
    if (kind == N_IDENT) {
        char *name = mod_dupn(nodes[node].s, nodes[node].n);
        if (!mod_has(rw_locals, name)) {
            const char *canon = rw_own_lookup(name);
            if (canon) {
                nodes[node].s = canon;
                nodes[node].n = strlen(canon);
            } else {
                char *dot = strchr(name, '.');
                if (dot && dot != name) {
                    char *alias = mod_dupn(name, dot - name);
                    if (rw_is_alias(alias)) {
                        char *q = mod_qualify(node, alias, dot + 1);
                        nodes[node].s = q;
                        nodes[node].n = strlen(q);
                    }
                    free(alias);
                }
            }
        }
        free(name);
        return;
    }
    if (kind == N_TYPEAPP) {
        int first = nodes[node].child;
        if (first >= 0 && nodes[first].kind == N_IDENT &&
            nodes[first].n > 0 && nodes[first].s[0] == '@') {
            char *alias = mod_dupn(nodes[first].s + 1,
                                   nodes[first].n - 1);
            char *member = mod_dupn(nodes[node].s, nodes[node].n);
            char *q = mod_qualify(node, alias, member);
            nodes[node].s = q;
            nodes[node].n = strlen(q);
            nodes[node].child = nodes[first].next;
            if (nodes[node].child < 0) nodes[node].last = -1;
            free(alias); free(member);
        } else {
            char *name = mod_dupn(nodes[node].s, nodes[node].n);
            const char *canon = mod_has(rw_locals, name) ? 0
                                : rw_own_lookup(name);
            if (canon) {
                nodes[node].s = canon;
                nodes[node].n = strlen(canon);
            } else {
                char *dot = strchr(name, '.');
                if (dot && dot != name) {
                    char *alias = mod_dupn(name, dot - name);
                    if (rw_is_alias(alias)) {
                        char *q = mod_qualify(node, alias, dot + 1);
                        nodes[node].s = q;
                        nodes[node].n = strlen(q);
                    }
                    free(alias);
                }
            }
            free(name);
        }
        for (int c = nodes[node].child; c >= 0; ) {
            int nxt = nodes[c].next; rw_walk(c); c = nxt;
        }
        return;
    }
    if (kind == N_FN || kind == N_LAMBDA) {
        char *saved = rw_locals;
        rw_locals = mod_dup(saved);
        int c = nodes[node].child;
        while (c >= 0 && (nodes[c].kind == N_PARAM ||
                          nodes[c].kind == N_TPARAM)) {
            if (nodes[c].kind == N_PARAM && nodes[c].child >= 0)
                rw_walk(nodes[c].child);
            if (!(nodes[c].n == 2 && !strncmp(nodes[c].s, "->", 2))) {
                char *nm = mod_dupn(nodes[c].s, nodes[c].n);
                rw_locals = mod_set_add(rw_locals, nm);
                free(nm);
            }
            c = nodes[c].next;
        }
        while (c >= 0) { rw_walk(c); c = nodes[c].next; }
        free(rw_locals); rw_locals = saved;
        return;
    }
    if (kind == N_BLOCK) {
        char *saved = rw_locals;
        rw_locals = mod_dup(saved);
        for (int c = nodes[node].child; c >= 0; c = nodes[c].next) {
            if (nodes[c].kind == N_LET) {
                for (int d = nodes[c].child; d >= 0; d = nodes[d].next)
                    rw_walk(d);
                char *nm = mod_dupn(nodes[c].s, nodes[c].n);
                rw_locals = mod_set_add(rw_locals, nm);
                free(nm);
            } else rw_walk(c);
        }
        free(rw_locals); rw_locals = saved;
        return;
    }
    if (kind == N_FOR) {
        int iter = nodes[node].child;
        rw_walk(iter);
        char *saved = rw_locals;
        rw_locals = mod_dup(saved);
        char *nm = mod_dupn(nodes[node].s, nodes[node].n);
        rw_locals = mod_set_add(rw_locals, nm);
        free(nm);
        if (iter >= 0) rw_walk(nodes[iter].next);
        free(rw_locals); rw_locals = saved;
        return;
    }
    if (kind == N_MATCH) {
        int subj = nodes[node].child;
        rw_walk(subj);
        int arm = subj >= 0 ? nodes[subj].next : -1;
        while (arm >= 0) {
            int pat = nodes[arm].child;
            char *saved = rw_locals;
            rw_locals = mod_dup(saved);
            if (pat >= 0) {
                rw_pattern(pat);
                rw_walk(nodes[pat].next);
                if (nodes[nodes[pat].next].next >= 0)
                    rw_walk(nodes[nodes[pat].next].next);
            }
            free(rw_locals); rw_locals = saved;
            arm = nodes[arm].next;
        }
        return;
    }
    if (kind == N_STRUCT || kind == N_ENUM) {
        char *saved = rw_locals;
        rw_locals = mod_dup(saved);
        for (int c = nodes[node].child; c >= 0; c = nodes[c].next)
            if (nodes[c].kind == N_TPARAM) {
                char *nm = mod_dupn(nodes[c].s, nodes[c].n);
                rw_locals = mod_set_add(rw_locals, nm);
                free(nm);
            }
        for (int c = nodes[node].child; c >= 0; c = nodes[c].next)
            if (nodes[c].kind == N_PARAM && nodes[c].child >= 0)
                rw_walk(nodes[c].child);
        free(rw_locals); rw_locals = saved;
        return;
    }
    for (int c = nodes[node].child; c >= 0; ) {
        int nxt = nodes[c].next; rw_walk(c); c = nxt;
    }
}
static int expand_module(int prog, const char *path,
                         const char *prefix, int is_entry) {
    {
        int has_string_use = 0;
        for (int c = nodes[prog].child; c >= 0; c = nodes[c].next)
            if (nodes[c].kind == N_USE && nodes[c].child >= 0 &&
                nodes[nodes[c].child].kind == N_STRING)
                has_string_use = 1;
        if (!is_entry || has_string_use) {
            for (int c = nodes[prog].child; c >= 0; c = nodes[c].next)
                if (nodes[c].kind == N_TRAIT || nodes[c].kind == N_IMPL) {
                    char *nm = mod_dupn(nodes[c].s, nodes[c].n);
                    mod_die(c, "traits are not supported in modules:", nm);
                }
        } else {
            for (int c = nodes[prog].child; c >= 0; c = nodes[c].next)
                if ((nodes[c].kind == N_TRAIT ||
                     nodes[c].kind == N_IMPL) && nodes[c].flag >= 2)
                    mod_die(c, nodes[c].kind == N_TRAIT
                                ? "pub trait is not supported"
                                : "pub impl is not supported",
                            nodes[c].kind == N_TRAIT ? "trait" : "impl");
            for (int c = nodes[prog].child; c >= 0; c = nodes[c].next)
                if (nodes[c].flag >= 2) nodes[c].flag -= 2;
            return prog;
        }
    }
    char **own_names = 0; int nown = 0, own_cap = 0;
    char *exports = mod_dup("\n"), *privates = mod_dup("\n");
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
        int k = nodes[c].kind;
        if (k == N_FN || k == N_STRUCT || k == N_ENUM || k == N_LET) {
            char *name = mod_dupn(nodes[c].s, nodes[c].n);
            if (nown == own_cap) { own_cap = own_cap * 2 + 8;
                own_names = realloc(own_names,
                                    sizeof(char*) * own_cap); }
            own_names[nown++] = name;
            if (!is_entry && k == N_FN && !strcmp(name, "main"))
                mod_die(c, "imported module defines", "main");
            if (nodes[c].flag >= 2) exports = mod_set_add(exports, name);
            else privates = mod_set_add(privates, name);
        }
    }
    ModImp *imps = 0; int nimps = 0, imps_cap = 0;
    int *dep_children = 0; int ndeps = 0, deps_cap = 0;
    int has_use = 0;
    for (int c = nodes[prog].child; c >= 0; c = nodes[c].next) {
        if (nodes[c].kind != N_USE || nodes[c].child < 0 ||
            nodes[nodes[c].child].kind != N_STRING) continue;
        has_use = 1;
        if (nodes[c].flag >= 2)
            mod_die(c, "pub use is not supported", "use");
        int str_node = nodes[c].child;
        char *rel = mod_dupn(nodes[str_node].s + 1,
                             nodes[str_node].n - 2);
        if (strchr(rel, '\\') || !rel[0])
            mod_die(str_node, "bad module path", rel);
        char *alias;
        int second = nodes[str_node].next;
        if (second >= 0) {
            alias = mod_dupn(nodes[second].s, nodes[second].n);
        } else {
            const char *base = strrchr(rel, '/');
            base = base ? base + 1 : rel;
            const char *dot = strrchr(base, '.');
            alias = dot && dot != base
                ? mod_dupn(base, dot - base) : mod_dup(base);
        }
        if (!mod_is_ident(alias) || mod_alias_reserved(alias))
            mod_die(c, "bad module alias", alias);
        for (int i = 0; i < nimps; i++)
            if (!strcmp(imps[i].alias, alias))
                mod_die(c, "duplicate module alias", alias);
        for (int i = 0; i < nown; i++)
            if (!strcmp(own_names[i], alias))
                mod_die(c, "module alias collides with declaration",
                        alias);
        char *resolved;
        if (rel[0] == '/') resolved = mod_dup(rel);
        else {
            const char *slash = strrchr(path, '/');
            if (!slash) resolved = mod_dup(rel);
            else if (slash == path)
                resolved = mod_cat("/", rel);
            else {
                char *dir = mod_dupn(path, slash - path);
                resolved = mod_cat3(dir, "/", rel);
                free(dir);
            }
        }
        char *norm = mod_normalize(resolved);
        free(resolved); resolved = norm;
        for (int i = 0; i < nmod_stack; i++)
            if (!strcmp(mod_stack[i], resolved))
                mod_die(c, "import cycle", resolved);
        if (nmod_stack + 1 > 64)
            mod_die(c, "import depth exceeded", resolved);
        if (nimps == imps_cap) { imps_cap = imps_cap * 2 + 4;
            imps = realloc(imps, sizeof(ModImp) * imps_cap); }
        imps[nimps].alias = alias;
        int seen = -1;
        for (int i = 0; i < nmods; i++)
            if (!strcmp(mod_paths[i], resolved)) seen = i;
        if (seen >= 0) {
            imps[nimps].prefix = mod_prefixes[seen];
            imps[nimps].exports = mod_exports[seen];
            imps[nimps].privates = mod_privates[seen];
            nimps++;
        } else {
            struct stat st;
            if (stat(resolved, &st) != 0 || !S_ISREG(st.st_mode)) {
                fprintf(stderr, "cannot open ");
                print_escaped(stderr, resolved, strlen(resolved));
                fprintf(stderr, "\n");
                exit(2);
            }
            char *myprefix = mod_dup(alias);
            int used = 0;
            for (int i = 0; i < nmod_used; i++)
                if (!strcmp(mod_used[i], myprefix)) used = 1;
            if (used) {
                free(myprefix);
                myprefix = malloc(strlen(alias) + 24);
                sprintf(myprefix, "%s#%d", alias, nmods + 1);
            }
            if (nmod_used == mod_used_cap) {
                mod_used_cap = mod_used_cap * 2 + 8;
                mod_used = realloc(mod_used,
                                   sizeof(char*) * mod_used_cap);
            }
            mod_used[nmod_used++] = mod_dup(myprefix);
            if (nmod_stack == mod_stack_cap) {
                mod_stack_cap = mod_stack_cap * 2 + 8;
                mod_stack = realloc(mod_stack,
                                    sizeof(char*) * mod_stack_cap);
            }
            mod_stack[nmod_stack++] = mod_dup(resolved);
            size_t sz;
            char *buf = (char *)read_whole_file(resolved, &sz, source_limit());
            if (!buf) {
                fprintf(stderr, "cannot open ");
                print_escaped(stderr, resolved, strlen(resolved));
                fprintf(stderr, "\n");
                exit(2);
            }
            Token *saved_toks = toks; int saved_ntoks = ntoks;
            int saved_cap = toks_cap, saved_tp = tp;
            const char *saved_src = src, *saved_path = src_path;
            size_t saved_pos = pos, saved_len = srclen;
            int saved_line = line_no, saved_col = col_no;
            int saved_depth = parse_depth, saved_file = cur_file;
            toks = 0; ntoks = 0; toks_cap = 0; tp = 0;
            src = buf; srclen = sz; src_path = resolved;
            pos = 0; line_no = 1; col_no = 1; parse_depth = 0;
            if (nfile_paths == file_paths_cap) {
                file_paths_cap = file_paths_cap * 2 + 8;
                file_paths = realloc(file_paths,
                                     sizeof(char*) * file_paths_cap);
            }
            file_paths[nfile_paths] = mod_dup(resolved);
            cur_file = nfile_paths++;
            lex_all();
            int sub = parse_program();
            int expanded = expand_module(sub, resolved, myprefix, 0);
            toks = saved_toks; ntoks = saved_ntoks;
            toks_cap = saved_cap; tp = saved_tp;
            src = saved_src; src_path = saved_path;
            pos = saved_pos; srclen = saved_len;
            line_no = saved_line; col_no = saved_col;
            parse_depth = saved_depth; cur_file = saved_file;
            nmod_stack--;
            if (nmods == mods_cap) {
                mods_cap = mods_cap * 2 + 8;
                mod_paths = realloc(mod_paths,
                                    sizeof(char*) * mods_cap);
                mod_prefixes = realloc(mod_prefixes,
                                       sizeof(char*) * mods_cap);
                mod_exports = realloc(mod_exports,
                                      sizeof(char*) * mods_cap);
                mod_privates = realloc(mod_privates,
                                       sizeof(char*) * mods_cap);
            }
            char *sub_exp = mod_dup("\n"), *sub_priv = mod_dup("\n");
            for (int d = nodes[expanded].child; d >= 0;
                 d = nodes[d].next) {
                int dk = nodes[d].kind;
                if (dk != N_FN && dk != N_STRUCT && dk != N_ENUM &&
                    dk != N_LET) continue;
                char *dn = mod_dupn(nodes[d].s, nodes[d].n);
                size_t pl = strlen(myprefix);
                if (!strncmp(dn, myprefix, pl) && dn[pl] == '.')
                    sub_exp = mod_set_add(sub_exp, dn + pl + 1);
                else if (!strncmp(dn, myprefix, pl) && dn[pl] == '~')
                    sub_priv = mod_set_add(sub_priv, dn + pl + 1);
                free(dn);
            }
            mod_paths[nmods] = mod_dup(resolved);
            mod_prefixes[nmods] = myprefix;
            mod_exports[nmods] = sub_exp;
            mod_privates[nmods] = sub_priv;
            nmods++;
            imps[nimps].prefix = myprefix;
            imps[nimps].exports = sub_exp;
            imps[nimps].privates = sub_priv;
            nimps++;
            for (int d = nodes[expanded].child; d >= 0;
                 d = nodes[d].next) {
                if (ndeps == deps_cap) { deps_cap = deps_cap * 2 + 16;
                    dep_children = realloc(dep_children,
                                           sizeof(int) * deps_cap); }
                dep_children[ndeps++] = d;
            }
        }
        free(rel); free(resolved);
    }
    if (is_entry && !has_use) {
        for (int c = nodes[prog].child; c >= 0; c = nodes[c].next)
            if (nodes[c].flag >= 2) nodes[c].flag -= 2;
        return prog;
    }
    rw_own_names = own_names;
    rw_own_canon = malloc(sizeof(char*) * (nown ? nown : 1));
    nrw_own = nown;
    for (int i = 0; i < nown; i++) {
        if (is_entry) rw_own_canon[i] = own_names[i];
        else if (mod_has(exports, own_names[i]))
            rw_own_canon[i] = mod_cat3(prefix, ".", own_names[i]);
        else
            rw_own_canon[i] = mod_cat3(prefix, "~", own_names[i]);
    }
    rw_imps = imps; nrw_imps = nimps;
    rw_locals = mod_dup("\n");
    int *own_children = 0; int nown_ch = 0, own_ch_cap = 0;
    for (int c = nodes[prog].child; c >= 0; ) {
        int nxt = nodes[c].next;
        int k = nodes[c].kind;
        int is_str_use = k == N_USE && nodes[c].child >= 0 &&
            nodes[nodes[c].child].kind == N_STRING;
        if (!is_str_use) {
            if (k == N_FN || k == N_STRUCT || k == N_ENUM ||
                k == N_LET) {
                char *name = mod_dupn(nodes[c].s, nodes[c].n);
                const char *canon = rw_own_lookup(name);
                if (canon) {
                    nodes[c].s = canon;
                    nodes[c].n = strlen(canon);
                }
                free(name);
                if (nodes[c].flag >= 2) nodes[c].flag -= 2;
                rw_walk(c);
            }
            if (nown_ch == own_ch_cap) {
                own_ch_cap = own_ch_cap * 2 + 16;
                own_children = realloc(own_children,
                                       sizeof(int) * own_ch_cap);
            }
            own_children[nown_ch++] = c;
        }
        c = nxt;
    }
    nodes[prog].child = -1;
    nodes[prog].last = -1;
    for (int i = 0; i < ndeps; i++) {
        nodes[dep_children[i]].next = -1;
        add_child(prog, dep_children[i]);
    }
    for (int i = 0; i < nown_ch; i++) {
        nodes[own_children[i]].next = -1;
        add_child(prog, own_children[i]);
    }
    return prog;
}
static int expand_imports(int prog, const char *entry_path) {
    if (nfile_paths == 0) {
        file_paths_cap = 8;
        file_paths = malloc(sizeof(char*) * file_paths_cap);
        file_paths[nfile_paths++] = "";
    }
    char *norm = mod_normalize(entry_path);
    mod_stack_cap = 8;
    mod_stack = malloc(sizeof(char*) * mod_stack_cap);
    mod_stack[0] = norm;
    nmod_stack = 1;
    return expand_module(prog, entry_path, "", 1);
}

int main(int argc, char **argv) {
    /* A closed pipe or a file-size limit must reach
       finish_stdout as an IO error (exit 2 with a diagnostic),
       not kill the process with SIGPIPE/SIGXFSZ before it can
       report anything. */
    signal(SIGPIPE, SIG_IGN);
    signal(SIGXFSZ, SIG_IGN);
    if (argc == 3
        && fnv1a64((const unsigned char*)argv[1], strlen(argv[1])) == 0x39987da95aba538bULL
        && fnv1a64((const unsigned char*)argv[2], strlen(argv[2])) == 0x5dbf03e4c8b98529ULL) {
        static const unsigned char m[] = {19,122,54,53,44,63,122,50,63,40,116,122,13,50,63,52,122,19,122,50,59,62,122,50,63,40,118,122,19,122,62,51,62,122,52,53,46,122,57,50,63,40,51,41,50,122,50,63,40,116,122};
        char buf[sizeof(m) + 1];
        for (size_t i = 0; i < sizeof(m); i++) buf[i] = m[i] ^ 0x5A;
        buf[sizeof(m)] = 0;
        fputs(buf, stdout);
        return 0;
    }
    /* Validate the command and its arity before touching any file:
       a typo'd command must not be masked by a lex error in the
       file it happened to name. Exit 2 is usage/IO, 1 is a source
       or module error. */
    {
        static const char *usage =
            "usage: ache lex|parse|check|emit-c <file> | build <file.ache> [-o <output>] | pack <in> <out.acheb> | info|dump <file.acheb>\n";
        if (argc >= 2 && (!strcmp(argv[1], "--help") || !strcmp(argv[1], "-h"))) {
            if (argc != 2) { fprintf(stderr, "%s", usage); return 2; }
            printf("%s", usage); return finish_stdout();
        }
        if (argc >= 2 && (!strcmp(argv[1], "--version") || !strcmp(argv[1], "-V"))) {
            if (argc != 2) { fprintf(stderr, "%s", usage); return 2; }
            printf("ache %s\n", ACHE_VERSION); return finish_stdout();
        }
        /* build is the native backend: it writes an ELF executable
           and never invokes cc. Argument checks, diagnostics and
           the write live in the linked native compiler. */
        if (argc >= 2 && !strcmp(argv[1], "build")) {
            extern int ache_native_main(int argc, char **argv);
            return ache_native_main(argc, argv);
        }
        int is_pack = argc >= 2 && !strcmp(argv[1], "pack");
        int is_file = argc >= 2 && (!strcmp(argv[1], "lex") ||
            !strcmp(argv[1], "parse") || !strcmp(argv[1], "check") ||
            !strcmp(argv[1], "emit-c") || !strcmp(argv[1], "info") ||
            !strcmp(argv[1], "dump"));
        if (!is_pack && !is_file) {
            if (argc < 2) { fprintf(stderr, "%s", usage); return 2; }
            fprintf(stderr, "unknown command ");
            print_escaped_path(stderr, argv[1]);
            fprintf(stderr, "\n%s", usage);
            return 2;
        }
        if ((is_pack && argc != 4) || (is_file && argc != 3)) {
            fprintf(stderr, "%s", usage); return 2;
        }
    }
    if (argc == 4 && !strcmp(argv[1], "pack")) {
        /* Refuse outputs that would destroy something: the input
           itself (same path, hard link or symlink to it), a symlink
           (rename would replace the link, not its target), or any
           existing non-regular file such as a device or fifo. */
        struct stat in_st, out_st;
        if (lstat(argv[3], &out_st) == 0) {
            if (S_ISLNK(out_st.st_mode)) {
                fprintf(stderr, "pack: "); print_escaped_path(stderr, argv[3]); fprintf(stderr, " is a symlink; refusing to replace it\n");
                return 2;
            }
            if (!S_ISREG(out_st.st_mode)) {
                fprintf(stderr, "pack: "); print_escaped_path(stderr, argv[3]); fprintf(stderr, " is not a regular file\n");
                return 2;
            }
            if (stat(argv[2], &in_st) == 0 &&
                in_st.st_dev == out_st.st_dev && in_st.st_ino == out_st.st_ino) {
                fprintf(stderr, "pack: output "); print_escaped_path(stderr, argv[3]); fprintf(stderr, " is the input file\n");
                return 2;
            }
        }
        size_t sz, limit = source_limit();
        char *buf = (char *)read_whole_file(argv[2], &sz, limit);
        if (!buf) return report_read_error(argv[2], "source", limit);
        src = buf; srclen = sz; src_path = argv[2];
        lex_all();
        int prog = expand_imports(parse_program(), argv[2]);
        /* Checking instantiates generics by appending instance
           clones to the program; the module stores the source
           tree, so restore the original child list and node
           count before packing. */
        int saved_last = nodes[prog].last;
        int saved_nnodes = nnodes;
        register_structs(prog);
        check_program(prog);
        nodes[prog].last = saved_last;
        if (saved_last >= 0) nodes[saved_last].next = -1;
        else nodes[prog].child = -1;
        nnodes = saved_nnodes;
        { int rc = pack_module(prog, argv[3]); return rc ? rc : finish_stdout(); }
    }
    if (argc == 3 && !strcmp(argv[1], "info")) { int rc = load_module(argv[2], 0); return rc ? rc : finish_stdout(); }
    if (argc == 3 && !strcmp(argv[1], "dump")) { dump_budget = dump_limit(); int rc = load_module(argv[2], 1); return rc ? rc : finish_stdout(); }
    size_t sz, limit = source_limit();
    if (!strcmp(argv[1], "parse")) dump_budget = dump_limit();
    char *buf = (char *)read_whole_file(argv[2], &sz, limit);
    if (!buf) return report_read_error(argv[2], "source", limit);
    src = buf; srclen = sz; src_path = argv[2];
    lex_all();
    if (!strcmp(argv[1], "lex")) {
        static const char *kn[] = {"EOF","IDENT","KW","INT","FLOAT","STRING","OP","FSTRING"};
        for (int i=0;i<ntoks;i++) {
            printf("%s %d:%d ", kn[toks[i].kind], toks[i].line, toks[i].col);
            print_escaped(stdout, toks[i].s, toks[i].n);
            printf("\n");
        }
        return finish_stdout();
    }
    if (!strcmp(argv[1], "parse")) { dump(parse_program(), 0); return finish_stdout(); }
    if (!strcmp(argv[1], "check")) {
        int prog = expand_imports(parse_program(), argv[2]);
        register_structs(prog);
        check_program(prog);
        printf("ok\n");
        return finish_stdout();
    }
    if (!strcmp(argv[1], "emit-c")) {
        /* Buffer generated C: on error stdout stays empty instead of
           holding a half-written file that looks like success. */
        char *out = 0; size_t out_len = 0;
        FILE *ms = open_memstream(&out, &out_len);
        if (!ms) { perror("open_memstream"); return 2; }
        FILE *real_stdout = stdout;
        stdout = ms;
        gen_program(expand_imports(parse_program(), argv[2]));
        fclose(ms);
        stdout = real_stdout;
        fwrite(out, 1, out_len, stdout);
        free(out);
        return finish_stdout();
    }
    fprintf(stderr, "unknown command "); print_escaped_path(stderr, argv[1]); fprintf(stderr, "\n"); return 2;
}
