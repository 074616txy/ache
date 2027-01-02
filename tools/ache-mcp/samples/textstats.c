// char buffers and string.h.
#include <stdio.h>
#include <string.h>
#include <ctype.h>

int main(void) {
    char buf[64];
    const char *s = "ache";
    strcpy(buf, s);
    strcat(buf, "-lang");
    printf("%s len=%zu\n", buf, strlen(buf));
    printf("upper:");
    for (int i = 0; buf[i]; i++) {
        putchar(toupper(buf[i]));
    }
    printf("\n");
    printf("cmp=%d\n", strcmp("abc", "abd") < 0 ? -1 : 1);
    if (strchr(buf, '-') != NULL) {
        printf("find=%s\n", strchr(buf, '-'));
    }
    char words[64] = "the quick brown fox";
    int count = 1;
    for (int i = 0; words[i]; i++) {
        if (words[i] == ' ') count++;
    }
    printf("%d words\n", count);
    return 0;
}
