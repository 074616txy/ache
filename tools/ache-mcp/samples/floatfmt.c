// double arithmetic and printf float formatting.
#include <stdio.h>
#include <math.h>

int main(void) {
    double pi = 3.141592653589793;
    printf("pi=%.2f\n", pi);
    printf("pi=%.6f\n", pi);
    printf("sum=%.3f prod=%.3f div=%.3f\n",
           1.25 + 2.5, 1.25 * 2.5, 7.0 / 2.0);
    printf("neg=%.2f zero=%.2f big=%.1e\n", -0.126, 0.0, 12345.678);
    printf("width=[%8.2f] left=[%-8.2f]\n", 3.14, 3.14);
    printf("g=%g %g %g\n", 0.1, 1000000.0, 1.0 / 3.0);
    printf("sqrt=%.6f floor=%.0f ceil=%.0f\n",
           sqrt(2.0), floor(2.7), ceil(2.1));
    printf("round=%.2f %.0f %.0f\n", 2.675, 2.5, 3.5);
    return 0;
}
