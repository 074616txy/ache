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
# Each listed PASS line must occur exactly once in its
# source: a second copy printed unconditionally would
# keep the runtime check green after the group's own
# checks were deleted. SKIP lines are inventoried the
# same way (skip entries plus conditional SKIP prefixes):
# a stray SKIP echo could otherwise satisfy a conditional
# group whose checks were stubbed out, and deleting a
# sub-check's SKIP line would shrink coverage silently.
# Shell sources are read with heredoc bodies removed, so
# a PASS, SKIP or corpus line inside a fixture heredoc
# counts for nothing. The manifest's hash is pinned by
# the static check and re-verified at runtime, so a
# mid-run write that shrinks the manifest cannot turn
# the runtime check green. A PASS/SKIP echo ending in a
# line continuation fails too: the pipe or redirection
# it hides on the next line is exactly what the ban
# above exists to catch, and without /proc the echo
# override cannot tell the line never reached stdout.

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

# Hash of the manifest as the static check saw it. The
# runtime check re-reads the file, so without this pin a
# write during the run (a buggy fixture, a stray redirect)
# could delete the very lines the runtime check is about
# to require. Empty when runtime runs without static.
_PASS_MANIFEST_HASH=
_pm_hash() {
    if command -v sha256sum > /dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    elif command -v shasum > /dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    else
        cksum "$1" | awk '{print $1 "-" $2}'
    fi
}

