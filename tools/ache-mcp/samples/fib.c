// Recursion, loops, printf.
#include <stdio.h>

int fib(int n) {
    if (n < 2) return n;
    return fib(n - 1) + fib(n - 2);
}

long long euclid(long long a, long long b) {
    while (b != 0) {
        long long t = b;
        b = a % b;
        a = t;
    }
    return a;
}

int main(void) {
    for (int i = 0; i <= 10; i++) {
        printf("fib(%d)=%d\n", i, fib(i));
    }
    printf("euclid=%lld\n", euclid(1071, 462));
    printf("%d %d\n", -7 / 2, -7 % 2);
    return 0;
}
