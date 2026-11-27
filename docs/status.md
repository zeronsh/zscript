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
| ZVM bytecode VM (T1p) | Register VM in portable Odin: typed opcodes; Lua-style argument windows; guaranteed tail calls; closures that capture values, with boxes only for captured-and-assigned variables; handle bodies run in prompt frames; abortive clauses unwind; control clauses copy the frames and registers out to a continuation, and every resume thaws a fresh copy (boxes created inside it are copied too). It is the default engine (`--engine t0` selects the oracle). Every run test executes on both engines against the same golden output. | `zlang/zvm/` |
| T0 evaluator | A CEK machine with an explicit frame list; proper tail calls; capability lists carried by the lexical environment; tail-resumptive, abortive and control clauses; continuations frozen by value and thawed fresh on every resume, so multi-shot works and each resumption gets isolated locals; `Int` overflow, division and index defects; fuel | `zlang/t0/` |
| Prelude | `Console`, `Fail`, `Break`, `Continue` and `Escape` effects; `Option`, `Result` and `Range`; `loop`, `while`, `for`, `escape`, `break`, `continue`; list, string, option and number methods, all written in Zlang | `std/prelude.zl` |
| Tooling | `zl run`, `dev`, `check`, `sig`, `test`, `type`, `diff`, `explain`, `codes`, `idioms`, each with `--json` where it applies; stable diagnostic codes with `zl explain` entries. `zl diff old new` or `zl diff file --git REV` gives the capability diff of §13.5 (signatures plus effects gained or lost). `--allow` gives capability-scoped runs, refused statically (Z0430). `--trace` writes JSON lines for every host-boundary effect. `zl fmt` is the zero-options canonical layout: indentation derived from block structure, comments and strings untouched, idempotent, and the suite requires every repo `.zl` file to be canonical. | `zlang/cli/`, `zlang/diag/`, `zlang/format/` |

## Deviations from the spec (deliberate, temporary)

| Spec | Bootstrap | Why / plan |
|---|---|---|
| Flat post-order parse tree, `u32` handles throughout (§7.3) | Pointer AST; types are `u32` handles | The goal so far was semantics. The production front end replaces the AST behind the same checker interface. |
| `x.f()` resolution deferred to the end of the SCC (§2.7) | Implemented by re-inferring the SCC with learned hints. Z0210 only when the receiver is never determined. | Constraint-worklist deferral if re-inference ever shows up in profiles (regret audit). |
| Restrictable variant sets `Fail<T[...]>` (§5.3) | `Fail<A \| B>` is a union keyed by type head. Clauses are refutable patterns; unmatched errors are forwarded at run time. A type leaves the signature when its clauses are exhaustive. Partial handling keeps the whole type (no `UserError[NotFound]` subsets yet). | Constructor-set rows with Boolean unification (Flix) are the next refinement. |
| Escape modes (§2.4) and capability classes (§4.4) | Static escape pass: parameter modes computed to a fixpoint; first-class closures may not assign captured variables (Z0420) or capture scoped-control capabilities (Z0421); requirements propagate through signatures (`needs_first`). **Boundary:** arguments passed through *function values* are treated as blocks, so a higher-order chain that stores a callback is caught at run time instead (Z0907). | Mode polymorphism in function types closes the boundary. |
| Control-flow linearity qualifiers (§5.5) | Not checked (no affine resources exist yet) | Lands together with native resource handles. |
| Tuples, named arguments, `type X = T`, `distinct`, `import`/`export` | Implemented. Tuples are records `{_0, _1}`; named arguments are a trailing record; modules prefix functions and values; types, constructors, effects and handlers are global. | Per-module type namespaces when real packages need them. |
| Rose-style row mapping (§5.6), abilities (§3.8) | Not yet | Planned. |
| T0 reclaims memory | Popped frames are recycled; environments and values are never freed (one process arena) | T0 is the oracle, not a production tier. Perceus belongs to the real tiers. In practice about 0.5 KB per function call. |
| ZVM memory (§10) | Precise mark-sweep collection at instruction safepoints: objects carry headers, roots are the live register window, frames, capability chains, continuations and cached values, and stale registers are cleared at every collection. Verified with `ZVM_GC_STRESS=1` (collect at every safepoint) under AddressSanitizer across the suite. **Deviation:** the spec calls for Perceus RC with reuse and no tracing collector. | Perceus needs ownership analysis on a Core IR; the collector is the interim. |
| ZBC as a serialized, verified artifact (§8.7); T1 generated interpreter; T2/T3 | The bytecode exists only in memory | Spec §18 M3 and M6–M7. |
| Fibers and structured concurrency (§6) | Root effect `Async`: `spawn`, `join`, `yield`, `sleep`, `now`, `cancel`, `status`, unbounded channels, `Async.scope` (waits for its children), `Async.all`; the program is the root scope. Suspended fibers are frozen continuations on the shared register stack, resumed one-shot. Scheduling is deterministic (FIFO plus a virtual clock; `--real-time` really sleeps). Deadlock is defect Z0915 and points at a waiting fiber. Identical semantics in both engines. | Cancellation is cooperative only at suspension points, and a scope does *not* yet cancel its siblings when one fails (§6.2 fail-fast); single worker thread; no I/O effects yet. |
| Hot reload (§11) | Generations with stable slots: every top-level fn has a slot keyed by its module-qualified name. A call from generation *g* runs the callee's newest body when the interface hash (signature plus parameter modes) is unchanged; otherwise it stays on *g*'s version, so incoherent calls can't happen. Running frames finish their own code (drain), and state in fibers, `Ref`s and channels is preserved. Constructor identity is stable across generations; values whose type changed incompatibly raise Z0909. A failed compile keeps the old version running. `zl dev file.zl` watches the file and streams output; `--reload-with v2.zl --reload-at T` swaps deterministically at virtual time T (tested). | Not yet: GumTree site IDs and UI state cells (§11.2); `Reload.migrate` and automatic migrations (§11.4); upgrading suspended frames (§11.5); epoch reclamation of old generations, which are never freed; closures created by old code always run their old code. T0 has no reload. |
| Embedding ABI | Not started | Spec §18 M8. |

## Measurements (this machine, 2026-11-27; `/usr/bin/time`, single runs)

| Program | ZVM | T0 | CPython 3 |
|---|---|---|---|
| `fib(30)` (1.6M calls) | 0.10 s, 3.5 MB | 0.72 s, 718 MB | 0.10 s, 10 MB |
| 3M-iteration tail-recursive count plus a 200k `for` loop | 0.34 s, 20 MB | 2.07 s, 1.6 GB | — |
| The same with a 2M `for` loop | 2.16 s, 20 MB (flat) | — | — |

These are bootstrap numbers for the portable switch-dispatch interpreter, not the targets in §14. The `for` loop costs about 1 µs per iteration because each iteration installs a `Continue` handler. That is exactly what the guaranteed loop specialization of §8.5 removes, and it isn't implemented yet.