# Print a shell source with heredoc bodies removed. A
# fixture heredoc is data the suite writes, not code it
# runs: a PASS echo, SKIP echo or corpus call spelled
# inside one must not satisfy the checks below. Delimiters
# in these wrappers are uppercase words (EOF, PYEOF);
# requiring that shape keeps shift expressions in fixture
# strings (1 << bits) from opening a phantom heredoc.
_pm_strip_heredocs() {
    awk '
        heredoc != "" {
            line = $0
            sub(/^[ \t]+/, "", line)
            if (line == heredoc) heredoc = ""
            next
        }
        {
            print
            if (match($0, /<<-?'"'"'?[A-Z][A-Z0-9_]*'"'"'?/)) {
                d = substr($0, RSTART, RLENGTH)
                gsub(/<<-?|'"'"'/, "", d)
                heredoc = d
            }
        }' "$1"
}

# _pm_src <root> <tmp> <file>: the path static lookups read
# for <file> -- the heredoc-stripped copy for shell wrappers,
# the file itself otherwise.
_pm_src() {
    case "$3" in
        tests/run.sh|tests/native.sh)
            printf '%s/%s\n' "$2" \
                "$(printf '%s' "$3" | tr / _)" ;;
        *)
            printf '%s/%s\n' "$1" "$3" ;;
    esac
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
    _PASS_MANIFEST_HASH=$(_pm_hash "$_pm_manifest")
    # Filtered copies of the shell wrappers, heredoc bodies
    # removed, so every lookup below reads code, not fixture
    # data. _pm_src names the file to read for a wrapper.
    _pm_tmp=$(mktemp -d "${TMPDIR:-/tmp}/ache-manifest.XXXXXXXX") || {
        builtin echo "FAIL pass manifest: cannot create scratch dir"
        return 1
    }
    for _pm_file in tests/run.sh tests/native.sh; do
        # A failed strip (full scratch filesystem, say) must
        # fail once, here, not as hundreds of missing PASS
        # lines against a truncated copy.
        if ! _pm_strip_heredocs "$_pm_root/$_pm_file" \
            > "$_pm_tmp/$(printf '%s' "$_pm_file" | tr / _)" \
            || [ ! -s "$_pm_tmp/$(printf '%s' "$_pm_file" | tr / _)" ]; then
            builtin echo "FAIL pass manifest: cannot strip heredocs from $_pm_file"
            rm -rf -- "$_pm_tmp"
            return 1
        fi
    done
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
                _pm_src_file=$(_pm_src "$_pm_root" "$_pm_tmp" \
                    "$_pm_file")
                _pm_n=$(grep -cE -- "$_pm_needle" \
                    "$_pm_src_file" || true)
                if [ "$_pm_n" -eq 0 ]; then
                    builtin echo "FAIL pass manifest: '$_pm_a' no longer in $_pm_file (group deleted? update tests/pass-manifest.txt in the same commit)"
                    _pm_fail=1
                elif [ "$_pm_n" -ne 1 ]; then
                    builtin echo "FAIL pass manifest: '$_pm_a' occurs $_pm_n times in $_pm_file, want exactly once (a second copy would stay green after the group is deleted)"
                    _pm_fail=1
                fi
                if [ "$_pm_kind" = conditional ]; then
                    if [ -z "${_pm_b:-}" ]; then
                        builtin echo "FAIL pass manifest: conditional '$_pm_a' lists no SKIP prefix"
                        _pm_fail=1
                    fi
                    # In a shell wrapper each listed SKIP
                    # prefix must be spelled by exactly one
                    # echo: deleting the SKIP branch would
                    # otherwise only fail on a host missing
                    # the tool, and a second copy printed
                    # unconditionally would forge the skip
                    # for a stubbed group. Two skip reasons
                    # list two prefixes. (.ache wrappers
                    # build SKIP lines dynamically; the
                    # runtime check covers those.)
                    case "$_pm_file" in
                        *.sh)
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
                                _pm_esc=$(printf '%s' "$_pm_skip" \
                                    | sed -E 's/[][\\.^$*+?(){}|]/\\&/g')
                                _pm_n=$(grep -cE -- \
                                    "^[[:space:]]*echo \"$_pm_esc" \
                                    "$_pm_src_file" || true)
                                if [ -n "$_pm_skip" ] && \
                                   [ "$_pm_n" -ne 1 ]; then
                                    builtin echo "FAIL pass manifest: SKIP prefix '$_pm_skip' for '$_pm_a' occurs $_pm_n times in $_pm_file, want exactly once (SKIP branch deleted, or a copy added?)"
                                    _pm_fail=1
                                fi
                            done
                            ;;
                    esac
                fi
                ;;
            skip)
                # A SKIP line with no PASS counterpart (a
                # sub-check, an unconditional skip): pin its
                # exact occurrence count so deleting it, or
                # adding a copy, fails here.
                _pm_esc=$(printf '%s' "$_pm_b" \
                    | sed -E 's/[][\\.^$*+?(){}|]/\\&/g')
                _pm_n=$(grep -cE -- \
                    "^[[:space:]]*(echo|print\(|pass\() ?\"$_pm_esc" \
                    "$(_pm_src "$_pm_root" "$_pm_tmp" "$_pm_file")" \
                    || true)
                if [ "$_pm_n" != "$_pm_a" ]; then
                    builtin echo "FAIL pass manifest: SKIP line '$_pm_b' occurs $_pm_n times in $_pm_file, manifest says $_pm_a (update tests/pass-manifest.txt in the same commit)"
                    _pm_fail=1
                fi
                ;;
            count)
                _pm_got=$(grep -E -- "$_pm_b" \
                    "$(_pm_src "$_pm_root" "$_pm_tmp" "$_pm_file")" \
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
        _pm_src_file=$(_pm_src "$_pm_root" "$_pm_tmp" "$_pm_file")
        _pm_found=$(grep -hoE '^[[:space:]]*(echo|print\(|pass\() ?"(PASS|ALL) [^"]*' \
            "$_pm_src_file" \
            | sed -E 's/^[[:space:]]*(echo|print\(|pass\() ?"//; s/\$.*//; s/ +$//' \
            | sort -u)
        case "$_pm_file" in
            *.sh)
                _pm_redir=$(grep -nE \
                    '^[[:space:]]*echo "(PASS|ALL|SKIP) [^"]*".*[>|]' \
                    "$_pm_src_file" || true)
                if [ -n "$_pm_redir" ]; then
                    builtin echo "FAIL pass manifest: PASS/SKIP echo with redirection or pipe in $_pm_file (PASS/SKIP lines must reach stdout):"
                    printf '%s\n' "$_pm_redir"
                    _pm_fail=1
                fi
                _pm_cont=$(grep -nE \
                    '^[[:space:]]*echo "(PASS|ALL|SKIP) .*\\$' \
                    "$_pm_src_file" || true)
                if [ -n "$_pm_cont" ]; then
                    builtin echo "FAIL pass manifest: PASS/SKIP echo with line continuation in $_pm_file (a pipe or redirection could hide on the next line):"
                    printf '%s\n' "$_pm_cont"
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
        # SKIP inventory, reverse direction: every SKIP line
        # spelled in the source must be covered by a listed
        # prefix (a conditional SKIP prefix or a skip entry)
        # at a word boundary. An unlisted SKIP echo is how a
        # stubbed conditional group would forge its skip.
        _pm_skip_prefixes=$(awk -F '\t' -v f="$_pm_file" '
            $2 == f && $1 == "conditional" {
                n = split($4, parts, "|")
                for (i = 1; i <= n; i++) print parts[i]
            }
            $2 == f && $1 == "skip" { print $4 }' \
            "$_pm_manifest")
        _pm_skip_found=$(grep -hoE \
            '^[[:space:]]*(echo|print\(|pass\() ?"SKIP [^"]*' \
            "$_pm_src_file" \
            | sed -E 's/^[[:space:]]*(echo|print\(|pass\() ?"//; s/\$.*//; s/ +$//' \
            | sort -u)
        if [ -n "$_pm_skip_found" ]; then
            while IFS= read -r _pm_line; do
                _pm_covered=0
                while IFS= read -r _pm_prefix; do
                    case "$_pm_line" in
                        "$_pm_prefix"|"$_pm_prefix"[!A-Za-z0-9_-]*)
                            _pm_covered=1 ;;
                    esac
                done <<EOF
$_pm_skip_prefixes
EOF
                if [ "$_pm_covered" -eq 0 ]; then
                    builtin echo "FAIL pass manifest: unlisted SKIP line '$_pm_line' in $_pm_file (list it in tests/pass-manifest.txt in the same commit)"
                    _pm_fail=1
                fi
            done <<EOF
$_pm_skip_found
EOF
        fi
    done
    rm -rf -- "$_pm_tmp"
    if [ "$(_pm_hash "$_pm_manifest")" != "$_PASS_MANIFEST_HASH" ]; then
        builtin echo "FAIL pass manifest: tests/pass-manifest.txt changed during the static check"
        _pm_fail=1
    fi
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
    if [ -n "${_PASS_MANIFEST_HASH:-}" ] && \
       [ "$(_pm_hash "$_pm_root/tests/pass-manifest.txt")" \
         != "$_PASS_MANIFEST_HASH" ]; then
        builtin echo "FAIL pass manifest: tests/pass-manifest.txt changed since the static check (a mid-run write must not shrink the required lines)"
        return 1
    fi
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
