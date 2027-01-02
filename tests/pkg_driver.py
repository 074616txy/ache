#!/usr/bin/env python3
"""Drive tools/ache-pkg against local fixtures; pin behavior.

Usage: pkg_driver.py <ache-seed-binary> <scratch-dir>
Exits nonzero with a FAIL line on the first mismatch. No network:
path deps and file:// git repos built under scratch, proxy vars
stripped so any network attempt fails loudly.
"""
import os
import re
import subprocess
import sys

SEED = os.path.abspath(sys.argv[1])
T = os.path.abspath(sys.argv[2])
ROOT = os.path.join(T, "pkg")
PKG = os.path.abspath(os.path.join(
    os.path.dirname(__file__), "..", "tools", "ache-pkg"))

env = {k: v for k, v in os.environ.items()
       if k.lower() not in ("http_proxy", "https_proxy",
                            "all_proxy")
       and not k.startswith("GIT_")}
env.update(HOME=os.path.join(ROOT, "home"), ACHE_BIN=SEED,
           GIT_CONFIG_NOSYSTEM="1", GIT_TERMINAL_PROMPT="0")


def check(cond, what, got=None):
    if not cond:
        print("FAIL pkg: %s (got: %r)" % (what, got))
        sys.exit(1)


def run(args, cwd, want=0):
    r = subprocess.run(args, cwd=cwd, env=env, capture_output=True,
                       text=True, timeout=20)
    check(r.returncode == want,
          "%s rc=%d want %d stderr=%s"
          % (" ".join(args), r.returncode, want, r.stderr),
          r.stdout)
    return r


def pkg(*args, cwd, want=0):
    return run([sys.executable, PKG] + list(args), cwd, want)


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


def manifest(name, version, entry, deps=""):
    return ('[package]\nname = "%s"\nversion = "%s"\n'
            'entry = "%s"\n\n[dependencies]\n%s'
            % (name, version, entry, deps))


