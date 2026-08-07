# Contributing to Butter

This covers working on the Butter language implementation itself (lexer,
parser, compiler, VM, standard library) — as opposed to just writing
`.butter` programs, which the [README](README.md) covers.

## Requirements

- [Zig](https://ziglang.org/download/) `0.16.0` (see `minimum_zig_version`
  in [build.zig.zon](build.zig.zon))

## Building

```bash
zig build
```

The `butter` executable is written to `zig-out/bin/`.

## Testing

```bash
zig build test              # unit + integration tests + fuzz smoke test + LSP unit tests
zig build test-integration  # just the .butter program integration tests
zig build test-performance  # timed performance benchmarks
zig build test-lsp          # the language server's own unit tests (src/lsp/*.zig)
zig build test-lsp-smoke    # drives the built butter-lsp binary over real stdio JSON-RPC
zig build perf-report       # JSON performance report (-- --output <path>)
zig build perf-compare      # flag regressions between two perf-report runs
zig build fmt-check         # check formatting (zig fmt --check)
```

See [tests/README.md](tests/README.md) for details on how each test suite
works, how to add cases, and how `perf-report`/`perf-compare` feed CI's
run-over-run performance regression check.

CI (`.github/workflows/ci.yml`) runs `zig build fmt-check`, `zig build
test`, and a `performance-tests` job (`zig build test-performance` plus
the `perf-report`/`perf-compare` regression check above) on every push/PR
to `master` — run the first two locally before opening a PR.

## Project layout

| Path | Contents |
|---|---|
| [src/](src/) | Lexer, parser, compiler, VM, and standard library |
| [src/lsp/](src/lsp/) | The `butter-lsp` language server (diagnostics, hover, go-to-definition, completion — see its own design plan for the position-recovery approach) |
| [examples/](examples/) | Sample `.butter` programs, one per language feature |
| [tests/](tests/) | Integration, performance, fuzz, and LSP stdio smoke tests |
| [editors/vscode-butter/](editors/vscode-butter/) | VS Code extension: syntax highlighting + the `butter-lsp` language client |
| [docs/GRAMMAR.bnf](docs/GRAMMAR.bnf) | Language grammar |
| [docs/ISA.bnf](docs/ISA.bnf) | Compiled bytecode instruction set |

## Design references

- [docs/GRAMMAR.bnf](docs/GRAMMAR.bnf) — the lexical/syntactic grammar, with
  numbered design notes explaining non-obvious choices
- [docs/ISA.bnf](docs/ISA.bnf) — the bytecode instruction set the compiler
  targets
- [TODO.md](TODO.md) — audit of missing language/build-system features,
  written as independently pickup-able tasks
- [DESIGN-error-recovery.md](DESIGN-error-recovery.md) — an example design
  spike for a not-yet-implemented feature; new non-trivial features should
  generally get one of these before implementation
- [DESIGN-lsp.md](DESIGN-lsp.md) — the `butter-lsp` language server
  (`src/lsp/`): why it's additive-only (no `ast.zig`/`parser.zig`/
  `compiler.zig` changes), how it recovers source positions the AST
  doesn't carry, and what's explicitly out of scope for now

## Releases

`build.zig.zon`'s `.version` is the single source of truth for the
`butter` CLI's own version: `build.zig` imports it directly and embeds it
as `build_options.version`, which `butter --version` prints. Before
tagging a release, bump `.version` in `build.zig.zon` to match the tag
you're about to push (a commit, not part of the release automation
itself).

Tagging a commit `vX.Y.Z` and pushing the tag triggers
`.github/workflows/release.yml`, which:

0. Verifies the tag's version (`vX.Y.Z` -> `X.Y.Z`) matches
   `build.zig.zon`'s `.version`, failing the release before anything is
   built or published if they've drifted apart — the only thing keeping
   a tag and the version binaries self-report in sync.
1. Builds stripped `ReleaseFast` `butter` and `butter-lsp` binaries for
   the target triples in `build.zig`'s `release` step (`zig build
   release`) and publishes archives of them to a GitHub Release.
2. Packages [editors/vscode-butter](editors/vscode-butter/) into a
   `.vsix` per platform (each bundling that platform's `butter-lsp`,
   staged via `scripts/stage-lsp-binary.js`), uploads those to the same
   GitHub Release, and — if the `VSCE_PAT` repo secret is set — publishes
   them to the VS Code Marketplace under the `zbutter` publisher. The
   extension's published version always tracks the tag, regardless of
   the `version` checked into `editors/vscode-butter/package.json`.

Publishing to the Marketplace requires a one-time setup: a Marketplace
publisher named `zbutter` and a Personal Access Token stored as the
`VSCE_PAT` repo secret. Without that secret, the workflow still runs the
GitHub Release steps and simply skips the Marketplace publish step.
