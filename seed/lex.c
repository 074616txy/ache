/* Ache seed lexer (M1). Single file, no dependencies.
   Usage: lex <file.ache>   prints one token per line: KIND line:col text */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <errno.h>
#include <signal.h>

static const char *src;
static size_t pos, len;
static int line = 1, col = 1;

static int peek(void) { return pos < len ? (unsigned char)src[pos] : 0; }
static int peek2(void) { return pos + 1 < len ? (unsigned char)src[pos + 1] : 0; }
/* Line terminators are LF, CR, and CRLF counted once. */
static int prev_cr;
static int adv(void) {
    int c = peek();
    if (c) {
        pos++;
        if (c == '\r') { line++; col = 1; }
        else if (c == '\n') { if (!prev_cr) line++; col = 1; }
        else col++;
        prev_cr = c == '\r';
    }
    return c;
}

static const char *keywords[] = {
    "fn","let","mut","if","else","while","for","in","return","use",
    "struct","enum","match","true","false","nil","break","continue",0
};
static int is_keyword(const char *s, size_t n) {
    for (int i = 0; keywords[i]; i++)
        if (strlen(keywords[i]) == n && !strncmp(s, keywords[i], n)) return 1;
    return 0;
}

/* Token text may carry raw control bytes (a string literal
   can hold ESC, BEL, CR); escape C0 controls and DEL as
   \xNN so printing tokens cannot drive the terminal. */
static void print_escaped(FILE *f, const char *s, size_t n) {
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c < 0x20 || c == 0x7f) fprintf(f, "\\x%02x", c);
        else fputc(c, f);
    }
}
static void emit(const char *kind, int l, int c, const char *s, size_t n) {
    printf("%s %d:%d ", kind, l, c);
    print_escaped(stdout, s, n);
    printf("\n");
}

int main(int argc, char **argv) {
    /* A closed pipe or a file-size limit is an IO error
       (exit 2 below), not a SIGPIPE/SIGXFSZ death with no
       diagnostic. */
    signal(SIGPIPE, SIG_IGN);
    signal(SIGXFSZ, SIG_IGN);
    if (argc != 2) { fprintf(stderr, "usage: lex <file>\n"); return 2; }
    FILE *f = fopen(argv[1], "rb");
    if (!f) { perror(argv[1]); return 2; }
    /* Read by looping, not fseek/ftell: pipes and other
       non-seekable inputs have no size to seek to (ftell fails
       with -1, which used to become malloc(0) followed by a
       SIZE_MAX fread), and a directory is a read error, not an
       empty file. Same approach as read_whole_file in ache.c. */
    size_t cap = 65536, sz = 0;
    char *buf = malloc(cap);
    if (!buf) { fclose(f); fprintf(stderr, "error: out of memory\n"); return 2; }
    for (;;) {
        if (sz + 32769 > cap) {
            cap *= 2;
            char *nb = realloc(buf, cap);
            if (!nb) { free(buf); fclose(f);
                       fprintf(stderr, "error: out of memory\n"); return 2; }
            buf = nb;
        }
        size_t r = fread(buf + sz, 1, 32768, f);
        sz += r;
        if (r < 32768) {
            if (ferror(f)) { perror(argv[1]); free(buf); fclose(f); return 2; }
            break;
        }
    }
    fclose(f); buf[sz] = 0; src = buf; len = sz;
    if (memchr(buf, 0, sz)) {
        fprintf(stderr, "error: NUL byte in %s\n", argv[1]);
        return 1;
    }

    while (peek()) {
        int c = peek();
        if (c==' '||c=='\t'||c=='\r'||c=='\n') { adv(); continue; }
        if (c=='/' && peek2()=='/') { while (peek() && peek()!='\n' && peek()!='\r') adv(); continue; }
        int l = line, cc = col; size_t start = pos;
        if (isalpha(c) || c=='_') {
            while (isalnum(peek()) || peek()=='_') adv();
            emit(is_keyword(src+start, pos-start) ? "KW" : "IDENT", l, cc, src+start, pos-start);
        } else if (isdigit(c)) {
            int isfloat = 0;
            while (isdigit(peek()) || peek()=='_') adv();
            if (peek()=='.' && isdigit(peek2())) { isfloat=1; adv(); while (isdigit(peek())) adv(); }
            emit(isfloat ? "FLOAT" : "INT", l, cc, src+start, pos-start);
        } else if (c=='"') {
            adv();
            while (peek() && peek()!='"') { if (peek()=='\\') adv(); if (peek()) adv(); }
            if (!peek()) { fprintf(stderr, "unterminated string at %d:%d\n", l, cc); return 1; }
            adv();
            emit("STRING", l, cc, src+start, pos-start);
        } else {
            char two[3] = {0,0,0};
            const char *ops2[] = {"==","!=","<=",">=","&&","||","->","=>","?.","..","+=","-=","*=","/=","%=",0};
            int matched = 0;
            if (peek2()) { two[0]=c; two[1]=peek2();
                for (int i=0; ops2[i]; i++) if (!strcmp(two, ops2[i])) matched=1; }
            if (matched) { adv(); adv(); }
            else if (strchr("(){}[],:;.=<>+-*/%!?|&", c)) adv();
            else { fprintf(stderr, "unexpected char '");
                   print_escaped(stderr, src + start, 1);
                   fprintf(stderr, "' at %d:%d\n", l, cc); return 1; }
            emit("OP", l, cc, src+start, pos-start);
        }
    }
    printf("EOF %d:%d\n", line, col);
    /* Output that could not be delivered (full disk, closed
       pipe) is not success: same rule as ache.c finish_stdout. */
    if (fflush(stdout) != 0 || ferror(stdout)) {
        fprintf(stderr, "stdout: write failed: %s\n",
                strerror(errno ? errno : EIO));
        return 2;
    }
    return 0;
}