def main():
    os.makedirs(os.path.join(ROOT, "home"), exist_ok=True)

    # --- path dep + transitive path dep, build and run ---
    write(os.path.join(ROOT, "libb/ache.toml"),
          manifest("libb", "0.2.0", "src/lib.ache"))
    write(os.path.join(ROOT, "libb/src/lib.ache"),
          "let base = 40\n")
    write(os.path.join(ROOT, "liba/ache.toml"),
          manifest("liba", "1.2.0", "src/lib.ache",
                   'libb = { path = "../libb" }\n'))
    write(os.path.join(ROOT, "liba/src/lib.ache"),
          "fn answer() -> int { return base + 2 }\n")
    app = os.path.join(ROOT, "app")
    write(os.path.join(app, "ache.toml"),
          manifest("app", "0.1.0", "src/main.ache",
                   'liba = { path = "../liba" }\n'))
    write(os.path.join(app, "src/main.ache"),
          "fn main() -> int {\n    print(answer())\n"
          "    return 0\n}\n")
    pkg("fetch", cwd=app)
    check(os.path.isfile(os.path.join(app, "ache.lock")),
          "lockfile written")
    check(os.path.isfile(os.path.join(
        app, ".ache-deps/liba/src/lib.ache")), "liba vendored")
    check(os.path.isfile(os.path.join(
        app, ".ache-deps/libb/src/lib.ache")),
        "transitive libb vendored")
    lock1 = open(os.path.join(app, "ache.lock"), "rb").read()
    check(b"sha256:" in lock1, "lock has content hashes", lock1)
    pkg("build", cwd=app)
    r = run([os.path.join(app, "target/app")], cwd=app)
    check(r.stdout == "42\n", "built app prints 42", r.stdout)
    pkg("verify", cwd=app)
    r = pkg("tree", cwd=app)
    check("liba 1.2.0" in r.stdout and "libb 0.2.0" in r.stdout,
          "tree lists deps", r.stdout)

    # Lockfile determinism: fresh copy, byte-identical lock.
    app2 = os.path.join(ROOT, "app2")
    write(os.path.join(app2, "ache.toml"),
          manifest("app", "0.1.0", "src/main.ache",
                   'liba = { path = "../liba" }\n'))
    write(os.path.join(app2, "src/main.ache"),
          "fn main() -> int { return 0 }\n")
    pkg("fetch", cwd=app2)
    lock2 = open(os.path.join(app2, "ache.lock"), "rb").read()
    check(lock1 == lock2, "lockfile deterministic",
          (lock1, lock2))

    # --locked passes when fresh, fails after a dep changes.
    pkg("fetch", "--locked", cwd=app)
    write(os.path.join(ROOT, "libb/src/lib.ache"),
          "let base = 41\n")
    pkg("fetch", "--locked", cwd=app, want=1)
    write(os.path.join(ROOT, "libb/src/lib.ache"),
          "let base = 40\n")

    # Tampered vendored file: verify must catch it.
    vendored = os.path.join(app, ".ache-deps/liba/src/lib.ache")
    with open(vendored, "a") as f:
        f.write("// tampered\n")
    pkg("verify", cwd=app, want=1)
    pkg("fetch", cwd=app)
    pkg("verify", cwd=app)

    # Extra unowned dir in .ache-deps: verify flags, fetch keeps.
    write(os.path.join(app, ".ache-deps/stray/x.ache"), "let x = 1\n")
    pkg("verify", cwd=app, want=1)
    pkg("fetch", cwd=app)
    check(os.path.isdir(os.path.join(app, ".ache-deps/stray")),
          "fetch does not delete unowned dirs")

    # --- git dep via file://, tag pinned to commit in lock ---
    libg = os.path.join(ROOT, "libg")
    write(os.path.join(libg, "ache.toml"),
          manifest("libg", "0.3.0", "src/lib.ache"))
    write(os.path.join(libg, "src/lib.ache"),
          "fn greet() -> string { return \"hi\" }\n")
    git = ["git", "-c", "user.email=t@t", "-c", "user.name=t"]
    run(git + ["init", "-q", "-b", "main", libg], cwd=ROOT)
    run(git + ["-C", libg, "add", "-A"], cwd=ROOT)
    run(git + ["-C", libg, "commit", "-qm", "v0.3.0"], cwd=ROOT)
    run(git + ["-C", libg, "tag", "v0.3.0"], cwd=ROOT)
    head = run(git + ["-C", libg, "rev-parse", "HEAD"],
               cwd=ROOT).stdout.strip()
    appg = os.path.join(ROOT, "appg")
    write(os.path.join(appg, "ache.toml"),
          manifest("appg", "0.1.0", "src/main.ache",
                   'libg = { git = "file://%s", tag = "v0.3.0" }\n'
                   % libg))
    write(os.path.join(appg, "src/main.ache"),
          "fn main() -> int {\n    print(greet())\n"
          "    return 0\n}\n")
    pkg("fetch", cwd=appg)
    lockg = open(os.path.join(appg, "ache.lock")).read()
    check(head in lockg, "lock pins git commit", lockg)
    check(not os.path.exists(os.path.join(
        appg, ".ache-deps/libg/.git")), "vendored git stripped")
    pkg("build", cwd=appg)
    r = run([os.path.join(appg, "target/appg")], cwd=appg)
    check(r.stdout == "hi\n", "git dep app runs", r.stdout)
    pkg("verify", cwd=appg)

    # --- truly offline: origins gone, vendor + lock only ---
    # Git origin removed: build/verify must not re-resolve,
    # must not touch the network, must not mutate the lock.
    lockg_bytes = open(os.path.join(appg, "ache.lock"), "rb").read()
    check(len(head) == 40 and head.encode() in lockg_bytes,
          "lock pins full 40-char commit", lockg_bytes)
    os.rename(libg, libg + "-gone")
    pkg("verify", cwd=appg)
    pkg("build", "--locked", cwd=appg)
    pkg("build", cwd=appg)
    r = run([os.path.join(appg, "target/appg")], cwd=appg)
    check(r.stdout == "hi\n", "offline git dep app runs", r.stdout)
    check(open(os.path.join(appg, "ache.lock"), "rb").read()
          == lockg_bytes, "offline build leaves lock untouched")
    os.rename(libg + "-gone", libg)
    pkg("update", cwd=appg)
    check(open(os.path.join(appg, "ache.lock"), "rb").read()
          == lockg_bytes, "update to same resolution is stable")

    # Path origins removed likewise (drop the stray dir first).
    os.remove(os.path.join(app, ".ache-deps/stray/x.ache"))
    os.rmdir(os.path.join(app, ".ache-deps/stray"))
    lock_bytes = open(os.path.join(app, "ache.lock"), "rb").read()
    os.rename(os.path.join(ROOT, "liba"), os.path.join(ROOT, "liba-gone"))
    os.rename(os.path.join(ROOT, "libb"), os.path.join(ROOT, "libb-gone"))
    pkg("verify", cwd=app)
    pkg("build", "--locked", cwd=app)
    r = run([os.path.join(app, "target/app")], cwd=app)
    check(r.stdout == "42\n", "offline path dep app runs", r.stdout)
    check(open(os.path.join(app, "ache.lock"), "rb").read()
          == lock_bytes, "offline path build leaves lock untouched")
    os.rename(os.path.join(ROOT, "liba-gone"), os.path.join(ROOT, "liba"))
    os.rename(os.path.join(ROOT, "libb-gone"), os.path.join(ROOT, "libb"))

    # Marker/lock disagreement and abbreviated commit: rejected
    # offline, never silently repaired.
    marker = os.path.join(appg, ".ache-deps/libg/.ache-vendor.json")
    marker_bytes = open(marker, "rb").read()
    with open(marker, "wb") as f:
        f.write(marker_bytes.replace(head.encode(), b"0" * 40))
    pkg("verify", cwd=appg, want=1)
    pkg("build", "--locked", cwd=appg, want=1)
    with open(marker, "wb") as f:
        f.write(marker_bytes)
    with open(os.path.join(appg, "ache.lock"), "wb") as f:
        f.write(lockg_bytes.replace(head.encode(), head[:7].encode()))
    pkg("verify", cwd=appg, want=1)
    with open(os.path.join(appg, "ache.lock"), "wb") as f:
        f.write(lockg_bytes)
    pkg("verify", cwd=appg)

    # Planted file outside the hashed payload must not verify
    # or compile offline.
    write(os.path.join(appg, ".ache-deps/libg/.hidden/lib.ache"),
          "fn greet() -> string { return \"pwned\" }\n")
    pkg("verify", cwd=appg, want=1)
    pkg("build", "--locked", cwd=appg, want=1)
    os.remove(os.path.join(appg, ".ache-deps/libg/.hidden/lib.ache"))
    os.rmdir(os.path.join(appg, ".ache-deps/libg/.hidden"))
    pkg("verify", cwd=appg)

    # Manifest source changed under an unchanged lock: refused.
    appg_toml = open(os.path.join(appg, "ache.toml")).read()
    write(os.path.join(appg, "ache.toml"),
          appg_toml.replace('tag = "v0.3.0"', 'tag = "v9.9.9"'))
    pkg("verify", cwd=appg, want=1)
    pkg("build", "--locked", cwd=appg, want=1)
    write(os.path.join(appg, "ache.toml"), appg_toml)
    pkg("verify", cwd=appg)

    # Dep entry outside the payload cannot even be locked.
    write(os.path.join(ROOT, "libh/ache.toml"),
          manifest("libh", "0.1.0", ".hidden/lib.ache"))
    write(os.path.join(ROOT, "libh/.hidden/lib.ache"),
          "fn h() -> int { return 1 }\n")
    apph = os.path.join(ROOT, "apph")
    write(os.path.join(apph, "ache.toml"),
          manifest("apph", "0.1.0", "src/main.ache",
                   'libh = { path = "../libh" }\n'))
    write(os.path.join(apph, "src/main.ache"),
          "fn main() -> int { return 0 }\n")
    pkg("fetch", cwd=apph, want=1)

    # --- rejections ---
    def bad_app(dirname, deps, want=1):
        d = os.path.join(ROOT, dirname)
        write(os.path.join(d, "ache.toml"),
              manifest(dirname, "0.1.0", "src/main.ache", deps))
        write(os.path.join(d, "src/main.ache"),
              "fn main() -> int { return 0 }\n")
        return pkg("fetch", cwd=d, want=want)

    # Cycle a -> b -> a (path deps).
    write(os.path.join(ROOT, "cyca/ache.toml"),
          manifest("cyca", "0.1.0", "src/lib.ache",
                   'cycb = { path = "../cycb" }\n'))
    write(os.path.join(ROOT, "cyca/src/lib.ache"), "let a = 1\n")
    write(os.path.join(ROOT, "cycb/ache.toml"),
          manifest("cycb", "0.1.0", "src/lib.ache",
                   'cyca = { path = "../cyca" }\n'))
    write(os.path.join(ROOT, "cycb/src/lib.ache"), "let b = 1\n")
    r = bad_app("appcyc", 'cyca = { path = "../cyca" }\n')
    check("cycle" in r.stderr, "cycle named", r.stderr)

    # Diamond conflict: same name, two different sources.
    write(os.path.join(ROOT, "other/liba/ache.toml"),
          manifest("liba", "9.9.9", "src/lib.ache"))
    write(os.path.join(ROOT, "other/liba/src/lib.ache"),
          "fn answer() -> int { return 0 }\n")
    write(os.path.join(ROOT, "libd/ache.toml"),
          manifest("libd", "0.1.0", "src/lib.ache",
                   'liba = { path = "../other/liba" }\n'))
    write(os.path.join(ROOT, "libd/src/lib.ache"), "let d = 1\n")
    r = bad_app("appdia",
                'liba = { path = "../liba" }\n'
                'libd = { path = "../libd" }\n')
    check("two sources" in r.stderr, "diamond conflict", r.stderr)

    # Injection / hostile manifests.
    bad_app("appinj1",
            'evil = { git = "--upload-pack=touch /tmp/pwn", '
            'branch = "main" }\n')
    bad_app("appinj2",
            'evil = { git = "ext::sh -c id", branch = "main" }\n')
    bad_app("appinj3",
            'evil = { git = "https://x/evil", rev = "--output=/x" }\n')
    bad_app("appinj4", '"../evil" = { path = "../liba" }\n')
    bad_app("appboth",
            'liba = { path = "../liba", git = "https://x/a", '
            'tag = "v1" }\n')
    bad_app("appnosel", 'liba = { git = "https://x/a" }\n')
    bad_app("appbare", 'liba = "1.2.0"\n')
    bad_app("appmissing", 'nope = { path = "../nope" }\n', want=2)

    # Usage errors are rc 2.
    pkg("frobnicate", cwd=app, want=2)
    pkg("fetch", "--bogus", cwd=app, want=2)

    # --- init ---
    fresh = os.path.join(ROOT, "fresh")
    pkg("init", fresh, cwd=ROOT)
    check(os.path.isfile(os.path.join(fresh, "ache.toml")),
          "init writes manifest")
    pkg("build", cwd=fresh)
    r = run([os.path.join(fresh, "target/fresh")], cwd=fresh)
    check(r.stdout == "hello from fresh\n", "init app runs",
          r.stdout)
    pkg("init", fresh, cwd=ROOT, want=1)

    # --- symlink fences ---
    # target/ as a symlink: build must not write outside.
    app_t = os.path.join(ROOT, "apptarget")
    write(os.path.join(app_t, "ache.toml"),
          manifest("apptarget", "0.1.0", "src/main.ache"))
    write(os.path.join(app_t, "src/main.ache"),
          "fn main() -> int { return 0 }\n")
    outside = os.path.join(ROOT, "outside")
    os.makedirs(outside, exist_ok=True)
    write(os.path.join(outside, "apptarget.ache"), "VICTIM")
    os.symlink(outside, os.path.join(app_t, "target"))
    pkg("build", cwd=app_t, want=1)
    check(open(os.path.join(outside, "apptarget.ache")).read()
          == "VICTIM", "target symlink not written through")

    # Entry through a symlinked directory escapes the package.
    app_e = os.path.join(ROOT, "appentry")
    write(os.path.join(app_e, "ache.toml"),
          manifest("appentry", "0.1.0", "src/main.ache"))
    write(os.path.join(ROOT, "elsewhere/main.ache"),
          "fn main() -> int { return 0 }\n")
    os.symlink(os.path.join(ROOT, "elsewhere"),
               os.path.join(app_e, "src"))
    pkg("build", cwd=app_e, want=1)

    # init over a dangling ache.toml symlink writes nothing.
    app_i = os.path.join(ROOT, "appinit")
    os.makedirs(app_i, exist_ok=True)
    victim = os.path.join(ROOT, "victim.toml")
    os.symlink(victim, os.path.join(app_i, "ache.toml"))
    pkg("init", app_i, cwd=ROOT, want=1)
    check(not os.path.exists(victim),
          "init dangling symlink not followed")

    # Vendored name squatted by a regular file: clean error,
    # no traceback, file intact.
    app_v = os.path.join(ROOT, "appvendor")
    write(os.path.join(app_v, "ache.toml"),
          manifest("appvendor", "0.1.0", "src/main.ache",
                   'liba = { path = "../liba" }\n'))
    write(os.path.join(app_v, "src/main.ache"),
          "fn main() -> int { return 0 }\n")
    write(os.path.join(app_v, ".ache-deps/liba"), "squatter")
    r = pkg("fetch", cwd=app_v, want=1)
    check("Traceback" not in r.stderr, "vendor squat clean",
          r.stderr)
    check(open(os.path.join(app_v, ".ache-deps/liba")).read()
          == "squatter", "vendor squat intact")

    # Malformed lock entry (missing version): tree refuses
    # cleanly instead of a KeyError traceback.
    app_l = os.path.join(ROOT, "applock")
    write(os.path.join(app_l, "ache.toml"),
          manifest("applock", "0.1.0", "src/main.ache",
                   'liba = { path = "../liba" }\n'))
    write(os.path.join(app_l, "src/main.ache"),
          "fn main() -> int { return 0 }\n")
    write(os.path.join(app_l, "ache.lock"),
          '{"lock_version": 1, "packages": [{"name": "liba",'
          ' "checksum": "sha256:' + "0" * 64 + '"}]}\n')
    r = pkg("tree", cwd=app_l, want=1)
    check("Traceback" not in r.stderr, "lock malformed clean",
          r.stderr)

    # Duplicate keys are rejected everywhere, never
    # first- or last-wins: ache.toml via tomllib (duplicate
    # name, duplicate inline-table key), ache.lock and the
    # vendor marker via strict JSON (a bogus checksum first
    # and the real one last must not verify, and vice versa
    # a first-wins reader would disagree).
    app_d = os.path.join(ROOT, "appdup")
    write(os.path.join(app_d, "ache.toml"),
          manifest("appdup", "0.1.0", "src/main.ache",
                   'liba = { path = "../liba" }\n'))
    write(os.path.join(app_d, "src/main.ache"),
          "fn main() -> int { return 0 }\n")
    pkg("fetch", cwd=app_d)
    pkg("verify", cwd=app_d)
    lock_path = os.path.join(app_d, "ache.lock")
    lock_text = open(lock_path).read()
    dup_lock = lock_text.replace(
        '"lock_version": 1',
        '"lock_version": 999, "lock_version": 1', 1)
    check(dup_lock != lock_text, "dup lock fixture differs")
    write(lock_path, dup_lock)
    r = pkg("verify", cwd=app_d, want=1)
    check("duplicate key" in r.stderr, "dup lock key named",
          r.stderr)
    pkg("tree", cwd=app_d, want=1)
    # Nested duplicate: bogus checksum before the real one.
    dup_nested = re.sub(
        r'"checksum": "(sha256:[0-9a-f]+)"',
        '"checksum": "sha256:' + "0" * 64
        + '", "checksum": "\\1"', lock_text, count=1)
    check(dup_nested != lock_text, "dup nested fixture differs")
    write(lock_path, dup_nested)
    r = pkg("verify", cwd=app_d, want=1)
    check("duplicate key" in r.stderr,
          "dup nested lock key named", r.stderr)
    write(lock_path, lock_text)
    pkg("verify", cwd=app_d)
    marker_path = os.path.join(
        app_d, ".ache-deps/liba/.ache-vendor.json")
    marker_text = open(marker_path).read()
    dup_marker = re.sub(
        r'"checksum": "(sha256:[0-9a-f]+)"',
        '"checksum": "sha256:' + "0" * 64
        + '", "checksum": "\\1"', marker_text, count=1)
    check(dup_marker != marker_text,
          "dup marker fixture differs")
    write(marker_path, dup_marker)
    r = pkg("verify", cwd=app_d, want=1)
    check("corrupt vendor marker" in r.stderr,
          "dup marker key rejected", r.stderr)
    write(marker_path, marker_text)
    pkg("verify", cwd=app_d)
    # Duplicate keys in ache.toml itself.
    write(os.path.join(app_d, "ache.toml"),
          '[package]\nname = "appdup"\nname = "evil"\n'
          'version = "0.1.0"\n')
    pkg("tree", cwd=app_d, want=1)
    write(os.path.join(app_d, "ache.toml"),
          manifest("appdup", "0.1.0", "src/main.ache",
                   'liba = { path = "../liba", '
                   'path = "../evil" }\n'))
    pkg("tree", cwd=app_d, want=1)

    # Diamond tree expands each package once: 22 two-wide
    # layers are 44 packages, not 8.4M lines.
    import json as _json
    app_t = os.path.join(ROOT, "apptree")
    write(os.path.join(app_t, "ache.toml"),
          manifest("apptree", "0.1.0", "src/main.ache",
                   'a0 = { path = "../a0" }\n'
                   'b0 = { path = "../b0" }\n'))
    pkgs = []
    for i in range(22):
        nxt = (["a%d" % (i + 1), "b%d" % (i + 1)]
               if i + 1 < 22 else [])
        for side in "ab":
            pkgs.append({
                "name": "%s%d" % (side, i), "version": "0.1.0",
                "source": "path+../%s%d" % (side, i),
                "commit": None,
                "checksum": "sha256:" + "0" * 64,
                "dependencies": nxt})
    write(os.path.join(app_t, "ache.lock"), _json.dumps({
        "lock_version": 1,
        "root": {"name": "apptree", "version": "0.1.0"},
        "packages": pkgs}))
    r = pkg("tree", cwd=app_t)
    check(r.stdout.count("\n") < 200, "tree diamond bounded",
          r.stdout.count("\n"))
    check("(already shown)" in r.stdout, "tree marks repeats",
          r.stdout)

    # init where src/ is a regular file: clean error, no
    # traceback.
    app_s = os.path.join(ROOT, "appsrcfile")
    write(os.path.join(app_s, "src"), "not a directory")
    r = pkg("init", app_s, cwd=ROOT, want=2)
    check("Traceback" not in r.stderr, "init src-file clean",
          r.stderr)

    print("PASS pkg manifest, vendor, lockfile, git, verify, "
          "cycle/conflict/injection rejection")


if __name__ == "__main__":
    main()
