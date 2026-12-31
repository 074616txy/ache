/* Ache seed lexer (M1). Single file, no dependencies.
   Usage: lex <file.ache>   prints one token per line: KIND line:col text */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>

static const char *src;
static size_t pos, len;
static int line = 1, col = 1;

static int peek(void) { return pos < len ? (unsigned char)src[pos] : 0; }
static int peek2(void) { return pos + 1 < len ? (unsigned char)src[pos + 1] : 0; }
static int adv(void) {
    int c = peek();
    if (c) { pos++; if (c == '\n') { line++; col = 1; } else col++; }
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
    if (argc != 2) { fprintf(stderr, "usage: lex <file>\n"); return 2; }
    FILE *f = fopen(argv[1], "rb");
    if (!f) { perror(argv[1]); return 2; }
    fseek(f, 0, SEEK_END); long sz = ftell(f); fseek(f, 0, SEEK_SET);
    char *buf = malloc(sz + 1);
    if (fread(buf, 1, sz, f) != (size_t)sz) { fprintf(stderr, "read error\n"); return 2; }
    fclose(f); buf[sz] = 0; src = buf; len = sz;

    while (peek()) {
        int c = peek();
        if (c==' '||c=='\t'||c=='\r'||c=='\n') { adv(); continue; }
        if (c=='/' && peek2()=='/') { while (peek() && peek()!='\n') adv(); continue; }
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
            const char *ops2[] = {"==","!=","<=",">=","&&","||","->","=>","?.","..","+=","-=","*=","/=",0};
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
    return 0;
}
