# PASS manifest guard, sourced by tests/run.sh and
# tests/native.sh. A deleted PASS group must fail loudly
# instead of silently shrinking the suite: the static check
# requires every PASS line in tests/pass-manifest.txt to
# still exist in its source (and no unlisted PASS line to
# appear), and every corpus count to match exactly. The
# runtime check requires every required PASS line to have
# actually been printed, so a group whose checks were
# stubbed out or skipped by accident is caught too.
# Conditional lines may SKIP at runtime (missing tool or
# host feature) but must still exist in source. PASS
# lookups are anchored at line start (after indentation)
# so commenting a PASS line out does not satisfy them,
# and a shell PASS echo carrying a redirection fails:
# the echo override would still record it for the runtime
# check even though nothing reached stdout.

# Record every PASS line this shell prints. Only the first
# argument can be a PASS line; fixture writes that happen
# to start with PASS only add noise the runtime check
# ignores, since it requires listed lines, not exclusivity.
echo() {
    builtin echo "$@"
    if [ -n "${PASS_MANIFEST_LOG:-}" ]; then
        case "${1:-}" in
            PASS*|ALL\ *\ PASS)
                printf '%s\n' "$1" >> "$PASS_MANIFEST_LOG" ;;
        esac
    fi
}

# pass_manifest_static <repo-root>
pass_manifest_static() {
    _pm_root=$1
    _pm_manifest="$_pm_root/tests/pass-manifest.txt"
    _pm_fail=0
    if [ ! -f "$_pm_manifest" ]; then
        builtin echo "FAIL pass manifest missing: $_pm_manifest"
        return 1
    fi
    while IFS="$(printf '\t')" read -r _pm_kind _pm_file _pm_a _pm_b; do
        case "$_pm_kind" in
            ''|'#'*) continue ;;
            pass|conditional)
                _pm_esc=$(printf '%s' "$_pm_a" \
                    | sed -E 's/[][\\.^$*+?(){}|]/\\&/g')
                case "$_pm_file" in
                    *.ache)
                        _pm_needle="^[[:space:]]*(print|pass)\\(\"$_pm_esc" ;;
                    *)
                        _pm_needle="^[[:space:]]*echo \"$_pm_esc" ;;
                esac
                if ! grep -Eq -- "$_pm_needle" "$_pm_root/$_pm_file"; then
                    builtin echo "FAIL pass manifest: '$_pm_a' no longer in $_pm_file (group deleted? update tests/pass-manifest.txt in the same commit)"
                    _pm_fail=1
                fi
                ;;
            count)
                _pm_got=$(grep -cE -- "$_pm_b" "$_pm_root/$_pm_file" || true)
                if [ "$_pm_got" != "$_pm_a" ]; then
                    builtin echo "FAIL pass manifest: corpus '$_pm_b' in $_pm_file has $_pm_got lines, manifest says $_pm_a (entry added or deleted? update tests/pass-manifest.txt in the same commit)"
                    _pm_fail=1
                fi
                ;;
            *)
                builtin echo "FAIL pass manifest: unknown kind '$_pm_kind'"
                _pm_fail=1
                ;;
        esac
    done < "$_pm_manifest"
    # Reverse direction: a PASS line added to a wrapper
    # without a manifest entry would not be guarded, so
    # require the manifest to list it. Dynamic lines are
    # compared by their static prefix, as stored.
    for _pm_file in tests/run.sh tests/native.sh \
            tests/run.ache tests/native.ache \
            tests/platform-real.ache; do
        _pm_found=$(grep -hoE '^[[:space:]]*(echo|print\(|pass\() ?"(PASS|ALL) [^"]*' \
            "$_pm_root/$_pm_file" \
            | sed -E 's/^[[:space:]]*(echo|print\(|pass\() ?"//; s/\$.*//; s/ +$//' \
            | sort -u)
        case "$_pm_file" in
            *.sh)
                _pm_redir=$(grep -nE \
                    '^[[:space:]]*echo "(PASS|ALL) [^"]*".*>' \
                    "$_pm_root/$_pm_file" || true)
                if [ -n "$_pm_redir" ]; then
                    builtin echo "FAIL pass manifest: PASS echo with redirection in $_pm_file (PASS lines must reach stdout):"
                    printf '%s\n' "$_pm_redir"
                    _pm_fail=1
                fi
                ;;
        esac
        _pm_listed=$(awk -F '\t' -v f="$_pm_file" \
            '($1 == "pass" || $1 == "conditional") && $2 == f { print $3 }' \
            "$_pm_manifest" | sort -u)
        if [ "$_pm_found" != "$_pm_listed" ]; then
            builtin echo "FAIL pass manifest: PASS lines in $_pm_file differ from tests/pass-manifest.txt:"
            diff <(printf '%s\n' "$_pm_listed") \
                 <(printf '%s\n' "$_pm_found") || true
            _pm_fail=1
        fi
    done
    [ "$_pm_fail" -eq 0 ] || return 1
    builtin echo "PASS pass manifest static check"
}

# pass_manifest_runtime <repo-root> <file> <output-log>
# Every required (non-conditional) PASS line for <file>
# must appear in <output-log>, by static prefix. The
# final ALL ... PASS line is excluded: it is printed
# after this check, and the static check covers it.
pass_manifest_runtime() {
    _pm_root=$1
    _pm_want_file=$2
    _pm_log=$3
    _pm_fail=0
    while IFS="$(printf '\t')" read -r _pm_kind _pm_file _pm_a _pm_b; do
        [ "$_pm_kind" = pass ] || continue
        [ "$_pm_file" = "$_pm_want_file" ] || continue
        case "$_pm_a" in ALL\ *) continue ;; esac
        if ! awk -v p="$_pm_a" 'index($0, p) == 1 { found = 1 }
                END { exit !found }' "$_pm_log"; then
            builtin echo "FAIL pass manifest: required line '$_pm_a' was not printed by $_pm_want_file"
            _pm_fail=1
        fi
    done < "$_pm_root/tests/pass-manifest.txt"
    [ "$_pm_fail" -eq 0 ] || return 1
    builtin echo "PASS pass manifest runtime check for $_pm_want_file"
}
