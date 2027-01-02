// Integer widths, bitwise ops, atoi, enum, macros.
#include <stdio.h>
#include <stdlib.h>

#define LIMIT 50

enum Color { RED = 1, GREEN = 2, BLUE = 4 };

int is_prime(int n) {
    if (n < 2) return 0;
    for (int i = 2; i * i <= n; i++) {
        if (n % i == 0) return 0;
    }
    return 1;
}

int main(void) {
    int count = 0;
    int sum = 0;
    for (int i = 2; i < LIMIT; i++) {
        if (is_prime(i)) {
            count++;
            sum += i;
        }
    }
    printf("primes=%d sum=%d\n", count, sum);
    unsigned int u = 4294967295u;
    printf("u=%u u+1=%u\n", u, u + 1);
    int big = 2000000000;
    printf("wrap=%d\n", big + big);
    printf("bits=%d %x %o\n", (1 << 10) + (255 & 15), 255, 8);
    printf("atoi=%d atof=%.2f\n", atoi("  -42x"), atof("2.5e2"));
    printf("color=%d\n", RED | BLUE);
    long long fact = 1;
    for (int i = 1; i <= 20; i++) fact *= i;
    printf("fact=%lld\n", fact);
    return 0;
}
