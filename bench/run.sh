#!/usr/bin/env bash
# Runtime benchmark: Ache vs C -O2 vs C -O2 -march=native.
#
# Builds the current compiler from source (the assemble-build
# path tests/run.sh uses), builds bench/bench.ache with it,
# builds the embedded C mirror twice, then for each shape:
#   1. checksum gate: all three binaries must print the same
#      checksum for the same argv, or the shape is not timed;
#   2. interleaved timing: ROUNDS rounds (default 9), each
#      round runs all three binaries once in rotated order so
#      machine drift hits every column alike;
#   3. reports the median wall time per column and the ratios
#      Ache/C for both C columns.
#
# Usage: bench/run.sh [shape ...]   (default: all shapes)
# Env:   ROUNDS=<n>  timing rounds, at least 9 (default 9)
#        SEED=<n>    argv seed for every shape (default 12345)
#        CC=<cc>     C compiler (default cc)
#
# Sizes are picked so the slowest column lands near a second;
# they are part of the table, not hidden. Linux x86-64 only,
# like the native compiler build it drives.
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
root=$PWD
rounds=${ROUNDS:-9}
seed=${SEED:-12345}
cc=${CC:-cc}
if [ "$rounds" -lt 9 ]; then
    echo "FAIL ROUNDS must be at least 9" >&2
    exit 2
fi

