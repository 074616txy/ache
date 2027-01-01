# Security Policy

## Supported versions

Ache is pre-1.0. Only the current `main` branch receives security
fixes. No backports to older revisions or releases are promised.

## Reporting a vulnerability

Please report vulnerabilities privately using GitHub's private
vulnerability reporting on the Security tab of `ache-lang/ache`,
if that channel is available.

If that channel is unavailable, open an issue with the "Security
contact request" template asking for a private contact. (Blank
issues are disabled, and the bug report template is not the place
for this.) Do not post exploit details, proof-of-concept code, or
other sensitive information in a public issue.

A useful report includes the commit hash, the exact command, a
minimal input file (source or `.acheb`), what happened, what you
expected, and your platform.

## No sandbox

Ache is not a sandbox.

Compiling and running an Ache program executes native code with the
privileges of the user running it. Do not run untrusted Ache
programs, or untrusted binaries generated from them, expecting any
isolation.

The compiler is not hardened as a hostile multi-tenant compile
service. Anyone hosting compilation of untrusted input must provide
their own isolation, such as a separate process, user, container,
or virtual machine, together with resource limits.

Validation of `.acheb` modules detects accidental corruption and
enforces canonical structure. Its checksums are not cryptographic:
anyone can forge a module with valid checksums. Validation is not
a trust, integrity, or authenticity mechanism, and it does not
make a module safe to run.

## Scope

Still security bugs, please report them: memory corruption or a
crash (death by signal, not a clean diagnostic) from crafted
source or a crafted `.acheb`; the compiler writing anywhere other
than the requested output; a miscompilation that breaks a safety
check the source semantics promise; the `.acheb` reader accepting
a corrupt module and crashing instead of rejecting it.

Not vulnerabilities by design: a compiled program reading or
writing files or environment variables; a program you choose to
run looping forever or allocating until it runs out of memory;
compilation of a large input taking time and memory in proportion
to its size.

## Response

Reports are handled on a best-effort basis. No response-time or
fix-time SLA is promised. Please allow reasonable time to
investigate and fix an issue before public disclosure.
