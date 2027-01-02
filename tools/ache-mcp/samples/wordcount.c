// String arrays, strcmp ordering, snprintf.
#include <stdio.h>
#include <string.h>

int main(void) {
    const char *words[] = {"pear", "fig", "banana", "fig", "pear", "pear"};
    int n = 6;
    for (int i = 0; i < n; i++) {
        for (int j = 0; j + 1 < n - i; j++) {
            if (strcmp(words[j], words[j + 1]) > 0) {
                const char *t = words[j];
                words[j] = words[j + 1];
                words[j + 1] = t;
            }
        }
    }
    int i = 0;
    while (i < n) {
        int j = i;
        while (j < n && strcmp(words[j], words[i]) == 0) j++;
        printf("%s %d\n", words[i], j - i);
        i = j;
    }
    char line[64];
    int written = snprintf(line, sizeof(line), "%d distinct, %d total", 3, n);
    printf("%s (%d)\n", line, written);
    return 0;
}
