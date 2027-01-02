// do-while, break/continue, ternary, globals, static local.
#include <stdio.h>

int counter = 0;
static int hidden = 10;

int next(void) {
    static int calls = 0;
    calls++;
    counter += 1;
    hidden += 2;
    return calls * 100 + counter;
}

int main(void) {
    int total = 0;
    for (int i = 1; i <= 20; i++) {
        if (i % 3 == 0) continue;
        if (i > 15) break;
        total += i;
    }
    printf("total=%d\n", total);
    int n = 0;
    do {
        n++;
    } while (n < 5);
    printf("n=%d %s\n", n, n == 5 ? "five" : "other");
    for (int i = 0; i < 3; i++) {
        printf("next=%d\n", next());
    }
    printf("counter=%d hidden=%d\n", counter, hidden);
    int odds = 0;
    int i = 0;
    while (i < 10) {
        i++;
        if (i % 2 == 0) continue;
        odds += i;
    }
    printf("odds=%d\n", odds);
    return 0;
}
