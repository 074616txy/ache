# Editor support (LSP)

`tools/ache-lsp` is a language server speaking LSP over stdio. It
gives you:

- diagnostics from `ache check`, refreshed on open/change/save
- hover for builtins, keywords, and top-level declarations
- document symbols for `fn` / `struct` / `enum` / `trait` /
  `impl` / top-level `let` declarations (including `pub`
  and indented), plus `fn` methods inside `trait` / `impl`
  bodies
- formatting through `tools/fmt.ache`

It is a single Python 3 script with no dependencies. It finds the
checker at `bootstrap/ache-linux-x86_64` (then `ache` beside
the repository root, then `ache` on `PATH`) and builds
the formatter with `ache build` on first use.
Override either with environment variables:

- `ACHE_BIN` — path to an `ache` checker binary
- `ACHE_FMT` — path to a prebuilt formatter binary

## Neovim

```lua
vim.api.nvim_create_autocmd("FileType", {
  pattern = "ache",
  callback = function()
    vim.lsp.start({
      name = "ache-lsp",
      cmd = { "python3", "/path/to/ache/tools/ache-lsp" },
      root_dir = vim.fs.dirname(vim.fs.find({ "bootstrap" }, { upward = true })[1]),
    })
  end,
})
vim.filetype.add({ extension = { ache = "ache" } })
```

## Helix

In `~/.config/helix/languages.toml`:

```toml
[[language]]
name = "ache"
scope = "source.ache"
file-types = ["ache"]
language-servers = ["ache-lsp"]

[language-server.ache-lsp]
command = "python3"
args = ["/path/to/ache/tools/ache-lsp"]
```

## Emacs (eglot)

```elisp
(add-to-list 'eglot-server-programs
             '(ache-mode . ("python3" "/path/to/ache/tools/ache-lsp")))
```

## VS Code

An extension lives in `editors/vscode`: syntax highlighting,
snippets, and a built-in client for this server. It is
install-from-source only, not on the Marketplace; see
`editors/vscode/README.md` for packaging and settings. Inside this
repository it finds `tools/ache-lsp` automatically; elsewhere set
`ache.lsp.path`.

## Notes

- Sync is full-document; positions are UTF-16 as usual.
- Diagnostics are what `ache check` prints for the buffer,
  including its positions. The buffer is checked from a
  temporary file beside the document, so relative
  `use "lib.ache"` imports resolve as they do on disk;
  imported files are read from disk, not from other open
  buffers. Errors inside an imported file are reported on
  the first line with their `path:line:col` in the message.
- Formatting returns no edits when the formatter refuses the file
  (for example a comment inside parentheses) instead of guessing.
