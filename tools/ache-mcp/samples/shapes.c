// Structs by value, switch with fallthrough.
#include <stdio.h>

struct Point { int x; int y; };
struct Rect { struct Point origin; int w; int h; };

int area(struct Rect r) { return r.w * r.h; }

const char *name(int code) {
    switch (code) {
        case 0: return "zero";
        case 1: return "one";
        case 2:
        case 3: return "small";
        default: return "other";
    }
}

int main(void) {
    struct Rect r = {{3, 4}, 5, 6};
    printf("origin=(%d,%d) w=%d h=%d area=%d\n",
           r.origin.x, r.origin.y, r.w, r.h, area(r));
    r.w += 1;
    printf("area2=%d\n", area(r));
    int codes[] = {0, 1, 2, 3, 4, -1};
    for (int i = 0; i < 6; i++) {
        printf("%d:%s\n", codes[i], name(codes[i]));
    }
    int fall = 0;
    switch (2) {
        case 1: fall += 1;
        case 2: fall += 10;
        case 3: fall += 100; break;
        default: fall += 1000;
    }
    printf("fall=%d\n", fall);
    return 0;
}
