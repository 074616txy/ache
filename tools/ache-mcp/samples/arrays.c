// Fixed arrays, nested loops, sizeof.
#include <stdio.h>

int main(void) {
    int a[] = {5, 2, 9, 1, 7, 2, 8};
    int n = (int)(sizeof(a) / sizeof(a[0]));
    for (int i = 0; i < n; i++) {
        for (int j = 0; j + 1 < n - i; j++) {
            if (a[j] > a[j + 1]) {
                int t = a[j];
                a[j] = a[j + 1];
                a[j + 1] = t;
            }
        }
    }
    for (int i = 0; i < n; i++) {
        if (i) printf(" ");
        printf("%d", a[i]);
    }
    printf("\n");
    int sum = 0;
    for (int i = 0; i < n; i++) sum += a[i];
    printf("sum=%d min=%d max=%d\n", sum, a[0], a[n - 1]);
    return 0;
}
