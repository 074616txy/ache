# Ache


Ache is a self-hosting programming language built for the machines people
actually get for free: 2 vCPU / 8 GB cloud dev boxes, or smaller.

- **Light** — one static compiler binary, no LLVM, fast compiles, tiny memory.
- **Dense** — the same result in far less code: strong standard library,
  collection pipelines, compile-time execution.
- **Connected** — adapter interfaces so existing code (Python, JS, C ABI)
  can come in, and Ache can be called from outside.

Ache is being built to bootstrap: a small seed compiler first, then the
compiler rewritten in Ache itself, until the last two generations are
byte-identical. That gate is not passed yet.


## License

Licensed under either of

- Apache License, Version 2.0 ([LICENSE-APACHE](LICENSE-APACHE))
- MIT license ([LICENSE-MIT](LICENSE-MIT))

at your option.
