# Zlang (zscript)

A statically typed, effect-inferred, embeddable application language implemented entirely in Odin, with its own execution engine (ZVM). The design source of truth is `spec/zlang-design.md`.

## Governing standard (from the project owner, verbatim; it applies to every change, to the end)

> "To be boundlessly ambitious is to strive for a design without caveats, even knowing perfection is impossible.
>
> I want you to challenge every assumption, eliminate every unnecessary compromise, and push the design until there's nothing left you wish you'd done differently."

What this means in practice:

- Challenge every assumption, including the ones written in the spec. When a decision changes, update the spec's **Challenge register** (§0) and its **Decisions** table (§16).
- Don't use caveats to avoid deciding. When a question is open in research, choose an answer, cite the prior art, and write down the fallback together with the measurable criterion that would trigger it.
- Ambition belongs in the design and honesty belongs in the claims. Never present a target as a result, and never invent a benchmark number.
- Before calling anything done, do a regret pass: "what would I wish I'd done differently?" Then fix what it finds.

## Working in this repo

- Build: `ODIN=<path to odin> ./build.sh` produces `bin/zl` (`OPT=minimal` builds faster). Test: `tests/run.sh`. Every change must keep the suite green. After editing `std/prelude.zl`, run `tools/gen_prelude_graph.sh` to regenerate the prelude's call graph (the suite fails while it is stale). New semantics get a test in `tests/run/` (golden `.out`) or `tests/check/` (`-- expect-codes:`).
- Performance work: `ZL_TIMINGS=1 zl check f.zl` prints the front end's phases; `ZL_PROF=out.txt zl …` then `tools/selfprof.py out.txt --exe bin/zl` gives a sampled profile (`perf` isn't permitted here); `ZL_ALLOC_SITES=1` counts a load's allocations by the source line that made them. In Odin a `context` assignment lasts only until the end of its block (`if … do` is a block): set allocators at procedure scope.
- A new builtin is appended to `BUILTINS` (`zlang/zvm/compile.odin`) and to the `Builtin` enum (`zlang/zvm/builtins_gen.odin`) in the same place, declared in `check.odin`, and implemented in both engines (`zvm/vm.odin` by code, `t0/builtins.odin` by name).
- Layout: `zlang/syntax` (lexer, parser, AST), `zlang/check` (inference), `zlang/t0` (reference evaluator), `zlang/diag` (diagnostics and code catalog), `zlang/cli` (`zl`), `std/prelude.zl`.
- `docs/status.md` must stay truthful about what is implemented and where the code deviates from the spec.
- Agents are first-class users (spec §13). Every new diagnostic gets a stable code, an entry in `zlang/diag/codes.odin` with an idiomatic example, and a structured fix wherever one is possible. Codes are never reused.

## Hard constraints

- Implementation language: Odin. No LLVM dependency. No Luau backend and no Luau compatibility constraints.
- Priorities: execution speed, compile latency, minimal memory, zero idle CPU, and first-class hot reload.
