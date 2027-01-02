#!/usr/bin/env bash
# Historical bootstrap rebuild: the frozen seed from
# bootstrap/manifest.toml, through every bridge revision in
# order, must rebuild the current native compiler, and the
# result must be byte-identical to the daily build path
# (current seed building the current sources). This is the
# cross-version leg tests/native.sh does not cover: native.sh
# proves the current compiler is a fixed point, this proves
# the chain from the frozen historical seed still reaches it.
# Linux x86-64 only, and it needs the historical revisions in
# the local git history (a full clone, not a shallow one).
if [ -n "${ACHE_REQUIRE_SANITIZE:-}" ]; then echo "FAIL sanitizer required but C seed sources are gone"; exit 1; fi
set -euo pipefail
case ${TMPDIR:-} in
    ''|/*) ;;
    *) TMPDIR=$PWD/$TMPDIR ;;
esac
cd -- "$(dirname -- "$0")/.."
root=$PWD
if [[ $(uname -s) != Linux || $(uname -m) != x86_64 ]]; then
    echo "SKIP bootstrap: Linux x86-64 required"
    exit 0
fi
manifest=bootstrap/manifest.toml
[[ -f $manifest ]]
# The manifest is the contract; read the pinned revisions from
# it rather than duplicating them here, so the two cannot drift.
frozen_rev=$(sed -n 's/^frozen_seed_rev = "\([0-9a-f]*\)"$/\1/p' "$manifest")
frozen_file=$(sed -n 's/^frozen_seed_file = "\([^"]*\)"$/\1/p' "$manifest")
minimum_rev=$(sed -n 's/^minimum_direct_rev = "\([0-9a-f]*\)"$/\1/p' "$manifest")
stage0_file=$(sed -n 's/^stage0_file = "\([^"]*\)"$/\1/p' "$manifest")
stage0_sha256=$(sed -n 's/^stage0_sha256 = "\([0-9a-f]*\)"$/\1/p' "$manifest")
stage0_source_rev=$(sed -n 's/^stage0_source_rev = "\([0-9a-f]*\)"$/\1/p' "$manifest")
mapfile -t bridges < <(sed -n '/^bridges = \[/,/^\]/p' "$manifest" |
    sed -n 's/^ *"//; s/",\?$//p' | grep -E '^[0-9a-f]{40}$')
[[ $frozen_rev =~ ^[0-9a-f]{40}$ ]]
[[ $minimum_rev =~ ^[0-9a-f]{40}$ ]]
[[ -n $frozen_file ]]
[[ $stage0_sha256 =~ ^[0-9a-f]{64}$ ]]
[[ $stage0_source_rev =~ ^[0-9a-f]{40}$ ]]
# Verify the pinned stage0 bytes before executing them.
[[ -f $stage0_file ]]
actual_stage0=$(sha256sum "$stage0_file" | awk '{print $1}')
if [[ $actual_stage0 != "$stage0_sha256" ]]; then
    echo "FAIL bootstrap: stage0 hash mismatch" >&2
    echo "manifest $stage0_sha256, actual $actual_stage0" >&2
    exit 1
fi
echo "PASS bootstrap stage0 hash verified"
# A missing historical revision is a failure, not a skip: the
# whole point is that the chain stays rebuildable. Shallow
# clones must fetch the pinned revisions first.
for rev in "$frozen_rev" "$minimum_rev" "$stage0_source_rev" "${bridges[@]}"; do
    if ! git cat-file -e "$rev^{commit}" 2>/dev/null; then
        echo "FAIL bootstrap: revision $rev not in local history" >&2
        echo "fetch it (full clone) before running tests/bootstrap.sh" >&2
        exit 1
    fi
done
tmp=$(mktemp -d)
tmp=$(cd -- "$tmp" && pwd)
trap 'rc=$?; rm -rf -- "$tmp" || true; exit "$rc"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
w=$tmp/work
mkdir "$w"
# Assemble the native compiler program from one revision's
# sources, with the same marker recipe tests/native.sh uses
# for the current tree. A bridge whose sources no longer fit
# this recipe needs a manifest format change, not a silent
# special case here.
assemble_rev() {
    local rev=$1 out=$2
    local d=$tmp/src-$rev
    mkdir -p "$d/compiler/native"
    local f
    for f in compiler/check.ache compiler/elf.ache \
             compiler/native/lower.ache compiler/native/cli.ache; do
        git -C "$root" show "$rev:$f" >"$d/$f"
    done
    # Revisions after the C seed ship the module loader and
    # CLI driver; older bridges still end in cli.ache.
    if git -C "$root" cat-file -e "$rev:compiler/module.ache" 2>/dev/null &&
       git -C "$root" cat-file -e "$rev:compiler/driver.ache" 2>/dev/null; then
        git -C "$root" show "$rev:compiler/module.ache" >"$d/compiler/module.ache"
        git -C "$root" show "$rev:compiler/driver.ache" >"$d/compiler/driver.ache"
    fi
    assemble_dir "$d" "$out"
}
assemble_dir() {
    local d=$1 out=$2
    [[ $(grep -cx '// ---- native compiler entry' \
          "$d/compiler/native/lower.ache") == 1 ]]
    [[ $(grep -c '^let mut bytes' "$d/compiler/elf.ache") == 1 ]]
    [[ $(grep -c '^// ---- the demo program' \
          "$d/compiler/elf.ache") == 1 ]]
    [[ $(grep -c '^// ---- ELF writer' "$d/compiler/elf.ache") == 1 ]]
    {
        awk '/^fn main\(\)/{exit} {print}' "$d/compiler/check.ache"
        awk '/^let mut bytes/{on=1} /^\/\/ ---- the demo program/{on=0} on' \
            "$d/compiler/elf.ache"
        awk '/^\/\/ ---- ELF writer/{on=1} /^fn main\(\)/{on=0} on' \
            "$d/compiler/elf.ache"
        awk '/^\/\/ ---- native compiler entry$/{exit} {print}' \
            "$d/compiler/native/lower.ache"
        # Current sources ship the module loader and CLI driver.
        # Historical bridge revisions still end in cli.ache.
        if [[ -f $d/compiler/module.ache && -f $d/compiler/driver.ache ]]; then
            cat "$d/compiler/module.ache" "$d/compiler/driver.ache"
        else
            cat "$d/compiler/native/cli.ache"
        fi
    } >"$out"
    [[ $(grep -c '^fn main()' "$out") == 1 ]]
}
# Stage 0: the frozen seed alone. No hand-written C compiler
# is involved; the frozen generated C is compiled as the
# native compiler directly.
git show "$frozen_rev:$frozen_file" >"$tmp/frozen_native_build.c"
cc -O1 -Dache_native_main=main "$tmp/frozen_native_build.c" -o "$tmp/stage0"
# Current sources come from the working tree, so an uncommitted
# compiler change that breaks the chain fails here, before it
# lands.
assemble_dir "$root" "$w/native-current.ache"
cd "$w"
# Informational: whether the frozen seed still builds the
# current sources in one step. It does not today (array-typed
# parameters landed after it), which is why bridges exist;
# either outcome is fine as long as the chain below works.
if timeout 60 ./../stage0 build native-current.ache -o direct.bin \
        2>"$tmp/direct.err"; then
    echo "bootstrap: frozen seed builds current sources directly"
else
    echo "bootstrap: frozen seed cannot build current sources" \
         "directly (expected; bridges required):"
    sed 's/^/bootstrap:   /' "$tmp/direct.err"
fi
# Walk the bridges in order. After stage 0, every build runs
# with an empty environment and no PATH, so no C toolchain
# can leak into the chain.
prev=$tmp/stage0
stage=0
for rev in "${bridges[@]}"; do
    stage=$((stage + 1))
    assemble_rev "$rev" "$w/native-bridge-$stage.ache"
    timeout 60 env -i PATH=/none "$prev" build \
        "native-bridge-$stage.ache" -o "bridge-$stage.bin"
    chmod 700 "bridge-$stage.bin"
    prev=$w/bridge-$stage.bin
    echo "bootstrap: bridge $stage ($rev) built"
done
# The last bridge builds the current sources. Its code
# generation may differ from the current compiler's, so
# iterate self-builds until two consecutive generations are
# byte-identical (the fixed point), with a hard cap.
timeout 60 env -i PATH=/none "$prev" build native-current.ache -o gen-1.bin
chmod 700 gen-1.bin
gen=1
while (( gen < 5 )); do
    timeout 60 env -i PATH=/none "./gen-$gen.bin" build \
        native-current.ache -o "gen-$((gen + 1)).bin"
    chmod 700 "gen-$((gen + 1)).bin"
    if cmp -s "gen-$gen.bin" "gen-$((gen + 1)).bin"; then
        break
    fi
    gen=$((gen + 1))
done
if ! cmp -s "gen-$gen.bin" "gen-$((gen + 1)).bin"; then
    echo "FAIL bootstrap: no fixed point within 5 generations" >&2
    exit 1
fi
echo "PASS bootstrap fixed point: generations $gen and $((gen + 1)) identical"
# Daily path: the pinned stage0 compiler builds the same
# current sources. The two paths must agree byte for byte; a
# fixed point alone does not prove the historical chain and
# the daily path produce the same compiler.
cp "$root/$stage0_file" "$tmp/seed"
chmod 755 "$tmp/seed"
timeout 60 env -i PATH=/none "$tmp/seed" build native-current.ache \
    -o daily.bin
[[ ! daily.bin -ef "gen-$gen.bin" ]]
cmp daily.bin "gen-$gen.bin"
sha256sum "gen-$gen.bin" daily.bin
echo "PASS bootstrap historical rebuild: frozen seed chain" \
     "reaches the current compiler byte for byte"
# Provenance: stage0 must be a fixed point of its claimed
# source revision, not just a hash that matches the manifest.
assemble_rev "$stage0_source_rev" "$tmp/native-stage0src.ache"
timeout 60 env -i PATH=/none "$tmp/seed" build "$tmp/native-stage0src.ache" -o stage0-rebuilt.bin
cmp stage0-rebuilt.bin "$root/$stage0_file"
echo "PASS bootstrap stage0 provenance: source rev rebuilds stage0"
# The rebuilt compiler actually works.
cp "$root/examples/hello.ache" hello.ache
timeout 60 env -i PATH=/none "./gen-$gen.bin" build hello.ache -o hello.bin
timeout 30 env -i PATH=/none ./hello.bin >"$tmp/actual.out"
cmp "$tmp/actual.out" "$root/tests/hello.expected"
echo "ALL BOOTSTRAP TESTS PASS"