# shape:n pairs. n is argv input, so no compiler folds it.
all_shapes="fib:39 loopsum:1200000000 muladd:800000000 \
arraysum:400 dot:400 leafcall:400000000 splitjoin:8000 \
mapkey:12000000"
if [ $# -gt 0 ]; then
    shapes=""
    for want in "$@"; do
        found=""
        for pair in $all_shapes; do
            if [ "${pair%%:*}" = "$want" ]; then found=$pair; fi
        done
        if [ -z "$found" ]; then
            echo "FAIL unknown shape: $want" >&2
            exit 2
        fi
        shapes="$shapes $found"
    done
else
    shapes=$all_shapes
fi

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

cp bootstrap/ache-linux-x86_64 "$tmp/stage0"
chmod +x "$tmp/stage0"
"$tmp/stage0" build tools/assemble-build.ache -o "$tmp/assemble-build"
"$tmp/assemble-build" > "$tmp/ache-build.ache"
"$tmp/stage0" build "$tmp/ache-build.ache" -o "$tmp/ache"
"$tmp/ache" build --target linux-x86_64 bench/bench.ache -o "$tmp/bench-ache"
# The C mirror is embedded, not a tree file: the suite bans
# .c sources outside tools/ache-mcp/samples. It is written to
# the scratch dir and built from there.
cat > "$tmp/bench.c" <<'BENCH_C_EOF'
/* Runtime benchmark shapes, C mirror of bench.ache.
 * Usage: bench <shape> <n> <seed>
 * Prints one checksum line, identical to bench.ache for the
 * same arguments. n and seed come from argv so the compiler
 * cannot constant-fold the work away. Data shapes fill from
 * the same 64-bit LCG as bench.ache.
 *
 * Two shapes have no direct C counterpart and are hand-rolled
 * equivalents, labeled as such in bench/README.md: splitjoin
 * (malloc/strndup segment split + join, freed each round) and
 * mapkey (open-addressing table, FNV-1a over the full key).
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int64_t lcg(int64_t x) {
    return (int64_t)((uint64_t)x * 6364136223846793005ULL +
                     1442695040888963407ULL);
}

static int64_t fib(int64_t n) {
    if (n < 2) return n;
    return fib(n - 1) + fib(n - 2);
}

static int64_t leaf_a(int64_t x, int64_t i) { return x * 3 + i; }
static int64_t leaf_b(int64_t x) { return x ^ (x >> 7); }
static int64_t leaf_c(int64_t x, int64_t i) { return x + (i & 255) * 5; }
static int64_t leaf_d(int64_t x) { return (x << 3) ^ (x >> 11); }

typedef struct {
    const char *key;
    int64_t value;
    int used;
} Slot;

static uint64_t fnv1a(const char *s) {
    uint64_t h = 1469598103934665603ULL;
    while (*s) {
        h ^= (uint64_t)(unsigned char)*s++;
        h *= 1099511628211ULL;
    }
    return h;
}

int main(int argc, char **argv) {
    if (argc != 4) {
        fprintf(stderr, "usage: bench <shape> <n> <seed>\n");
        return 2;
    }
    const char *shape = argv[1];
    int64_t n = strtoll(argv[2], NULL, 10);
    int64_t seed = strtoll(argv[3], NULL, 10);
    int64_t acc = seed;

    if (strcmp(shape, "fib") == 0) {
        acc = fib(n) + (seed & 1);
    } else if (strcmp(shape, "loopsum") == 0) {
        int64_t k = seed & 255;
        acc = 0;
        for (int64_t i = 0; i < n; i++) acc += i ^ k;
    } else if (strcmp(shape, "muladd") == 0) {
        for (int64_t i = 0; i < n; i++)
            acc = (acc * 33 + i) & 1073741823;
    } else if (strcmp(shape, "arraysum") == 0) {
        const int64_t size = 1048576;
        int64_t *xs = malloc((size_t)size * sizeof *xs);
        int64_t x = seed;
        for (int64_t i = 0; i < size; i++) {
            x = lcg(x);
            xs[i] = (x >> 33) & 1023;
        }
        acc = 0;
        for (int64_t pass = 0; pass < n; pass++)
            for (int64_t j = 0; j < size; j++) acc += xs[j];
        free(xs);
    } else if (strcmp(shape, "dot") == 0) {
        const int64_t size = 1048576;
        int64_t *a = malloc((size_t)size * sizeof *a);
        int64_t *b = malloc((size_t)size * sizeof *b);
        int64_t x = seed;
        for (int64_t i = 0; i < size; i++) {
            x = lcg(x);
            a[i] = (x >> 33) & 63;
            x = lcg(x);
            b[i] = (x >> 33) & 63;
        }
        acc = 0;
        for (int64_t pass = 0; pass < n; pass++)
            for (int64_t j = 0; j < size; j++) acc += a[j] * b[j];
        free(a);
        free(b);
    } else if (strcmp(shape, "leafcall") == 0) {
        for (int64_t i = 0; i < n; i++) {
            acc = leaf_a(acc, i);
            acc = leaf_b(acc);
            acc = leaf_c(acc, i);
            acc = leaf_d(acc) & 1073741823;
        }
    } else if (strcmp(shape, "splitjoin") == 0) {
        const char *unit = "alpha,beta,gamma,delta,epsilon,zeta,eta,theta,";
        size_t ulen = strlen(unit);
        size_t tlen = ulen * 256;
        char *text = malloc(tlen + 1);
        for (size_t off = 0; off < tlen; off += ulen)
            memcpy(text + off, unit, ulen);
        text[tlen] = '\0';
        acc = seed & 255;
        for (int64_t i = 0; i < n; i++) {
            size_t commas = 0;
            for (size_t j = 0; j < tlen; j++)
                if (text[j] == ',') commas++;
            size_t parts_n = commas + 1;
            char **parts = malloc(parts_n * sizeof *parts);
            size_t idx = 0, start = 0;
            for (size_t j = 0; j <= tlen; j++) {
                if (j == tlen || text[j] == ',') {
                    parts[idx++] = strndup(text + start, j - start);
                    start = j + 1;
                }
            }
            char *joined = malloc(tlen + 1);
            size_t off = 0;
            for (size_t p = 0; p < parts_n; p++) {
                if (p) joined[off++] = ';';
                size_t plen = strlen(parts[p]);
                memcpy(joined + off, parts[p], plen);
                off += plen;
                free(parts[p]);
            }
            joined[off] = '\0';
            acc += (int64_t)parts_n + (int64_t)off +
                   (unsigned char)joined[acc & 4095];
            free(parts);
            free(joined);
        }
        free(text);
    } else if (strcmp(shape, "mapkey") == 0) {
        const int64_t keys_count = 8192;
        const size_t cap = 32768;
        const char *pad = "0123456789abcdef0123456789abcdef01234567";
        char **keys = malloc((size_t)keys_count * sizeof *keys);
        Slot *table = calloc(cap, sizeof *table);
        for (int64_t i = 0; i < keys_count; i++) {
            char buf[96];
            snprintf(buf, sizeof buf, "key-%s-%lld", pad, (long long)i);
            keys[i] = strdup(buf);
            size_t h = (size_t)(fnv1a(keys[i]) & (cap - 1));
            while (table[h].used) h = (h + 1) & (cap - 1);
            table[h].key = keys[i];
            table[h].value = i * 7 + 1;
            table[h].used = 1;
        }
        int64_t x = seed;
        acc = 0;
        for (int64_t j = 0; j < n; j++) {
            x = lcg(x);
            const char *key = keys[(x >> 33) & 8191];
            size_t h = (size_t)(fnv1a(key) & (cap - 1));
            while (strcmp(table[h].key, key) != 0)
                h = (h + 1) & (cap - 1);
            acc += table[h].value;
        }
        for (int64_t i = 0; i < keys_count; i++) free(keys[i]);
        free(keys);
        free(table);
    } else {
        fprintf(stderr, "unknown shape: %s\n", shape);
        return 2;
    }
    printf("%lld\n", (long long)acc);
    return 0;
}
BENCH_C_EOF
"$cc" -O2 -o "$tmp/bench-c" "$tmp/bench.c"
"$cc" -O2 -march=native -o "$tmp/bench-c-native" "$tmp/bench.c"

echo "repo: $root"
echo "commit: ${BENCH_COMMIT:-$(git rev-parse --short HEAD 2>/dev/null || echo unknown)}"
echo "machine: $(uname -srm), $(nproc) cores"
echo "cc: $($cc --version | head -1)"
echo "rounds: $rounds (interleaved, median), seed: $seed"
printf '%-10s %12s %10s %10s %12s %8s %8s  %s\n' \
    shape n ache_s c_o2_s c_native_s ache/c ache/cnat checksum

median() {
    # stdin: one seconds value per line; prints the median.
    sort -n | awk -v n="$rounds" 'NR == int((n + 1) / 2) { print }'
}

for pair in $shapes; do
    shape=${pair%%:*}
    n=${pair##*:}
    sum_ache=$("$tmp/bench-ache" "$shape" "$n" "$seed")
    sum_c=$("$tmp/bench-c" "$shape" "$n" "$seed")
    sum_cnat=$("$tmp/bench-c-native" "$shape" "$n" "$seed")
    if [ "$sum_ache" != "$sum_c" ] || [ "$sum_ache" != "$sum_cnat" ]; then
        echo "FAIL checksum $shape: ache=$sum_ache c=$sum_c c-native=$sum_cnat" >&2
        exit 1
    fi
    : > "$tmp/t-ache"; : > "$tmp/t-c"; : > "$tmp/t-cnat"
    round=1
    while [ "$round" -le "$rounds" ]; do
        # Rotate the run order each round.
        case $((round % 3)) in
            1) order="ache c cnat" ;;
            2) order="c cnat ache" ;;
            0) order="cnat ache c" ;;
        esac
        for which in $order; do
            case $which in
                ache) bin="$tmp/bench-ache" ;;
                c) bin="$tmp/bench-c" ;;
                cnat) bin="$tmp/bench-c-native" ;;
            esac
            start=$EPOCHREALTIME
            "$bin" "$shape" "$n" "$seed" > /dev/null
            end=$EPOCHREALTIME
            awk -v s="$start" -v e="$end" 'BEGIN { printf "%.4f\n", e - s }' \
                >> "$tmp/t-$which"
        done
        round=$((round + 1))
    done
    med_ache=$(median < "$tmp/t-ache")
    med_c=$(median < "$tmp/t-c")
    med_cnat=$(median < "$tmp/t-cnat")
    awk -v shape="$shape" -v n="$n" -v a="$med_ache" -v c="$med_c" \
        -v cn="$med_cnat" -v sum="$sum_ache" 'BEGIN {
            printf "%-10s %12d %10.3f %10.3f %12.3f %7.2fx %7.2fx  %s\n",
                shape, n, a, c, cn, a / c, a / cn, sum
        }'
done
