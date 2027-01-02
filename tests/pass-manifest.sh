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
# host feature) but must still exist in source, and at
# runtime one of their listed SKIP prefixes must appear
# when the PASS line does not: a conditional group that
# silently does neither is a stub, not a skip. PASS
# lookups are anchored at line start (after indentation)
# so commenting a PASS line out does not satisfy them,
# and a shell PASS/SKIP echo carrying a redirection or a
# pipe fails: the echo override would still record it for
# the runtime check even though nothing reached stdout.
# Corpus counts ignore comment and fn-definition lines,
# so commenting an entry out (or adding a commented copy
# of a deleted one) cannot keep the count green. A bare
# write_file/append_file/write_bytes statement in an
# .ache wrapper fails too: an unchecked fixture write
# leaves stale input in place for the checks that follow.

# Identity of the suite's stdout when this file is
# sourced. The echo override records a PASS/SKIP line
# only while stdout is still that same destination, so
# a line printed into a pipe, a command substitution, or
# a redirected group/function call -- where it never
# reaches the suite's stdout -- is not recorded, and the
# runtime check then fails on the missing line. Where
# /proc is unavailable (stock macOS) the identity is
# empty and recording falls back to the static
# redirection/pipe ban alone.
# The pid is captured before the command substitution:
# inside it, fd 1 is the capture pipe, not the suite's
# stdout, and /proc/self would name the readlink process.
_pm_pid=${BASHPID:-$$}
_PASS_MANIFEST_STDOUT_ID=$(readlink /proc/$_pm_pid/fd/1 2>/dev/null || true)

# Record every PASS/SKIP line this shell prints to the
# suite's stdout. Only the first line of the first
# argument can be recorded: a multi-line blob echoed at
# once (captured subprocess output, say) must not forge
# the PASS lines embedded after its first line. Fixture
# writes that happen to start with PASS only add noise
# the runtime check ignores, since it requires listed
# lines, not exclusivity.
echo() {
    builtin echo "$@"
    if [ -n "${PASS_MANIFEST_LOG:-}" ]; then
        _pm_line=${1:-}
        _pm_line=${_pm_line%%$'\n'*}
        case "$_pm_line" in
            PASS*|SKIP*|ALL\ *\ PASS)
                if [ -n "$_PASS_MANIFEST_STDOUT_ID" ]; then
                    _pm_pid=${BASHPID:-$$}
                    if [ "$(readlink /proc/$_pm_pid/fd/1 2>/dev/null || true)" \
                         != "$_PASS_MANIFEST_STDOUT_ID" ]; then
                        return 0
                    fi
                fi
                printf '%s\n' "$_pm_line" >> "$PASS_MANIFEST_LOG" ;;
        esac
    fi
}

# _pm_present <log> <prefix>: a line in <log> equals
# <prefix> or continues it at a word boundary, so
# "PASS cryptoXYZ" does not satisfy "PASS crypto".
# Prefixes stored with a trailing "(" or ":" (a runtime
# value follows) accept any continuation.
_pm_present() {
    awk -v p="$2" '
        index($0, p) == 1 {
            rest = substr($0, length(p) + 1)
            last = substr(p, length(p), 1)
            if (rest == "" || last == "(" || last == ":" \
                || last == " " || rest !~ /^[A-Za-z0-9_-]/) {
                found = 1
            }
        }
        END { exit !found }' "$1"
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
    # The || clause keeps a final line with no trailing
    # newline from being silently skipped by read.
    while IFS="$(printf '\t')" read -r _pm_kind _pm_file _pm_a _pm_b \
            || [ -n "${_pm_kind:-}" ]; do
        case "$_pm_kind" in
            ''|'#'*) ;;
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
                if [ "$_pm_kind" = conditional ] && [ -z "${_pm_b:-}" ]; then
                    builtin echo "FAIL pass manifest: conditional '$_pm_a' lists no SKIP prefix"
                    _pm_fail=1
                fi
                ;;
            count)
                _pm_got=$(grep -E -- "$_pm_b" "$_pm_root/$_pm_file" \
                    | grep -cvE '^[[:space:]]*(//|#)|^[[:space:]]*fn ' \
                    || true)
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
        _pm_kind=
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
                    '^[[:space:]]*echo "(PASS|ALL|SKIP) [^"]*".*[>|]' \
                    "$_pm_root/$_pm_file" || true)
                if [ -n "$_pm_redir" ]; then
                    builtin echo "FAIL pass manifest: PASS/SKIP echo with redirection or pipe in $_pm_file (PASS/SKIP lines must reach stdout):"
                    printf '%s\n' "$_pm_redir"
                    _pm_fail=1
                fi
                ;;
            *.ache)
                _pm_bare=$(grep -nE \
                    '^[[:space:]]*(write_file|append_file|write_bytes)\(' \
                    "$_pm_root/$_pm_file" || true)
                if [ -n "$_pm_bare" ]; then
                    builtin echo "FAIL pass manifest: unchecked fixture write in $_pm_file (use write_or_fail):"
                    printf '%s\n' "$_pm_bare"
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
# must appear in <output-log>, by static prefix at a
# word boundary. A conditional line must appear as
# either its PASS prefix or one of its listed SKIP
# prefixes (fourth manifest field, |-separated). The
# final ALL ... PASS line is excluded: it is printed
# after this check, and the static check covers it.
pass_manifest_runtime() {
    _pm_root=$1
    _pm_want_file=$2
    _pm_log=$3
    _pm_fail=0
    while IFS="$(printf '\t')" read -r _pm_kind _pm_file _pm_a _pm_b \
            || [ -n "${_pm_kind:-}" ]; do
        if [ "$_pm_file" = "$_pm_want_file" ]; then
            case "$_pm_kind" in
                pass)
                    case "$_pm_a" in
                        ALL\ *) ;;
                        *)
                            if ! _pm_present "$_pm_log" "$_pm_a"; then
                                builtin echo "FAIL pass manifest: required line '$_pm_a' was not printed by $_pm_want_file"
                                _pm_fail=1
                            fi
                            ;;
                    esac
                    ;;
                conditional)
                    if ! _pm_present "$_pm_log" "$_pm_a"; then
                        _pm_ok=0
                        _pm_rest=${_pm_b:-}
                        while [ -n "$_pm_rest" ]; do
                            case "$_pm_rest" in
                                *'|'*)
                                    _pm_skip=${_pm_rest%%'|'*}
                                    _pm_rest=${_pm_rest#*'|'}
                                    ;;
                                *)
                                    _pm_skip=$_pm_rest
                                    _pm_rest=
                                    ;;
                            esac
                            if [ -n "$_pm_skip" ] && \
                               _pm_present "$_pm_log" "$_pm_skip"; then
                                _pm_ok=1
                            fi
                        done
                        if [ "$_pm_ok" -eq 0 ]; then
                            builtin echo "FAIL pass manifest: conditional line '$_pm_a' printed neither PASS nor a listed SKIP in $_pm_want_file"
                            _pm_fail=1
                        fi
                    fi
                    ;;
            esac
        fi
        _pm_kind=
    done < "$_pm_root/tests/pass-manifest.txt"
    [ "$_pm_fail" -eq 0 ] || return 1
    builtin echo "PASS pass manifest runtime check for $_pm_want_file"
}
