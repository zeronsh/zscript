# Implementation status

The spec (`spec/zlang-design.md`) describes the design. This file describes the code. When they disagree, this file says how and why.

## Working now (bootstrap slice)

| Area | What works | Where |
|---|---|---|
| Lexer and parser | The full surface syntax of §2 except the items listed under "Not yet". Free-form with the one newline rule; `else if` chains; `do` blocks, `x =>` and `=> e` lambdas and `.field` accessors; records with punning and spread; `a..b` and `a..=b` ranges; string interpolation; typed holes | `zlang/syntax/` |
| Foreign idioms | About 40 constructs from other languages diagnosed with targeted fixes (§13.3) | `zlang/syntax/` |
| Inference | HM with levels and generalization of `fn` declarations (top-level and local) in SCC order; row-polymorphic records; effect rows with scoped labels; containment checks (`require_row`) for calls; numeric, ordering and concatenation constraints with defaulting | `zlang/check/` |
| Effects (typing) | Lexical capability semantics (§4.2): lambdas capture their effects, latent effects come from expected parameter types (`body: () -> Unit ! {Break}`), and effect variables tunnel. Named handlers with parameters and `value` clauses; inline clauses; dependency wiring between the handlers in one `handle`; completeness checks with generated stubs | `zlang/check/infer.odin` |
| Patterns | Constructors, literals, records, lists with `...rest`, wildcards; Maranget exhaustiveness with a concrete witness; unreachable-arm warnings | `zlang/check/exhaust.odin` |
| T0 evaluator | A CEK machine with an explicit frame list; proper tail calls; capability lists carried by the lexical environment; tail-resumptive, abortive and control clauses; continuations frozen by value and thawed fresh on every resume, so multi-shot works and each resumption gets isolated locals; `Int` overflow, division and index defects; fuel | `zlang/t0/` |
| Prelude | `Console`, `Fail`, `Break`, `Continue` and `Escape` effects; `Option`, `Result` and `Range`; `loop`, `while`, `for`, `escape`, `break`, `continue`; list, string, option and number methods, all written in Zlang | `std/prelude.zl` |
| Tooling | `zl run`, `check`, `sig`, `test`, `type`, `explain`, `codes`, `idioms`, each with `--json` where it applies; stable diagnostic codes with `zl explain` entries | `zlang/cli/`, `zlang/diag/` |

## Deviations from the spec (deliberate, temporary)

| Spec | Bootstrap | Why / plan |
|---|---|---|
| Flat post-order parse tree, `u32` handles throughout (§7.3) | Pointer AST; types are `u32` handles | The goal so far was semantics. The production front end replaces the AST behind the same checker interface. |
| `x.f()` resolution deferred to the end of the SCC (§2.7) | Resolved eagerly; ambiguity on an unknown receiver is Z0210 with an annotation fix | Challenge register row 42. Regret audit trigger recorded. |
| Restrictable variant sets on `Fail<T[...]>`, with handling that subtracts constructors (§5.3) | `Fail<E>` covers the whole error type. Inline clause parameters are names, not refutable patterns. | Needs Boolean unification over constructor sets. |
| `Fail` entries keyed by the head of the error type (§5.3) | Keyed by effect name, so one function can't raise two *different* error types | Comes together with restrictable variants. |
| Control-flow linearity qualifiers (§5.5), escape modes (§2.4), capability classes enforced statically (§4.4) | Not checked. T0 reports a scoped-control effect used after its handler ends as defect Z0907 at run time. | Next type-system milestone. |
| No assignment to captured variables from escaping closures (§2.3) | Allowed: T0 environments are shared by reference | Needs escape-mode inference. |
| Rose-style row mapping (§5.6), abilities (§3.8), `distinct` types, tuples, named arguments, `import`/`export` | Not yet; each reports a clear diagnostic where one applies | Planned. |
| T0 reclaims memory | Popped frames are recycled; environments and values are never freed (one process arena) | T0 is the oracle, not a production tier. Perceus belongs to the real tiers. In practice about 0.5 KB per function call. |
| Concurrency, fibers, hot reload, ZBC, T1–T3, embedding ABI | Not started | Spec §18 milestones M3–M8. |

## Not yet (by spec section)

§3.2 fixed-width numerics and SIMD types · §3.7 distinct types · §3.8 user abilities · §5.3–5.6 as above · §6 fibers, scopes and parallelism · §7.2 incremental compilation · §8 ZBC and every tier above T0 · §10 Perceus · §11 hot reload · §12 modules and the embedding ABI · §13 `zl fmt`, idiom lints, `sig --diff`, `--allow`, `--trace`, `lsp`, `mcp`.

## Verifying

```
ODIN=/path/to/odin ./build.sh      # builds bin/zl
tests/run.sh                       # regression suite: golden outputs and expected diagnostic codes
```
