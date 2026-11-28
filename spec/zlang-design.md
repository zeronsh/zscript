# Zlang — Language Design Specification

*Draft 0.2 · supersedes Draft 0.1 · 2026-11-27*

> The simplicity of Lua, the algebraic effects of Koka, the inference of ML, the composability of Effect.ts, and an execution engine built for instant hot reload and near-native speed, implemented entirely in Odin.

**The standard this document is held to:**

> *To be boundlessly ambitious is to strive for a design without caveats, even knowing perfection is impossible. Challenge every assumption, eliminate every unnecessary compromise, and push the design until there's nothing left you wish you'd done differently.*

How to read it. §0 lists every assumption in Draft 0.1 and the verdict on each. §1–§15 are the revised design. §16 is the decision table. §17 is the regret audit, which names each remaining risk together with the measurable trigger for its fallback. §18 is the build order. Performance figures marked **target** are acceptance criteria, not measurements.

Luau is out of scope entirely: there is no Luau backend and no design constraint inherited from it. Luau and LuaJIT appear only as performance baselines and as prior art.

---

## Contents

- §0 Challenge register
- §1 Principles and the cost model
- §2 Surface language
- §3 Types
- §4 Effects: semantics
- §5 Effects: typing (rows, errors, modes, linearity)
- §6 Concurrency, parallelism, resources, determinism
- §7 Compiler architecture
- §8 Execution engine
- §9 Effect implementation
- §10 Memory
- §11 Hot reload
- §12 Modules, embedding, security
- §13 Designed for agents
- §14 Performance targets and benchmarks
- §15 Verification
- §16 Decisions
- §17 Regret audit
- §18 Build order
- §19 A complete application
- §20 The scripting surface (entry and exit, host capabilities, standard library, interop, observability, packages)
- §21 References

---

# §0 Challenge register

Every load-bearing assumption in Draft 0.1, with a verdict. **Kept** means it survived the challenge. **Changed** means the replacement is better on every axis we care about. **Strengthened** means the goal is kept and its guarantee is raised. **Removed** means it was a compromise, or redundant.

| # | Draft 0.1 assumption | Verdict | Why |
|---|---|---|---|
| 1 | Luau is an optional backend | **Removed** | It adds semantic drag for no benefit to the goal. |
| 2 | LLVM is an optional backend | **Removed** | We own every backend. LLVM's compile latency and dependency weight conflict with the goals. An optimizing tier we don't control is a ceiling. |
| 3 | Twelve structural keywords | **Kept** | `for`, `while`, `return`, `break`, `try`, `async`, `await`, `var`, `let`, `class` and `import` all become library functions or effects (§2.6). |
| 4 | "Bindings are immutable by default" | **Changed** | Values are immutable, but local variables can be reassigned. This is *mutable value semantics* (Hylo, Swift). Accumulators, loops and `x.field = v` work without aliasing, and in-place updates are guaranteed when a value is uniquely owned (§2.3, §10.2). |
| 5 | `do name` one-line callback shorthand | **Removed** | It duplicates passing the function: `ui.button("Send", send)`. `do` now always opens a block that `end` closes, so the parser needs no line-sensitivity rule. |
| 6 | Three lambda forms (`do \|x\|`, `x => e`, named) | **Kept + sharpened** | Added `.field` accessor functions (`users.map(.name)`) and `=> e` thunks. |
| 7 | PascalCase as a *convention* | **Strengthened** | Capitalization is now *lexical*. Capitalized identifiers name types, effects, constructors and handlers, and lowercase ones name values. Patterns parse without symbol lookup. |
| 8 | "Tail calls optimized where semantically valid" | **Strengthened** | Every call in tail position is a *guaranteed* proper tail call. Loops are library functions, so this is the language's iteration guarantee. |
| 9 | HM with let-generalization everywhere | **Changed** | Only `fn` declarations are generalized. Local value bindings stay monomorphic ("Let should not be generalised"). This is faster and more predictable, and almost nothing is lost. |
| 10 | Koka-style *dynamically scoped* handlers (nearest handler on the stack) | **Changed** | Handlers are now *lexically scoped* and passed as capabilities (Effekt, System C, Lexa), and effect variables *tunnel* (Zhang & Myers). There is no accidental handling and no stack search. Every operation resolves to a known slot, which makes evidence passing exact (§4). |
| 11 | `Fail<A \| B>` "open variant rows" (left unspecified) | **Changed → specified** | Errors are *restrictable variants*: a nominal type indexed by a set of constructors (Flix). Handling a constructor subtracts it from the set (§5.3). |
| 12 | Handler composition: "later handlers surround earlier ones" | **Changed** | Handler lists are wired *by dependency* (like Effect.ts Layers): each handler's typed requirements are met by other handlers in the list or by the context. Order matters only when two handlers handle the same effect, and that case must be written out (§4.6). |
| 13 | First-class handlers (typing left open) | **Changed → specified** | There are three *capability classes*: service, root control and scoped control. Service and root capabilities are first-class and may escape. Scoped-control capabilities are second-class, so the type system forbids them from escaping (§4.4). This resolves 0.1's open "deferred handler lifetimes" problem. |
| 14 | Multi-shot vs linear resources ("must track", unspecified) | **Changed → specified** | Effect-row entries carry a *control-flow linearity* qualifier (Tang et al., POPL 2024; Affect, POPL 2025). It is inferred, and a multi-shot handler applied where an affine value is live across the operation is a type error (§5.5). |
| 15 | `Async.all({users: Users.list, ...})` returns an inferred record | **Strengthened** | This needs mapping over rows, which HM plus rows cannot type. We add Rose-style row mapping and folding as a *decidable* primitive (§5.6). 0.1 assumed it without the machinery. |
| 16 | Overloading via "constrained inference" (unspecified) | **Changed → specified** | *Abilities* (Roc): single-parameter, coherent, no overlap, no higher kinds. Eq, Ord, Hash and Show are derived structurally (§3.8). |
| 17 | Structural records with polymorphic field access | **Kept + specified** | Canonical layouts. Polymorphic access compiles by *index passing* (Ohori 1995), and the optimizer specializes it away (§8.2). |
| 18 | Errors only | **Strengthened** | Errors and defects are distinguished, as in Effect.ts's `Cause`. Overflow, out-of-bounds and explicit `panic` are defects: they are kept out of effect rows and handled by supervisors (§5.4). |
| 19 | `Int` overflow "documented behavior" | **Changed → decided** | `Int` = `I64` and *traps* on overflow. Wrapping operators `+% -% *%` exist (Zig). Floats are IEEE-754 with no contraction and no fast-math, and so are bit-deterministic across backends. |
| 20 | Async without coloring | **Kept** | It is implemented through capability classes, so suspension costs nothing where it can't happen. |
| 21 | Four execution tiers | **Changed** | The interpreter and the baseline JIT are *generated from one set of opcode semantics* by our own backend (V8 Ignition, LuaJIT DynASM, Deegen, copy-and-patch). A plain Odin interpreter covers portability, and a definitional evaluator is the oracle (§8.4). |
| 22 | Bytecode is the hot-reload mechanism | **Kept (0.1 already corrected this)** | Generations are *snapshots*: a fiber observes exactly one code generation at a time, so a half-reloaded program can't be observed by construction (§11.3). |
| 23 | Stable identity = declaration path | **Strengthened** | Identity is the *name slot*, version is a *content hash* (Unison), and call sites, state cells and perform sites get edit-stable IDs from tree diffing (GumTree) (§11.2). |
| 24 | Continuations: growable frames, "transfer ownership", COW for multi-shot | **Changed → unified** | *Copy-out continuations* (Loom-style lazy thaw, Go-style stack-pointer relocation). Frames run on a contiguous native stack. On capture, only the *live* slots are frozen into an immutable heap object. One-shot moves it and multi-shot re-thaws it. One mechanism covers both (§9.4). |
| 25 | Hybrid memory with "incremental cycle collection or tracing" | **Changed** | There is no tracing GC. Perceus RC with borrow inference and reuse, plus *type-directed* cycle collection: only types that can form cycles ever become collection candidates, so code that can't create cycles pays zero (§10.4). |
| 26 | Selective monomorphization | **Changed → specified** | Code is specialized per *layout class*, not per type (levity polymorphism). Generic code receives layout descriptors, as Swift passes value witnesses. The number of code copies is bounded by the number of distinct layouts, not by the number of type instantiations (§8.3). |
| 27 | `List<T>` "contiguous where applicable" | **Strengthened** | `List<T>` is *always* a contiguous array with value semantics and is updated in place when unique. Persistent vectors are a library type (§10.2). |
| 28 | Module init: "no effectful init unexpectedly" | **Strengthened** | Top-level bindings must be *pure* (their effect row is empty), so module initialization *cannot* perform effects. They are evaluated at build time into an mmap-able image (§12.1). There is also no global mutable state (§12.1). |
| 29 | "Static effects are not sufficient for a sandbox" | **Changed** | With lexical capability passing, no ambient authority, verified bytecode and no FFI in plugins, the language *is* an object-capability system. What remains is resource exhaustion (budgets) and side channels (process isolation tier) (§12.4). |
| 30 | Hot reload of fibers: preserve, restart, upgrade, drain | **Kept + specified** | Upgrade uses the *same frame-state metadata* as deoptimization, debugging and continuation capture. Four features share one mechanism (§11.5). |
| 31 | Concurrency only | **Strengthened** | The design adds *parallelism*, made data-race-free by construction: shared values are immutable and atomically refcounted only when actually shared, mutable state is fiber-confined, and parallel work must have `Send` captures (§6.4). |
| 32 | Not addressed | **Added** | *Deterministic replay.* All nondeterminism goes through handlers, so recording effect results at the host boundary reproduces any session exactly. This enables time-travel debugging, edit-and-replay and simulation testing (§6.6). |
| 33 | Incremental compilation "similar to rustc" | **Changed** | Content-addressed, query-based, with early cutoff on *interface hashes* and inlining dependencies recorded per optimized body (Salsa, Unison, Build Systems à la Carte) (§7.2). |
| 34 | Seven-stage IR pipeline | **Changed** | The cold path is Source → flat tree → typed tree → Core → bytecode. SSA is built *only* for code that tiers up, from bytecode plus profile, as JSC and V8 do. The fewest IRs on the hot path give the fastest edit loop (§7.4). |
| 35 | Minimal VM < 256 KB, suspended fiber < 512 B | **Strengthened** | **Targets:** VM < 32 KB, suspended fiber ≤ 128 B in the reference case (§14). |
| 36 | Scheduler owns the event loop | **Changed** | When embedded, the VM *never blocks* and spawns no threads unless configured. It exposes one waitable OS handle and a next-deadline value, and the host drives it (§12.3). |
| 37 | Handler syntax `value(result) then ...` | **Changed** | Every handler clause is an `fn`, so the return clause is `fn value(result) ... end`. One clause syntax. |
| 38 | Resource cleanup only through `Scope.onClose` | **Strengthened** | Affine resources close themselves deterministically at the end of their lexical scope (RAII). `Scope.onClose` remains for ad-hoc cleanup (§6.5). |
| 39 | Algebraic subtyping (MLsub / MLstruct) was not considered | **Considered, rejected** | Rows give the same expressiveness for records and errors, keep types canonical for interface hashing, and keep layouts exact for codegen. Width subtyping forces dynamic field lookup or coercions (§3.1). |
| 40 | Divergence tracking (Koka's `div`) was not considered | **Considered, rejected** | It adds noise to every signature. Compile-time evaluation uses fuel instead, and the optimizer runs its own termination analysis. |
| 41 | Not addressed: who writes the code | **Added** | Agents are primary authors and reviewers. The toolchain has a JSON diagnostics contract with fixes, recovery from foreign-language idioms, typed holes, interface views and capability diffs (§13). |
| 42 | `x.f(...)` resolution deferred "to the end of the SCC" (§2.7) | **Kept, implemented as re-inference** | An ambiguous method call on an unknown receiver records the receiver. If the pass learns its type later, the SCC is re-inferred with that resolution as a hint (at most three passes, and the failed pass's diagnostics are discarded). Z0210 remains only when nothing ever determines the receiver. |
| 43 | `Map<K, V>` preserves insertion order and uses open addressing (§3.5) | **Changed** | A **persistent sorted map** (AVL tree, written in Zlang in the prelude). It is just as deterministic, with no hash seeds and no `Hash` ability needed. It gives value semantics with O(log n) path copying, which a hash table can't offer without uniqueness information, and iteration is in key order. Keys use the derived structural ordering of §3.8. Fallback: a HAMT when Perceus provides uniqueness, if profiles show map operations dominating. |
| 44 | Hot reload: any interface-compatible call reaches the newest body | **Corrected to the spec** | A reload that changes at most one body publishes immediately. Larger reloads are snapshots that old frames never mix with (§11.3). An earlier implementation was weaker than this spec, and the regret pass caught it. |
| 45 | Errors as restrictable variants `T[A \| B]` (§5.3) | **Staged** | The implemented stage is a union *of error types* keyed by head constructor (`Fail<UserError \| DbError>`). A type leaves the signature when its clauses are exhaustive, and unmatched errors are forwarded at run time. A catch-all over an unknown union receives `Error<U>`, and `fail(e)` re-raises `U` precisely. That makes error-polymorphic library functions (`Async.retry`) exact. Constructor-level sets remain the target. |
| 46 | `fail` as an ordinary prelude function | **Changed** | `fail(e)` is resolved where it is called, as `Fail.raise(e)`, so the error's type is always known at the raise site. A generic `fn fail(e)` would hide the type behind a variable. |
| 47 | Tuples and named arguments as separate features | **Changed** | A tuple `(a, b)` is the record `{ _0: a, _1: b }` (printed as a tuple, its fields written `t.0`, `t.1`), and named arguments are a trailing record argument. That removes two features with nothing lost; structural records already provide both. |
| 48 | Fibers via root effects `Suspend`/`Spawn`/`Cancel` (§4.4) | **Changed** | There is one root effect, `Async` (`spawn`, `join`, `yield`, `sleep`, `now`, `cancel`, `status`, channels, scopes). Its native handler is the scheduler. `Async.retry`/`race`/`timeout`/`all`/`scope` are prelude functions. |
| 49 | Host I/O descriptors (§12.2) | **Staged** | Root effects `Fs`, `Env` and `UiCells` are native handlers gated by `--allow`. Native operations return `Result`, and prelude wrappers (`Fs.read`) turn errors into typed `Fail<IoError>`. Embedding hosts register further effects through `zl_register_effect`, with arguments checked at the typed boundary (Z0940). |
| 50 | Interim memory management | **Bootstrap deviation** | The VM uses a precise mark-sweep collector at safepoints until Perceus lands (§17). Collection is exact: roots are registers, frames, capability chains, continuations, fibers and cached values, verified under AddressSanitizer with collection at every safepoint. |
| 51 | UI components named in PascalCase vs lexical capitalization (§2.1, §7) | **Reconciled** | Top-level functions may be capitalized. Capitalization only disambiguates patterns, and functions never appear in patterns. |
| 52 | `Fiber<T, E>`, with `join()` re-raising the child's failure; spawning into an ambient scope (§6.2, Draft 0.2) | **Changed** | Typing the fail-fast rule exposed a soundness hole: a scope re-raises a child's failure that its block never joined, so the block's type must already contain it. The scope is now a lexical capability `Spawn<E>`. `Async.spawn` performs it, the scope's `E` collects every child's errors, `join` never fails, and the root's `Spawn` has an empty `E` (Z0431). The owner is interrupted by raising through the scope's own `Fail` capability, so no new runtime unwinding mechanism is needed. Prior art: Trio nurseries, Kotlin `coroutineScope`, Effekt capabilities. |
| 53 | Printed types are documentation only | **Strengthened** | Everything `zl sig` prints parses as an annotation: `Fail<A \| B>` is accepted syntax. A named function passed where a block with latent effects is expected means the block `(x) => f(x)`. A typed `Fail` clause around a call of a parameter declared `Fail<e>` extends that union instead of warning. Agents can copy what the tools show. |
| 54 | Migrating live values of a changed type (§11.4): rules keyed by "the type" | **Specified** | Records are structural, so the runtime attributes a live record to a named type by its exact field set, and refuses the reload when two changed types share one. The census runs after a full collection, so "no live value uses it" is exact. An explicit `Reload.migrate` rewrites values that old code may still read, so it waits for coherence (no active code of the running version) rather than breaking running code. A refusal is all or nothing (Z0960). |
| 55 | Option fields need a default to be omitted | **Changed** | An `Option<T>` field without a default starts as `None` on construction, which is exactly what a reload gives a newly added `Option` field (§11.4). One rule, two places. |
| 56 | First-class handler values: a new runtime object kind (§4.4) | **Specified** | A service handler value is a *record of closures*, one per operation, built by a synthesized factory `H.$new(params)` that runs the initialization. The factory is checked lazily, the first time the handler is used as a value. Installing the value turns each closure into a tail clause that keeps the capabilities it captured. Calling `db.find(42)` is a field call. No new runtime object kind exists, the escape analysis covers values unchanged (Z0421), and ZBC gains only a clause kind. |
| 57 | Hand-written Show/Ord/Eq instances (§3.8) | **Specified** | On a variant type they apply everywhere, generic code included, because a variant value carries its type and the runtime dispatches on it (no dictionary is needed for the derived abilities). Records are structural, so an instance on a record type alias can't apply implicitly. Z0435 says so rather than making the result depend on static types. `==` follows a hand-written `compare` unless `eq` is also written, so the two can't disagree. |
| 58 | Restrictable variants via Boolean unification (§5.3) | **Simplified** | Constructor sets are rows of constructor labels joined by ordinary row unification. A handled body's set is final when its remainder is forwarded, so subtraction is plain set difference, and a declared set ("at most these") widens at call sites. This covers the §5.3 examples without a Boolean solver. Fallback: Flix-style Boolean unification, adopted when a correct program is rejected by the row encoding (watch for set errors inside recursive components). |
| 59 | Abilities compile to dictionary passing (§3.8) | **Staged** | The bootstrap dispatches an ability call on the receiver's run-time type: variant values carry their type, and built-ins have fixed ones. Typing is the full qualified-type discipline: constraints are generalized, instantiated, and checked at concrete types. Only variant and built-in types can implement abilities, because a record value has no run-time type. Dictionary passing with specialization (§8.3) belongs to the optimizing tiers, which would also lift the record restriction. |
| 60 | Ad-hoc cleanup as `Scope.onClose(f)` (§6.5) | **Changed** | Cleanup is lexical: `ensure(cleanup) do … end`, a prelude function, attaches it to the block's frame. It runs on return, on every abortive unwind past the frame, and when the fiber is cancelled, innermost first. A scope-level registration would decouple cleanup from the code that acquired the resource. Cleanups may not suspend (Z0918). Affine resources (§5.5) will close through the same mechanism. |
| 61 | String indexing by byte offsets (§2.8) | **Changed** | `len`, `slice` and `indexOf` count Unicode scalars. Byte offsets would let any slice split a UTF-8 sequence, and every API would then need a validity check or a defect. Agents reason about characters. The cost is O(n) slicing of non-ASCII text. Fallback, if profiles show it: an ASCII flag on string objects (one pass at creation) makes ASCII strings O(1), and `Bytes` gives byte-level access. |
| 62 | Primitives `Char`, `Bytes`, `I8`…`U64`, `F32` (§3.2) | **Changed / staged** | No `Char`: a character is a one-scalar `String` (`s.chars()`), with `codes()` and `String.fromCodes` for code points. A separate type would double the text API for no gain in an application language (Python and JavaScript manage without one). `Bytes` and the sized numeric types are staged to the native-buffer and FFI milestone, where their widths matter (host data, binary I/O, numeric kernels in T3). Until then `Int` (`I64`) and `Float` (`F64`) are exact for every program the bootstrap can express. Trigger: the first host or file API that exchanges binary data. |
| 63 | `Row.map` / `Row.fold` with Rose-style typing (§5.6) | **Staged** | The motivating case, `Async.all` over a record of thunks, is typed exactly by elaborating it into a supervised scope with one fiber per field and a record of their results. No type-level row functions are needed. General `Row.map`/`Row.fold` (for `Json.decode` of records and form builders) arrive with their first consumer. |
| 64 | Parallel workers share immutable values through refcounts that turn atomic when shared (§6.4) | **Bootstrap deviation** | Under the tracing collector, each worker has its own heap and VM, and values cross by deep copy (in, and back in order). Each object records its heap and a collector marks only its own, so threads never race on the heap. Send is checked as specified (no effects; no `Ref`, `Channel`, `Fiber` or function captured). Copying costs O(input + output) per call. Under Perceus (§10) the specified design (shared immutable values with atomic refcounts) replaces the copies. Until then, the copy cost is measurable and `Parallel.map` is for CPU-bound blocks. |
| 65 | Constructor names are global (implicit in §3.4) | **Changed** | A constructor belongs to its type, and its identity is `Type.Ctor`. A bare name resolves by uniqueness, then the expected type, then the current file; otherwise it is ambiguous (Z0211) and the fix qualifies it. Prior art: OCaml's type-directed disambiguation of constructors, Swift's `.case` against a contextual type, Rust's `Enum::Variant`. Global names would let one module break another by declaring a common name like `Timeout`, and qualification only on collision would make a constructor's identity depend on which modules exist, which hot reload cannot afford. Type names remain global across modules (see the regret table). |
| 66 | Affine resources, unspecified in mechanism (§5.5, §6.5) | **Specified / stage 1** | Ownership follows Hylo's parameter conventions and Rust's moves, both inferred. A parameter is *lent* unless the function moves it on some path, in which case it is a *sink*; sinks are inferred per SCC to a fixpoint, so signatures stay unannotated. Returning, storing, binding to another name and passing to a sink move a value; everything else lends it. An owned resource not moved on every path closes where its scope ends, through the same frame cleanup as `ensure` (register 60), with a drop flag only when some paths move it (Rust's drop elaboration). Generic code is checked by a hidden ability constraint `$Unrestricted` on any type variable the code copies or drops, so `twice(file)` is rejected at the call with the reason, and no kind annotations are needed (Linear Haskell and Austral need them). Stage 1 omits partial moves (out of fields or borrowed patterns), resources owned by handlers, and the `E¹` qualifiers; trigger for the next stage: the first resource-owning handler (`Postgres`) or the first multi-shot handler applied to resource code. |
| 67 | The scripting surface was unspecified (no stdin, processes, paths, time, randomness, network, regex, formats, packaging) | **Specified (§20)** | A language for both standalone scripts and embedding needs a complete, small standard capability surface. Every host interaction stays an effect (no ambient authority), so `--allow`, traces and replay cover all of it. Each entry in §20 states its decision, prior art and fallback. |
| 68 | No bitwise operators; literal and escape syntax unstated (§2.1) | **Changed** | `&`, `\|`, `^`, `~`, `<<`, `>>` and `>>>` on integers, binding more tightly than comparisons (Rust, Go and Swift precedence, not C's). Hex, binary and octal literals, `_` separators, exponents; a fixed escape set with `\u{…}` and `\{`; shebang lines. |
| 69 | Interpolation only calls `Show` (§2.8) | **Changed** | Format specifications in holes (`{x:.2}`, `{n:08x}`), checked at compile time against the value's type. Python and Rust share the mini-language, so agents already know it. |
| 70 | Arithmetic closed to built-in numbers (§3.8) | **Changed** | Operators are abilities (`Add`, `Sub`, `Mul`, `Div`, `Rem`, `Neg`) taking and returning `Self`. Static at known types, constraints in generic code, `Int` by default. Split abilities rather than one `Num` (Rust's `std::ops`). |
| 71 | `main` unspecified; errors at the top had to be handled | **Changed (§20.1)** | `main` returns `Unit` or an exit status and may raise: the root handler prints the error with its trace and exits 1 (Rust's `main -> Result`). `Process.exit` unwinds and runs cleanups. `SIGINT`/`SIGTERM` cancel the root scope. |
| 72 | One `Console` effect for all terminal I/O | **Split (§20.2)** | `Console` (stdout), `Stderr` and `Stdin` are separate capabilities: output-only code can't read input, and a trace records stdin exactly. |
| 73 | Builders needed for O(1) appends before Perceus | **Replaced (§20.3)** | Frontier append: a string or list appends in place when no other value has appended past its length, which keeps value semantics without a uniqueness check (the BEAM's writable binaries, Go's `append`). No `StringBuilder` type. Fallback: a library `Rope`. |
| 74 | TLS strategy unstated | **Specified (§20.2)** | The platform's TLS (SChannel, Network.framework, OpenSSL or LibreSSL via `dlopen`): no binary cost, the OS certificate store, OS security updates. BearSSL by build flag where no system library exists. |
| 75 | `Json.decode` waited on general `Row.map` (§5.6) | **Specified (§20.3)** | Typed JSON and argument parsing are derived by type-directed elaboration from the expected type, for records, variants, primitives, lists, string-keyed maps and options. No annotations (unlike `serde`'s derive). |
| 76 | Packages: manifest and resolution unstated (§12.1) | **Specified (§20.6)** | A `package.zl` manifest that is a pure Zlang record; dependencies pinned by content hash with no version solver (Zig, Nix); a lockfile; module-qualified type identity; single-file images and executables (`zl build --exe`). |
| 77 | Nesting one level per callback (scopes, transactions, cleanups, handlers) | **Added: `use` (§2.4)** | A 13th keyword. `use [names =] expr` passes the rest of the block as the callback; `use handle H` handles the rest of the block. It is pure desugaring into an ordinary `do` block, so escape modes, effects and linearity apply unchanged (Gleam's `use`). It is not `with`, which ends multi-line `handle` bodies. Inline clauses are excluded, because their answer would replace the rest of the block. |
| 78 | Constants live in modules only | **Added (§20.3)** | `Type.name = value` declares a pure top-level constant keyed by its type and read as `Type.name` (`Float.pi`, `Int.maxValue`), so the numeric library has one place to look instead of a separate `Math` module. Constants and methods share the `Type.` namespace, which is why the integer bounds are `maxValue`/`minValue` beside the `min`/`max` methods (Kotlin's naming). |
| 79 | Named arguments are a structural record (§3.3) | **Strengthened** | When a function's last parameter has a declared record type, named arguments build that record with its field defaults, and the argument may be omitted when every field has a default or is an `Option`. Options APIs (`Process.run(cmd, args, cwd: dir)`) then need no builder types or overloads (Python's keyword arguments, Swift's default arguments), and the signature still shows one parameter of one type. |
| 80 | Each handle type had its own read and write methods; HTTP bodies and channels were all-or-nothing | **Specified (§20.2)** | `Reader` (`read`, `readLine`) and `Writer` (`write`) abilities over every byte handle, with helpers written once (`eachLine`, `readAll`, `pipeTo`, `writeText`). Using a held handle needs only `Async` and `Fail<IoError>`, because the handle is the capability (§12.4). `Http.stream` returns a resource that implements `Reader`; bodies are `Full(Bytes)` or `Streamed(writer block)`. Channels gain `bounded`, `close`, `next` and `each`. There is deliberately no `Stream<T>` combinator library: blocks already compose with control flow, cleanup and resources. |
| 81 | One global namespace shared by the prelude and programs | **Changed (§12.1)** | A program's top-level function or value shadows a prelude one of the same name; prelude code still resolves to its own. Without this, every function added to the prelude (or a private helper such as `check`) could break programs with Z0206. |
| 82 | `Bytes` (register 62) staged without an API | **Implemented (§20.3)** | An opaque prelude type over the engines' string storage, which holds any bytes: indexing (`b[i]`), shared slices, typed little- and big-endian accessors, `Bytes.build`, hex, Base64 (both alphabets), and `Fs.readBytes`/`Fs.writeBytes`. Only `toString` validates UTF-8. The constructor is unusable outside the prelude (Z0452), and the prelude's `_`-prefixed helpers are private, so no program can turn arbitrary bytes into a `String`. |
| 83 | Method calls make dependency components over-approximate | **Fixed (§7.5)** | Before inference a call `x.get()` must depend on every `T.get`, which merged unrelated methods into one component and typed them monomorphically (`Map.get` became `Map<String, Json>`). After a component is inferred, every call is resolved; if the resolved call graph splits it, the parts are inferred again separately, in dependency order, keeping the method hints already learned. Ordering stays conservative, and generality is exact. Cost: one extra inference of a component that splits, which is measured by the same deferred-method trigger (§17). |
| 84 | Keywords can't name record fields | **Changed (§2.1)** | Field positions (`x.end`, `{ type: 1 }`, record type fields, `.end` accessors) accept keywords, because real data has fields named `end`, `type` and `match`, and a field position can't be mistaken for the keyword. A keyword still can't name a variable, so the pattern shorthand `{ end }` asks for `{ end: e }`. |
| 85 | Typed decoding waited on general row mapping (§5.6) | **Implemented (§20.3)** | `Json.decode` and `Args.parse` take a hidden schema argument that the checker fills in from the expected type when the enclosing component is inferred, so decoding needs no reflection at run time and no annotation on the type. The schema covers records (defaults call the default functions, `Option` fields may be missing), variants, distinct types, tuples, lists, string-keyed maps, options and `Bytes`, and errors carry a JSON path. One decoder serves both: the command line becomes a JSON object first. Unknown or non-data types are Z0218 at compile time. |
| 86 | An undetermined receiver is an error (§2.7) | **Changed** | It defaults to `List` when `List` has the method, like numeric defaulting to `Int`, because every std method added under an existing name (`Channel.each`) would otherwise break code that called it on an unannotated list. Other ambiguities remain Z0210. |
| 87 | `zl run` used a virtual clock (§6.6) | **Changed** | `zl run` waits in real time; tests, replays and `--virtual-time` keep the virtual clock. A virtual clock under a script that runs real programs makes every timeout fire at once, so it was a caveat on every `Process` and `Net` program. Scheduling order is identical under both clocks, and a virtual clock that meets descriptors advances by the real time waited. |
| 88 | A spawned closure can never hold a resource (§6.5) | **Changed** | A fiber spawned into an `Async.scope` inside the owner's scope may borrow it, because the scope outlives the fiber (Trio's nursery rule). The capture check also covers every closure between owner and use, which closes a hole where a block inside a stored closure escaped it. |
| 89 | A `.zbc` image ran through a separate, thinner path | **Changed (§7, §20.1)** | The image records `main`'s effects, and running it goes through the same grant check, exit statuses, time and reports as source. A second path that skipped `--allow +Process` was a capability hole. |
| 90 | A program's type with a prelude type's name was a duplicate declaration (Z0206) | **Changed (§20.3)** | A program's types shadow the prelude's, as its functions already did. Every type the standard library adds (`Request`, `Response`, `Socket`) would otherwise break programs that already declare one, so the library could never grow. The prelude's type is renamed in its own syntax (`Response@prelude`, a name no program can write), its code and the natives that build its values keep using it, and diagnostics show the plain name. A program that shadows a type gives up the prelude's functions on it (`Url.parse` after declaring `type Url`). |
| 91 | `Http.serve` handlers would own their connections through closures | **Specified (§20.2)** | A listener serves each connection in a fiber that owns the socket (`l.serve do \|s\| ... end`), created inside the fiber, so no closure ever carries a resource across a fiber boundary and stage 1 linearity needs no move-into-closure rule. `Http.serve` is that loop plus HTTP framing written in Zlang. |
| 92 | A record literal got a declared type's defaults only as named arguments to a final options parameter | **Changed (§3.3)** | Wherever a declared record type is expected (a result, an annotated binding, any parameter, and branches flowing into them), a literal that omits defaulted fields is completed. Writing an HTTP handler showed the need: `{ status: 200, body: … }` as a `Response` failed for want of `headers: Map.new()`, and an agent writes that shape on the first try. Annotations now also count as dependencies, so a type's defaults are inferred before code that only names the type in an annotation. |
| 93 | The REPL's mechanics were unspecified beyond "a session module" | **Specified (§20.4)** | Each expression or binding becomes a function of the next version of the session, published to one VM through hot reload; a binding's value is kept in a VM cell and re-enters later versions as a top-level value annotated with its inferred type, so nothing is re-run and no effect repeats (the alternative, re-running the session under replay, would recompute old bindings with redefined functions). Building it found that top-level annotations were ignored by the checker; they are now the binding's type. `--json` answers each input with structured diagnostics, because agents drive REPLs. |
| 94 | Type names were one namespace for the whole program | **Implemented (§20.6)** | A colliding module type is renamed to a module-qualified identity in its own syntax (the technique of register 90), so every later stage, both engines and ZBC see distinct types with no new machinery; `net.Error` parses as a type and resolves through the import alias; a bare name several modules declare is Z0212. Building it found that a program's `type Error` was silently the built-in error-union type: a declared type now wins outside the prelude. |
| 95 | How the manifest is read, and how a dependency's code is fetched, were unstated | **Specified (§20.6)** | The manifest is read from its *syntax* as literal data, never evaluated, so learning a package's dependencies runs no code (a pure record would be safe to evaluate, but needing no evaluation at all is simpler and lets `zl fetch` run before anything type-checks). `zl add` and `zl fetch` download with the toolchain's own Zlang `Http` client, so the package manager exercises the standard library it ships. Dependencies resolve relative to the nearest `package.zl` above the importing file, which makes resolution of a dependency's own dependencies the same rule. |
| 96 | `Eval` passed capabilities to a module as values from the start | **Staged (§20.4)** | `Eval.compile` ships with the strictest form of the rule first: the module gets *no* capabilities, so every function in it must be pure (a function that would print is a compile error), and calls cross the boundary as `Json` decoded against inferred parameter types. That is already the plugin and rules-engine use. Handing capabilities explicitly (`module.run(main, { Console: console })`) needs capabilities as first-class values across VMs. *Trigger:* a real embedding needs an evaluated module to perform an effect. |
| 97 | Native extensions needed a binding generator and a descriptor format of their own | **Staged (§20.4, §12.2)** | The first form is a host effect in a shared library: its descriptor is an ordinary `effect` declaration (so the checker types every call, and the library can't do anything its signature hides), its implementation the `zl_register_effect` callback with the rich `zl_value`s. That reuses the embedding ABI, traces and replays for free, and keeps the authority rule: `--allow +Native:path` names the library. *Trigger for §12.2's full descriptors:* a binding needs ownership transfer, suspension or thread affinity annotations. |
| 98 | Foreign-idiom recovery was diagnosis-only: report, skip the line, and let the body cascade (`for x in xs {` gave an unknown `x`; `len(xs)` and `str(x)` had help but no fix; the C-style `for` produced one error per semicolon) | **Changed (§13.3)** | Recovery parses the construct as its rewrite, so the fix and the checked program are the same thing, and every machine fix is held to `zl fix` producing a program that runs (`tests/fix/idioms.zl`). An idiom probe of 30 drafts from nine languages drove the additions. *Trigger to extend:* any foreign construct an agent writes that `zl fix` leaves broken is a bug in this table. |
| 99 | The spec listed or-patterns (`A \| B then`) but nothing implemented them, so `case 1, 2:` and `Red \| Blue` had no Zlang form to be rewritten into | **Done (§5)** | Or-patterns everywhere a pattern goes (arms, nested arguments, handler clause parameters), compiled as sequential alternatives that share their binders' registers, and checked by Maranget's rule (an or-row expands into one row per alternative). Alternatives must bind the same names at the same types (Z0311): the body can't know which one matched, and OCaml, Rust and Swift agree. A `Fail.raise` clause may list constructors of one error type. *Fallback if a measured program's match is slower than its hand-split arms:* compile or-patterns of constructors into the decision tree's jump table instead of sequential tests. |
| 100 | A machine fix was trusted to be a pure rewrite, but nothing held it to that: Z0606 turned `None then fail(e)` into `.unwrapOr(fail(e))`, which fails every time, and Z0601 spliced `(a or b) == false` into unbalanced text | **Changed (§13.1)** | A machine fix must preserve behaviour, and the suite checks it: `tests/fix/*.zl` with a `.out` run before and after `zl fix`. Moving an expression earlier requires it to be value-like (no calls but constructors); a parenthesized expression's span covers its parentheses, so spliced text keeps its grouping. *Trigger to strengthen:* any machine fix found to change output becomes a fix test, and if two such slip through, machine fixes are additionally checked by running the differential fuzzer's programs through `zl fix`. |
| 101 | File reading and writing were globals (`readFile`, `writeFile`, `listDir`) while every other file operation was on `Fs` (`Fs.mkdir`, `Fs.stat`), so an agent's first guess (`Fs.read…`) was wrong; tuple fields were reachable only by their internal names (`t._0`) | **Changed (§20.2, §3.5)** | One place for files: `Fs.read`, `Fs.write`, `Fs.append`, `Fs.readBytes`, `Fs.writeBytes`, `Fs.list`, beside `Fs.mkdir` and the rest; the old names are gone and answer with a machine fix. Tuple fields are written `t.0`, `t.1` (Rust, Swift), `t._0` gets lint Z0609. A dogfooding draft (`tests/fix/wordcount.zl`) written in other languages' vocabulary must become, through `zl fix` alone, a program that prints the right answer. *Trigger to revisit:* a name an agent reaches for first that `zl fix` can't map is added to the tables or, if it names a missing capability, to the library. |
| 102 | `Option` and `Result` had no asserting accessor, so the commonest agent idiom (`if o.isSome() then o.unwrap()`) had no Zlang spelling, and the choice was never written down | **Decided (§5.4)** | `unwrap`/`expect` exist and their failure is a defect, the same contract as `xs[i]` (Rust, Swift's `!`). Leaving them out would not remove the assertion, only push it into hand-written `match … None then panic(…)`. Expected absence has the typed path, `orFail(error)`. *Trigger to revisit:* if traces from agent-written programs show `unwrap` defects in production paths more often than out-of-bounds indexing, add an idiom lint for `unwrap` after an `isSome` check (the `match` form says the same thing without the assertion). |
| 103 | `Process.run` was a native operation that blocked the whole thread until the program exited, so `Async.timeout(d, => Process.run(…))` never fired and no other fiber ran meanwhile; its row (`! {Process, Fail}`) hid that it waits | **Changed (§20.2)** | `Process.run` is library code over `spawn`: it waits like every other suspending call, its row includes `Async`, and its own `timeout` option races a timer in an `Async.scope`. The native `tryRun` and its thread-per-pipe runner are gone, so there is one way a program is run. Found by dogfooding a concurrent command runner (`Async.timeout` of 100 ms took the full second). |
| 104 | A block holding a resource couldn't be passed to `Async.timeout`, `Async.race`, `Async.all` or `Async.parallel`, although each runs its blocks in a scope that ends before it returns (only `Async.spawn` written inside `Async.scope` at the owner's site was recognized, register 88), so a read with a deadline (`Async.timeout(d, => conn.readLine())`) was rejected | **Changed: library attribute now, inference next** | The prelude marks those combinators and `Async.retry` `#scoped`: their block parameters end before they return (each spawns them only into an `Async.scope` it opens, or calls them), so blocks passed to them, directly or in a list, may borrow the caller's resources, and Z0449 treats them like register 88's inline form (`tests/run/scoped_borrow.zl`). The promise is the library's and is tested, not proved; a program's `#scoped` is Z0441. *Next:* infer the property (escape modes, §2.4, gain *scope-bounded*: only called, or spawned into a scope the callee opens, through `map` over a list of blocks too), which retires the attribute and extends it to programs' own combinators. *Trigger:* the first program-written combinator that needs it. |
| 105 | No shadowing (§2.3) left no spelling for "check, then use the value" that narrowing languages write as `if (x == null) return …; use(x)`: an agent had to invent a second name, and the guard clause itself (`return`) has no Zlang form | **Changed (§2.3, §13.3)** | *Refinement*: an arm may rebind the scrutinee's own name (`match m with Some(m) then`), the only allowed collision, because a pattern binder always declares and the binding is written at the match. Guard clauses are read by the parser as the rest of the body in an `else` (or, for a `None` test, a refining `match`), and `zl fix` writes that form. Shadowing in general stays forbidden: Z0204 still catches every other collision. Found by dogfooding a log analyzer, which also showed that the VM lost `Break`/`Continue` when an inlined loop's block called a function value that could break (fixed: such loops are not inlined). |
| 106 | Every string interpolates `{…}` (§2.8), so a JSON literal in a string (`"{\"id\": 1}"`) didn't lex, and the only spelling was `\{`; maps couldn't be indexed (`counts[word]`) | **Changed (§2.8, §5.4)** | A `{` that no expression can follow (a backslash, `}`, end of line) is a literal brace, so JSON needs no escapes and real holes are untouched: `"{ name }"` still interpolates. Maps index like lists, with the same contract (`m[k]` a defect when missing, `m.get(k)` an `Option`, `m[k] = v` an update). Found by dogfooding a JSON service, with `Response.ofJson` now taking any data, `Http.post`/`postJson`, and fixes for `Response.json(status, x)` and indexing a `Json` value. |
| 107 | A dropped update was silent: `xs.push(x)` as a statement (Python's `append`, Java's `add`) compiles and does nothing, because values are immutable; `lines()` gave a phantom empty line after a trailing newline; `zl fix` could apply part of a multi-edit fix | **Changed (§2.3, §13.1, §20.3)** | A statement (or the last statement of a block whose value its callee drops: a type variable occurring nowhere else in the signature, `each`'s `r`; or an `if`/`match` branch there) that calls a method of a local and gets back a value of that local's type is error Z0312, with the machine fix `xs = xs.push(x)`. `lines()` follows Rust (no final empty line, `\r\n` handled). A fix is applied whole or not at all. Found by dogfooding a Python-shaped directory walker, which also found a parser use-after-realloc (recovery holding a diagnostic pointer while parsing a body; release builds only) and a row leak (a recursive call inside a block took the block's latent `Break`/`Continue`). |
| 108 | TypeScript-shaped drafts cascaded: `enum` was reported and skipped, so every constructor was unknown; `if c {` and `fn f() {` had only review fixes; a `return` from inside a loop had help but no rewrite | **Changed (§13.3)** | Each is parsed as its Zlang equivalent with a machine rewrite: `enum` as a variant `type`, brace bodies and brace `if` chains with `then`/`else`/`end`, and early returns as `escape do \|done\|`. A tic-tac-toe referee (`tests/fix/tictactoe.zl`) reaches a running program through `zl fix` alone (19 fixes). |
| 109 | Go-shaped drafts cascaded from the first `type T struct {` (the type parser read the whole file), and Odin's `fmt` silently mangled every diagnostic whose format had a literal brace and arguments (`%!(MISSING CLOSE BRACE)`, in seven messages from before this work, among them two run-time defect messages) | **Changed (§13.3)** | Go's syntax is read as its Zlang equivalent with machine fixes (`tests/fix/go.zl`: 39 fixes to a running program); its error model is explained instead (a typed error is the author's choice). `tests/fmt_braces.py`, in the suite, rejects any format literal with a single brace that is followed by arguments. |
| 110 | Python's blocks have no `end`, so every Python-shaped draft cascaded from its first `def`; tests had only `assert` and `assertEq`, with no way to say "this must fail" | **Changed (§13.3, §20.3)** | The parser reads a block opened by a line-ending `:` by its indentation (a stack of indentation stops) and `zl fix` closes it with `end` (`tests/fix/python.zl`: a Python program to idiomatic Zlang). Tests gain `assertNe`, `assertFails(=> …)` and `assertFailsWith(=> …, Expected)` (rewritten at the call, like `orFail`, so the error is compared at its concrete type), and pytest/unittest/Jest test shapes are rewritten (`tests/fix/tests.zl`). |
| 111 | Only native handles were resources: a program's wrapper (a connection, a lock, a transaction) couldn't close itself, so its cleanup was an `ensure` the author had to remember | **Changed (§6.5)** | A nominal type with `fn T.close(x)` is a resource: moves and copies are checked as for a `File`, and every exit path ends with `T.close(x)` and then its native handles (Rust's `Drop`). Code that mentions `T` depends on `T.close`, so the inserted call is always inferred first. `tests/run/user_resource.zl` (closes in reverse order, also when a `Fail` leaves the scope), `tests/check/user_resource.zl`. |
| 112 | A UDP send refused names ("resolve names first") though nothing in the language could resolve one, and `localhost` was a hard-coded special case | **Changed (§20.2)** | `sendTo` looks a name up on the same resolver threads a connect uses, for the socket's own address family (IPv6 sockets get IPv4-mapped addresses), and `localhost` is just a name. The send suspends its fiber on the lookup's wake pipe; a send cancelled mid-lookup abandons the lookup to its thread. `tests/run/net_udp.zl` (both engines, ASan-clean). |
| 113 | TLS was client-only, so an https service needed a proxy in front of it | **Changed (§20.2)** | `Net.listenTls(host, port, cert, key)`: the same system library as the client, one server context per listener, a session per accepted socket. Certificate and key are PEM text (an explicit `Fs.read`, so the effect is visible, and secrets need not touch disk); a file name passed instead is diagnosed. `serve` handshakes in the connection's fiber; `accept` skips clients that fail it. Tested in both engines against zl's own verifying client and against `openssl s_client`, ASan-clean. |
| 114 | `--allow +Net,Fs` replaced the default grants (only the `+`-free list was exact), so a mixed list silently dropped `Console` | **Changed (§20.1)** | A `+` anywhere makes the whole list additive; a list of exact grants never has one. |
| 115 | The HTTP server answered one request per connection, wrote a body after HEAD, a length on 204, and chunks to HTTP/1.0 clients | **Changed (§20.2)** | Keep-alive by default for HTTP/1.1 (and 1.0 clients that ask), pipelining included, until `connection: close` from either side or 75 idle seconds: longer than common proxies' 60-second idle timeout, so the proxy closes first and never sends into a closing connection (nginx's default is also 75). Message framing follows RFC 9112 §6.3: HEAD gets the length without the body, 1xx/204/304 get neither, and a streamed body to an HTTP/1.0 client is raw and close-delimited. `tests/run/http_keepalive.zl`. |
| 116 | The HTTP client opened a connection (and a TLS handshake) for every request | **Changed (§20.2)** | Connections are reused per `scheme://host:port`, parked natively when a response has been read to its end and neither side said `close`: at most 4 per host (Go keeps 2; a fiber-per-request client runs more in parallel) and 64 in all, closed after 90 idle seconds (Go's `IdleConnTimeout`) lazily, with no timer, so idle costs no CPU. A parked connection is polled once when taken (readable means the server closed it), and an idempotent request with a replayable body that still meets a closed connection is sent again on a new one (RFC 9110 §9.2.2); any other request reports `ConnectionLost`. `Http.stream` keeps its own connection, since a stream can be dropped mid-body. Fallback: if stale-connection retries show up in traces of real services, add Go's background read on parked connections. `tests/run/http_client_reuse.zl`. |
| 117 | A diagnostic about code the checker rewrites (`n.times`, `append(xs, x)`, `s.split()`) vanished when its component was inferred a second time, since the rewritten code no longer produces it | **Changed (§13.2)** | Such diagnostics are sticky: kept across the discarded pass and reported once. Found by `for(xs) do` (now rewritten to `xs.each do` with a machine fix) in a component whose method calls resolve late. `tests/check/for_over_list.zl`. |
| 118 | A Python draft that opened files cascaded from `with` (a parse error), and `int(x)` suggested `x.toInt().unwrap()` even for a `Float` | **Changed (§13.3)** | `with E as f:` is read as `f = E`, with `f.close()` inserted where the body's indentation ends (flattening alone would keep the file open, and a later read could miss buffered writes); `open`, `f.read()`, `f.readlines()` and `f.write(text)` map to `File.open`/`create`/`append`, `readAll`, `writeText`; numeric conversions use the argument's type. `tests/fix/python_files.zl` reaches a running program through `zl fix` alone. |
| 119 | Zlang had no map literal: a map was `Map.new().set(…).set(…)` or `Map.fromList([(k, v)])`, and every agent's first map (`{"a": 1}`) was a parse error. Maps printed as `Map { "a" => 1 }`, a form no source could contain | **Changed (§3.5)** | `["a": 1, "b": 2]` and `[:]` (Swift's dictionary literal). Brackets, not braces: `{ k: v }` is a record whose field is named `k`, so a braced map literal would make a variable key mean its name in one construct and its value in the other; with brackets a key is always an expression. `{"a": 1}` (Python, JSON) parses as the map with Z0129 and a machine fix. The literal desugars to `Map.fromList`, so the engines are unchanged, and a map prints in literal form, so printed output reads back as source. |
| 120 | Python's counting idioms had no landing: `defaultdict`/`Counter` were unknown names, `m[k] += 1` a parse error, `sorted(..., reverse=True)` only a review fix (a reversed stable sort reorders ties), and a dict used as a record became a map that couldn't hold its mixed values | **Changed (§13.3, §20.3)** | Compound assignment on an index is resolved by the checker from the target's type: a map gets `update(k, n => n + x, x)`, so a missing key counts from zero as in `defaultdict(int)`; a list keeps `xs[i] = xs[i] + x`. `List.sortByDescending` is stable, so `reverse=True` is an exact machine fix. A quoted-key dict whose values are literals of different kinds can only be a record and is read as one (`d["name"]` becomes `d.name`); one of uniform values stays a map. `tests/fix/python_counts.zl`. Tie order differs from Python's insertion order where it follows map order: Zlang maps are ordered by key by design (register 43). |
| 121 | An integer literal was always an `Int`, so the most common accumulation in any draft, `total = 0` then `total = total + price`, was a type error, as were `[1, 2.5]` and `amount: Float = 3` | **Changed (§3.2)** | An integer literal's type is a variable constrained to `Int` or `Float`: `Float` where the context needs it (the node is then rewritten to a float literal, so neither engine changes), `Int` otherwise, defaulted per component before generalization so polymorphism over numbers is not widened by accident. The variable can bind only to `Int`, `Float` or another variable, so non-numeric uses report exactly as before (and print it as `Int`). `tests/run/literal_types.zl`. Implicit conversion of *values* stays forbidden. Found by dogfooding a TypeScript draft whose `number` fields hold integer literals. |
| 122 | TypeScript drafts broke at the first template literal (and the brace-block recovery then wrote `end` inside it), `interface` was skipped, `Todo[]` silently parsed as `Todo`, lowercase `string`/`number` silently became type variables, bare `continue` wasn't a call, `JSON.stringify`/`parse` of typed values mismatched, and `if (x !== undefined) { x.title }` had no Zlang form | **Changed (§13.3)** | A template literal lexes as one string with a machine fix to `"…{x}…"`; `interface` is read like `struct`; `T[]` and foreign type names (`string`, `number`, `Array`, `HashMap`, `void`) are Z0130 with machine fixes; `continue`/`break` become calls; `JSON.stringify(v)`/`JSON.parse` follow the types to `Json.encode`/`Json.decode`; a presence test whose body reads the value is Z0131, rewritten to the refining `match`. `tests/fix/typescript.zl` reaches a running program through `zl fix` alone (66 fixes). Also fixed: a constructor receiver (`None.orElse(…)`) failed when its component was inferred a second time. |
| 123 | Go drafts broke at their imports, channel types and operators, and the worker-pool idiom (goroutines, a `WaitGroup`, `select` with a timeout) had no landing; deleting a mid-line `;` (a machine fix) joined statements and broke `for` headers; Zlang had no rendezvous channel, so Go's unbuffered `make(chan T)` had no exact equivalent | **Changed (§6.3, §13.3)** | Each Go construct is parsed as its Zlang equivalent with a machine fix; a `WaitGroup` becomes the structured scope it stands for, opened at `var wg` and closed at `wg.Wait()` (where Go waits, the scope ends), so programs keep their ordering (`close(results)` after the wait). `Channel.bounded(0)` is a rendezvous: a send waits until a receiver takes the item, in both engines (`tests/run/channel_rendezvous.zl`). A mid-line semicolon's fix is a new line, for review; only a trailing one is deleted automatically. Multi-argument `print` (Python, `Println`, `console.log`) becomes one interpolated line. `tests/fix/go_concurrency.zl` reaches a running program through `zl fix` alone (46 fixes). |
| 124 | Python classes had no landing, and the nominal record form Z0435 recommends (one constructor naming its fields) couldn't be read by field (`p.x`) or updated (`{ ...p, x: 1 }`) | **Changed (§3.4, §13.3)** | A one-constructor type with named fields reads and updates fields like a record (rewritten to a one-arm `match` and a constructor call, so neither engine changes). A Python class becomes that type, its methods `fn T.m(self, …)` and `__str__` its `show`; constructor calls stay as written when `__init__` only stores its parameters. A method that assigns `self.f` is Z0133 and is never rewritten silently: Zlang values don't change in place, so the caller must keep the returned value. `tests/fix/python_classes.zl`, `tests/run/named_ctor_fields.zl`. |
| 125 | JavaScript drafts lost their arrow-function blocks (the `}` became `end` but the `{` stayed), `reduce`'s rename to `fold` kept JavaScript's argument order (a type error), method renames needed a known receiver type, and destructuring, spreads and `{}` used as a dictionary had no landing; a record mismatch against an open row blamed fields the row accepts | **Changed (§13.3)** | Each is read as its Zlang form with a machine fix (table above). The rename of a foreign method moves arguments where the order differs and also applies to a receiver whose type isn't known yet (probing `List`, `String`, `Map`). A mismatch against an open record row names the field whose type differs. `tests/fix/javascript.zl` matches Node's output line for line, Float display aside. Two errors remain by design and are reported precisely: `0` vs `0.0` as a sum's start and `price * qty` across `Float` and `Int`, which Zlang never converts implicitly. |
| 126 | Rust drafts had no landing past their first `use`: no attributes, `impl` blocks, `::` paths, macros, closures, casts, `?`, or entry API | **Changed (§13.3)** | Each is read as its Zlang form with a machine fix (table above); `::` is `.` at the lexer (Zlang has no `::`), so `Level::High` is the qualified constructor and `HashMap::new()` reaches the foreign-type fixes; `as` and `?` are decided by the checker from the operand's type. Iterator plumbing (`iter`, `collect`, `clone`, `to_string` on text) is dropped because Zlang lists are eager and values immutable. `tests/fix/rust.zl` reaches a running program through `zl fix` alone (87 fixes). |
| 127 | Sorting was a merge sort written in Zlang that called the key on every comparison; and the VM compiled a call to a builtin missing from its table as builtin 0 (`show`), silently | **Changed (§20.3, §8)** | `sort`, `sortBy` and `sortByDescending` are a native stable merge sort over `compare` (so hand-written `compare` instances still decide, through the same hook as `<`), and `sortBy` runs its key once per element, as Python's `key=` does. It permutes indices in native heap memory, since an instance may run VM code that collects garbage or resets the temporary arena mid-sort (ASan and `ZVM_GC_STRESS` clean). `sortWith` stays in Zlang because its comparator may raise effects that can't unwind through native frames. Locally, sorting 40,000 integers went from about 149 ms to about 2 ms (internal measurement, not a benchmark claim). A missing builtin is now an internal compiler error. Also: `fn T.compare(a, b)` and `eq` type their second operand as `T`. `tests/run/sort_native.zl`. |
| 128 | `zl fmt` fixed indentation only, so `{x:1,y:2}` and `print( a,b )` stayed as written and drafts kept their authors' spacing; `m: Map<K, V>= [:]` didn't parse (`>=` was one token) | **Changed (§13.1)** | The formatter rebuilds each line's spacing from its tokens with gofmt-style rules (above); a line holding a token that runs past it (a raw string) is kept. One-line function bodies are found by skipping the header (`fn f(x) -> T ! {E} body end`), so `-a` and `[x]` there stay a sign and a list. Every source in the repository was already canonical but one line, which is the evidence that the rules match the house style; `tests/fmt/spacing.zl` checks a messy draft and idempotence. The parser splits `>=` closing type arguments, as it already did for `>>`. |
| 129 | `"total: " + n` was fixed to `"total: " ++ n`, which fails for any `n` that isn't text, so string building from Java, JavaScript, C# and Python drafts needed a second edit by hand | **Changed (§2.8, §13.3)** | A `+` chain with a string literal in it is one interpolation, `"total: {n}"`, whatever the parts' types (a `show(x)` part becomes `{x}`); operands before the first text are added first, as Java and JavaScript do (`1 + 2 + "x"` is `"{1 + 2}x"`). The fix is machine-applied when text (or a variable already known to be text) comes first; a number first is review, since Python raises a `TypeError` there. |
| 130 | Java drafts had no landing: classes of static methods, result-type-first signatures, typed locals, `new`, the collections library, and `indexOf(x) >= 0` | **Changed (§13.3)** | Each is read as its Zlang form with a machine fix (table above); a typed local keeps its type as an annotation (`double r = 1` is `r: Float = 1`, so the literal is a `Float`). Iterator plumbing (`stream`, `toList`) is dropped only where the receiver has no such method (`Set.toList` is real, and a map's `toList` is its `entries`). Classes with instance fields are reported without a fix. `tests/fix/java.zl` reaches a running program through `zl fix` alone (66 fixes); `map.get(k)` prints `Some(2)` where Java prints `2`, because Zlang's map lookup is an `Option`. |
| 131 | Regex classes approximated Unicode categories with Odin's predicates, had no scripts, folded case with `to_lower`/`to_upper`, and every search ran the Pike VM | **Changed (§20.3)** | Classes are exactly RE2's: generated Unicode 15.0.0 tables for every category and script, RE2's fold tables, simple case-folding orbits, POSIX classes; built once as sorted ranges. A lazy DFA (forward for the end, reversed for the start) runs before the Pike VM, which only fills captures; `matches` stops at the first match end. Fallback: the Pike VM alone when the 4096-state budget is exceeded (measurable: the suite's Go differential passes on both paths). A counted repetition `{n}`, `{n,}`, `{n,m}` in a string literal is literal text, since interpolating a number literal says nothing and patterns are written that way. |
| 132 | A full time-zone database was declared a package because it is large | **Changed (§20.2)** | Linux, macOS and the BSDs already ship the IANA database, so std reads it (as Go does) at no cost in the binary: `Zone.load`, `inZone`, `offsetAt`, `Zone.at` with Java's rules for gaps and overlaps, `%Z` and seconds in `%z`. Verified against Python's `zoneinfo` on 6300 instants over 126 zones (1890–2160, footers included). Fallback: an embedded copy behind a build flag when a supported target has no zoneinfo. Found on the way: traces corrupted any non-UTF-8 string (file and socket bytes); such strings are now hex in the trace. |
| 133 | Tuples were values without a way to take them apart in a binding: `(a, b) = f()` was an assignment error, and Python's `a, b = pair` was fixed to `pair.0`, `pair.1` | **Changed (§2.3)** | A pattern binding desugars to a one-arm `match` over the rest of the block, so tuples, records, nesting, `_` and renames work with the usual pattern checks; refutable patterns are Z0313. Tuple patterns now have an exact arity everywhere (they were typed as open records, so `(a, b)` matched a triple). `a, b = pair` gets the machine fix `(a, b) = pair`. A record literal nested in another (`tls: { roots: ca }`) now gets its own declared type's defaults, since field values are inferred against the declared field types. |
| 134 | HTTP/2 was "not yet" | **Changed (§20.2)** | HTTP/2 (RFC 9113) in the prelude over the same sockets: a server that answers `h2` by ALPN and h2c with prior knowledge, each stream in a fiber of the connection's scope, flow control both ways, HPACK with a dynamic table for decoding and never-indexed literals for encoding (Huffman-coded when shorter; the code is a native builtin generated from RFC 7541's table); and `Http.session(origin) do \|s\| … end`, where requests from any fiber in the block share one connection, HTTP/1.1 when the server doesn't speak HTTP/2. A session is lexical (structured concurrency: its reader fiber lives in the block's scope), so a pooled, process-wide multiplexed connection is deliberately not offered. Verified with curl's nghttp2 (TLS and h2c, 20 multiplexed 300 KB responses, a 2.6 MB upload) and the sessions against the server on both engines. |
| 135 | A continuation that a control clause never resumed kept its cleanups pending forever | **Changed (§6.5)** | Resume or finalize, Koka's rule: when the clause's continuation can't outlive it (its name is only ever called), the clause runs inside an `ensure` that finalizes the continuation if it wasn't resumed: its cleanups run innermost first, and a later resume is impossible by construction. A stored continuation is left to the program (it may be resumed after the clause); register 137 makes an affine resource live across such an operation a type error, and register 147 runs its cleanups at the end of the program if nothing resumed it. |
| 136 | Every handler clause needed `end`, even on one line | **Changed (§4.1)** | A clause whose body is on its header's line ends with that line, as a `match` arm does: `fn Fail.raise(e) "failed: {e}"`. A body that runs onto more lines still needs `end`, and a one-line clause may keep one. The parser already found both positions to report Z0123 with a fix; the rule came from the author of this change hitting Z0123 six times while writing the HTTP/2 code, the strongest evidence available that the form is the one people write. |
| 137 | Linearity stage 2: an affine resource live across a multi-shot operation was unchecked | **Changed (§5.5)** | A whole-program approximation of `E¹`: the multi-shot effects are those with a clause anywhere that may resume twice on one path (path-sensitive count) or lets its continuation escape; an owned resource in scope across such an operation, or a call whose inferred row performs it, is Z0454. Fallback criterion: a correct program rejected because the effect is multi-shot only elsewhere triggers per-row qualifiers. |
| 138 | Isolates, step budgets and images in the C API were "not yet"; reloaded generations were never freed; closures made by old code always ran old code | **Changed (§11.4, §11.7, §12.3)** | Each embedded VM is an isolate (a heap of its own, swapped in per call; handles tagged with their VM). `zl_step_budget` preempts between instructions at the fuel check. Images carry the host boundary and lambda sites. Generations are reclaimed after a collection finds no frame, closure or slot using them, their constants handed to the collector. Lambdas have site IDs as anchored paths rather than GumTree matches (no old tree is kept); fallback criterion: a reported case where an edit moves a closure to a different lambda of the same layout triggers tree matching. |
| 139 | `type`, `effect` and `handler` were reserved everywhere | **Changed (§2.1)** | They begin only top-level declarations, so inside functions they are names (`type = json.get("type")`), as soft keywords are in C# and Python. Found by writing `handler = makeHandler(…)` in a test. |
| 140 | Effects and handlers were one global namespace across modules | **Changed (§20.6)** | They follow the types' rule: a name two modules declare gets each module's identity in that module's syntax, other files qualify it through the import alias (`net.Log` in rows, clauses, operation calls, `with net.Quiet`), and a bare ambiguous name is Z0212 with fixes. |
| 141 | Whether the standard library should also ship as `import("std/…")` modules | **Decided (§20.6)** | No: the prelude is the standard library. One namespace that programs shadow (registers 90, 109) means adding to std never breaks a program, images tree-shake what is unused, and agents never choose an import. Measured: checking a one-line program with the 5,200-line prelude takes 0.02–0.04 s (8 ms since registers 160 and 161 infer only the prelude a program reaches). Fallback criterion: when that exceeds 0.1 s on this kind of machine, split rarely used areas into modules checked on demand. |
| 142 | General `Row.map` was staged, with Rose's typing restricted to a fixed set of type functions | **Changed (§5.6)** | `Row.map` and `Row.fold` are elaborated where the record's fields are known: one copy of the block per field, each checked at its field's type. That needs no higher-rank inference and accepts any block, at the price of requiring closed rows at the call (Z0242); generic code over open rows is the case Rose covers and this doesn't. Fallback criterion: a library that must map over a row it receives generically triggers Rose-style row types. |
| 143 | Resources could not be stored in a `Ref` or sent over a channel (both were copies), and a field could not be moved out | **Changed (§6.5)** | Containers that own one slot or a queue take ownership: `Ref.new`/`Channel.send` consume, `Ref.swap` is the only way out of a `Ref` (as `std::mem::replace` in Rust and `swap` in Linear Haskell), `receive` transfers to the receiver, and dropping the container closes its contents. `get`/`set` stay copying and are refused for resources at instantiation (Z0449). Moving a single field out is not added: destructuring already moves each named part to its own name (and refuses to leave a resource field out, Z0450), so partial-move tracking (Rust's per-field drop state) would add a second mechanism for the same thing. Fallback criterion: a program where destructuring forces a needless rebuild of a large record (measured as a copy in a profile) adds per-field moves. |
| 144 | A type's second resolution rule ("the one the expected type determines") had no place to apply, and an imported type's constructors could not be named once two modules shared the type's name | **Changed (§3.4, §20.6)** | `alias.Type.Ctor` and `alias.Type.method` name a member through the import alias, in expressions and patterns. A bare `Type.Ctor` resolves like a bare constructor (unique, expected type, current file, else Z0212 with a fix per alias); that is where the expected-type rule applies. A type name in an annotation has no expected type, and `Type.method(x)` resolved by `x`'s type would be overloading, so both stay ambiguous. Prior art: OCaml's type-directed disambiguation of constructors and record fields, Swift's implicit member expressions. Fallback criterion: none needed; the remaining ambiguities have a one-token fix. |
| 145 | Live values of a removed or changed constructor could only be refused; constructor identity across reloads was its name, type and arity | **Changed (§11.4)** | `Reload.migrate(T.Ctor) do |fields…| … end` migrates them, its block taking the old constructor's fields (no old declaration needed, as for records' structural `old`), checked against live values and run under coherence. Identity now also requires unchanged field types: with arity alone, `Circle(Float)` → `Circle(Int)` kept identity and new code would have read a `Float` as an `Int`. Images carry constructor field types and type metadata (ZBC9, now ZBCA), so an image reload checks and migrates as a source reload does; before, it relinked nothing and live variants stopped matching. Prior art: Erlang's `code_change/3` (one callback per state shape); here one block per changed constructor. Fallback criterion: a migration that must see several constructors together (merging two into one with shared state) adds a whole-type `Reload.migrate(T)` over the old variant. |
| 146 | UI state cells were found by their order within a render (React hooks' rule), so a cell behind an `if`, or an edit that added or reordered cells, handed one cell's state to another | **Changed (§11.2, §11.4)** | The checker rewrites each `UiCells.cell(init)` of the program to `UiCells.cellAt(init, site)` with the anchored path of register 138, rooted at the function's module-qualified name, so both engines and images key cells by site; repeats at one site in a render go by order there; `cellAt(init, key)` is the explicit key. Hooks' rules of order (no cells in conditions) disappear rather than being linted. Prior art: React's keys for children, Jetpack Compose's positional memoization by source location (its call-site keys are this idea, compiled in). Fallback criterion: a reported edit where a path misattributes a cell (moved to a different `let` with the same shape) triggers tree matching, as for lambdas. |
| 147 | A continuation that escaped its clause and was never resumed never ran its cleanups | **Changed (§6.5)** | Its cleanups run when the program ends (after `main`, after a defect, at `zl_destroy`), newest capture first, innermost first, on both engines; a resumed one runs them as its code finishes. The registry is weak, so the collector reclaims the continuation and keeps only its cleanups. Koka finalizes a dropped continuation at once through Perceus reference counts; without them, the end of the program is the only deterministic point both engines share, and finalizing at a collection would make output depend on collection timing. Z0454 already keeps resources out of such continuations. Fallback criterion: Perceus (§10) landing moves finalization to the drop; before that, a program reported to hold `ensure` work across many dropped continuations adds an explicit `k.discard()`. |
| 148 | A handler instance "owns" its resources and drops them by prompt reference counting; in the implementation a resource passed to a handler was refused (Z0449), and one opened in its initialization leaked silently | **Changed (§6.5)** | An instance lives exactly as long as its `handle`, so the `handle` is the owner: arguments are lent to the instance, an argument computed in place is bound first by the `handle` (closed when it ends, on every exit path), clauses can't move or close a parameter (Z0448), and a resource opened in the initialization is Z0455 with the parameter form as its help. No reference counts are needed, and ownership is visible where the handler is installed, which is also where a test passes a fake. Prior art: Python's `with` and Rust's scope guards tie a resource to a lexical extent; passing it in is ordinary dependency injection. Fallback criterion: handlers in the standard library or examples that must open their own resources from configuration (a URL) trigger init-owned resources, closed after the `value` clause by the `handle`'s frame. |
| 149 | Untrusted ZBC was to become memory-safe only through typed-register verification; until then, "load only images you built" | **Changed (§8.7, §12.4)** | The portable interpreter's registers are tagged, so every image is memory-safe now: each access that reads a value as a kind checks its tag (a compare and a predicted branch), and pattern reads check the bounds their tests guarantee. A mismatch returns an inert stand-in and ends the run with Z0951. Measured cost: none visible on fib(32), about 1.5% on a closure-heavy loop. Static typed verification stays specified for the typed-register format, where untagged registers make it necessary. Prior art: Lua's and CPython's interpreters check tags on every typed access; WebAssembly and the JVM verify types statically instead, as the typed-register format will. Fallback criterion: if a benchmark shows the checks above 3%, trusted images (built locally, content-hash pinned) may run an unchecked dispatch. |
| 150 | Hosts that load only images still linked the whole compiler (`libzl.so`) | **Changed (§12.3, §20.6)** | The ABI lives in a package without the compiler; compiling source is a hook. `libzl` installs the hook, and `libzlrt` is the same ABI for images, where `zl_load` answers Z0952. A host picks by what it links, and its code doesn't change. Prior art: Lua 5.1's `etc/noparser.c`, which links a `liblua` that loads only precompiled chunks. Fallback criterion: none needed. The size goal belongs to §20.6's 300 KB target, still unmet. |
| 151 | Suspended frames always drained on their own code; Upgrade waited on GumTree site IDs and frame-state maps | **Changed (§11.5)** | Upgrade is built: the compiler records each call site of the program's code with its live named locals (and their types), and a reload with the Upgrade policy moves suspended frames whose site matches into the new code, copying locals by name into the new register layout. A site is its callee plus its ordinal among the function's calls to it, so edits elsewhere in the function don't move it; a frame with a live unnamed temporary at its site (`a + f(x)`) drains. While building it, effect rows turned out to print in inference order, which made a reload that only reordered effects a signature change; rows now print in label order (they commute). Prior art: deoptimization's frame materialization (Hölzle, Chambers & Ungar 1992), Kitsune's and Ginseng's DSU. Fallback criterion: an edit reported to move a frame to the wrong call of the same callee (two calls swapped) triggers matching by anchored path, as for lambdas. |
| 152 | Build-time evaluation of top-level values (§12.1) was specified, not built: images evaluated every value at first use | **Changed (§12.1)** | `zl build` evaluates each pure top-level value once, bounded by 10 million instructions, and serializes the results that are plain data as a value graph with back references (ZBCA). Loading makes them constants. A value holding a function, one that defects, and one past the bound stay lazy, so an image behaves exactly like its source, only sooner. Closures are left out on purpose: serializing code pointers would tie the image to slot layouts that a reload changes. Prior art: Smalltalk images, V8 and Dart snapshots. Fallback criterion: a program whose build-time values make images larger than their benefit (measured as image bytes per millisecond saved) adds a size cap. |
| 153 | T0, the oracle, had no hot reload, which left reload as the one runtime service with no second implementation | **Decided (§11, §15)** | T0 stays without reload. It is the oracle for what a program *means*, and a reload is defined over generations of compiled code: slots, frames, register layouts, live-value censuses. A T0 version would have to rebuild those same structures to check them, so it would share their mistakes rather than catch them. Reload is checked instead by scenario goldens (closures, migrations, upgrade, UI cells, refusal), by GC stress and AddressSanitizer on those scenarios, and by a property: after a reload the program behaves as the new source does for all new entries (tested by the scenarios' second halves). Prior art: Erlang's code server is specified operationally, not by a reference interpreter. Fallback criterion: a reload bug that reaches a release, of the kind a differential model would have caught (wrong code chosen for a frame or closure), triggers a T0 model of generations. |
| 154 | "Snapshots", an image holding a running program's live heap, were listed as not yet built | **Decided (§12.1, §12.4)** | Not planned. What a snapshot would save is build-time state, and images carry that already (register 152). Live state belongs in handlers and runtime cells, which survive reloads in place (§11.4), and a host keeps a VM alive rather than freezing one. A frozen heap of fibers and continuations would pin the exact code layout of one image, which is the coupling hot reload exists to avoid. Fallback criterion: a host that measures VM start, after build-time values, as its bottleneck (for example, one VM per request) triggers heap snapshots of a quiescent VM. |
| 155 | §10.2 promised `Vector<T>` (an RRB tree) and a HAMT as library types; neither existed, and with a tracing collector a `List`'s `xs[i] = v` always copies, so a loop of updates was quadratic | **Changed (§10.2, §20.3)** | `Vector<T>` is in the prelude, written in Zlang: Clojure's persistent vector (a 32-way trie with a tail), with `v[i]` and `v[i] = x`. The HAMT's role is the sorted `Map`'s (register 43). RRB's concatenation and slicing in O(log n) aren't needed by anything yet, so the simpler trie is kept, and `Vector` concatenates through `toList`. Measured: 100,000 random updates take 0.31 s against 6.58 s for `List`. Prior art: Clojure's `PersistentVector` (Hickey), Scala's `Vector`. Fallback criterion: a program that slices or concatenates large vectors in a loop (measured as the bottleneck) adds RRB relaxed nodes. |
| 156 | A native descriptor's `affine: File.Handle (close = file_close)` was a separate annotation language; the shipped descriptor allowed one `effect` only, so a native handle was an ordinary `HostRef` nothing had to close | **Changed (§12.2, §20.4)** | The descriptor is Zlang. Besides its effect it may declare types and functions over it, and a handle wrapped in a type with `fn T.close` is a resource by register 111, so no annotation is needed. Ownership, moves, copies and closing on every exit path come from the program's own checker. A descriptor's types are opaque outside it (Z0452), so a handle can't be forged or taken apart to close it twice. What a descriptor annotation would add beyond this is suspension and thread affinity, which stay with binding modules (§12.2). Prior art: Rust's newtype-with-Drop wrappers around FFI handles. Fallback criterion: none needed. |
| 157 | Native descriptors were to declare `suspends: yes` and `thread: movable`; a native operation that couldn't answer at once blocked the whole VM | **Changed (§12.2, §12.3)** | Suspension is a return value, not a declaration. An operation that isn't ready answers `ZL_WAIT` with a descriptor and a direction. Its fiber waits on the VM's poller, and the operation is called again with the same arguments when the descriptor is ready, the protocol the runtime's own sockets use. There are no thread annotations: every native operation runs on its VM's thread at the perform, so a library with threads of its own reports readiness through a descriptor, an eventfd or a pipe, as Node's native addons do through libuv handles. Fallback criterion: a library that can't expose a descriptor (a GPU fence, say) triggers a `zl_wake(vm, token)` completion call. |
| 158 | Url dependencies had integrity (a pinned hash) but no provenance, and the first `zl add` trusted whatever the server sent | **Changed (§20.6)** | Two checks, both local. *Publisher keys*: a dependency may pin an Ed25519 key, and its archive must then carry a signature of its hash by that key (Z0243); `zl key new` and `zl sign` are the publisher's side. *A first-use log*: each url's hash is recorded the first time any project on the machine fetches it, and different content later is refused (Z0244) unless `--accept-new`, as SSH treats a changed host key. A shared transparency log (Go's checksum database, Sigstore) needs a service and is out of the toolchain's scope. Prior art: minisign and signify (detached Ed25519 signatures), SSH `known_hosts`. Fallback criterion: a package registry, once one exists, runs a checksum log that `zl fetch` consults. |
| 159 | `Map` was written entirely in Zlang, so every lookup and update paid interpreter dispatch per tree level | **Changed (§20.3)** | `Map.get` and `Map.set` are builtins in both engines that walk and path-copy the same AVL tree with the prelude's exact balancing cases. Trees stay identical across engines and with the Zlang operations over maps (`remove`, `fold`, `each`), and nothing that reads maps changes. A key's own `compare` instance may run Zlang code, so the collector is held off while native code holds unrooted nodes. Measured: modest (0.17 s to 0.15 s on 200,000 updates). The rest is the path copying itself; turning collection off doesn't make it faster. Fallback criterion: when Perceus lands, unique maps update in place (§10.2). |
| 160 | Dependency edges came from syntax, where `x.get()` reaches every `T.get`; that welded 143 unrelated prelude functions into one component, inferred whole twice and then again part by part on every check | **Changed (§7.2)** | The prelude never depends on a program, so its resolved call graph (calls, methods, closes and defaults as inference resolved them) is precomputed and checked in, keyed by a hash of the prelude's text; a stale graph is ignored and the suite fails until it is regenerated. A raised constructor (`fail(TimedOut(url))`) is now read against the one error type the function's row names, which the old order had supplied by accident. Measured: a one-line program's check went from 31 ms to 19 ms. Prior art: compilers load their standard library from precompiled metadata (Rust's `rlib` metadata, .NET reference assemblies) rather than analyzing it again for each program. Fallback criterion: a program that shadows prelude names takes the syntactic edges; if shadowing becomes common enough to matter in measured check times, compute the graph with the renames applied. |
| 161 | Every check inferred the whole prelude, about 5,600 lines, whatever the program used | **Changed (§7.2)** | Only the prelude reachable from the program over the dependency graph is inferred. The roots are the program's declarations, the prelude's instances, ability implementations and `ensure`. The rest becomes stubs, as tree shaking makes. Correctness doesn't rest on the roots: after inference, every resolved reference is checked against what was inferred, and a miss makes the driver check again with the whole prelude. A program with tests infers everything (test bodies are not graph nodes). Measured: a one-line program's check fell from 28 ms to 8 ms, and `zl run`'s peak memory from 27.5 MB to 14.5 MB. Prior art: demand-driven type checking (Rust's query system, Swift's request evaluator). Measured with `ZL_DEBUG_LAZY=1` over the repository's 239 programs: no misses among the 228 idiomatic ones; the 11 foreign-style drafts in `tests/fix` miss, because their idiom rewrites name prelude functions no syntax shows. Fallback criterion: if misses (re-checks) exceed a few percent of real programs' checks, add the missing rewrite targets as edges. |
| 162 | `zl type` answered a reference with its use-site type, whose effect row is the caller's (a pure `area` used in `main` read `! {Console}`), fell back to the whole body on a binding's name, gave no sign that the file had errors, and differed from LSP hover, which had its own handling of names; `"${n}"`, Kotlin's, Dart's and the shell's interpolation (and the habit of every agent trained on JavaScript), type-checked and printed `$5` | **Changed (§13.7, §2.1)** | One query (`zlang/cli/query.odin`) answers `zl type`, `zl_type` and hover: declarations and references by their signature, generic references with `here` (the instance, effects left out), bindings by their type, and `errors` in the answer (`tests/query`). A `$` directly before a hole is Z0134, with two review fixes, remove the `$` or write the new escape `\$`: a dollar sign before an interpolated price is legitimate, so neither reading can be applied blind, and an error makes the source say which it means. Found by the author writing `${…}` three times while testing `zl type`. Fallback criterion: none needed for the query; for Z0134, a corpus where `\${` outnumbers the interpolation mistake would make it a warning. |
| 163 | Every run parsed all 650 prelude function bodies, though a small program reaches about a fifth of them (register 161 left the rest uninferred, as stubs); and `zl sig --prelude` printed `?` for the 540 it didn't reach | **Changed (§7.2)** | Only the prelude a program reaches is parsed. The prelude graph's generator also records each top-level function body's token range, and the parser jumps over it, keeping the header; after reachability the checker parses the bodies of what was reached (`syntax.ensure_body`), and T0 parses one on first call as a safety net. Everything that reads all bodies forces them first: the syntactic graph (a program shadowing prelude names), tests, whole-prelude checks. The ranges are exact by construction (recorded by the parser itself, for the prelude text whose hash they carry); the generator emits none if parsing changed the token stream, and the suite parses every deferred body and compares it node by node with an eager parse (`zl internal prelude-bodies`). The multi-shot scan (register 137) now reads only reached bodies: an unreached handler can't be installed, so this is as sound and more precise. `zl sig --prelude` infers the whole prelude. With the dependency edges each reference adds computed once per file and name instead of once per mention (a method name reaches every owner of it), measured on this machine against the previous build: `zl check` of a one-line program 9.3 → 7.0 ms and 13.2 → 10.2 MB, of 5,000 lines 26.0 → 21.8 ms, of 31,000 lines 160 → 136 ms and 90.6 → 84.8 MB; `zl run hello.zl` 14.2 → 11.4 MB. `ZL_TIMINGS=1` prints the front end's phases. Fallback criterion: none needed while the comparison holds; the flat tree (§7.3) would subsume it. |
| 164 | On macOS the TLS loader's last resort was the bare `libssl.dylib`/`libcrypto.dylib`, which resolve to the system's unversioned stubs, and macOS aborts a process that loads those: without Homebrew's OpenSSL on the library path, the first `https` request would have killed the host instead of failing with `TlsFailed` | **Changed (§20.2)** | On macOS the loader tries OpenSSL 3 and 1.1 where Homebrew (Apple silicon and Intel) and MacPorts install them, each libssl paired with the libcrypto of the same installation, then the system's versioned LibreSSL with libcrypto's symbols taken through the libssl handle (so they are the ones it links), and otherwise fails with an error saying what to install. Type-checked for macOS (the suite's cross check); this machine can't run it. The spec's platform library (Network.framework) stays the target; *trigger:* a macOS embedding that can't depend on an installed OpenSSL, or LibreSSL's API proving short of what the TLS options need. |
| 165 | The compiler's memory had no owner. `zl` set one arena for the whole process inside an `if`, and an Odin `context` change lasts only to the end of its block, so it was never in effect: a check made about 300,000 heap allocations. Nothing freed a session either, so `zl lsp` kept every check of a document (a 5,000-line file grew the server by about 12 MB per keystroke) and every hot reload in an embedding kept its whole compiler session (about 4.4 MB for a three-line script) | **Changed (§7.6)** | A session owns an arena (`driver.new_session`): parsing and checking allocate into it, and `free_session` releases it whole. The language server frees a document's previous session when it re-checks, and the lazy-inference restart (register 161) frees the first attempt. A program compiled for a VM (`zl_load`, `zl_reload`) is detached from its session through the image format, which copies everything a program keeps (as `zl build` and `zl_load_image` do), so the session goes at once. Process-wide caches filled during a load use the heap. The type store is reserved from the source size, so the arena keeps no abandoned copies of it. Measured: one check makes 417 heap allocations instead of 305,816; the language server holds 27 MB after 60 edits of the 5,000-line file instead of 747 MB (`tests/lsp_memory.py`); `zl check` is 3 to 7% faster with equal or lower peak memory. `ZL_PROF=out.txt` (`tools/selfprof.py`) is the sampling profiler that found it, since `perf` isn't allowed here. `zl dev` frees each save's session and the REPL each input's (the REPL went from 1.08 GB to 121 MB after 220 inputs), and an `Eval` module's session goes when the module closes. Each generation's tables then went too (register 166). Fallback criterion: none. |
| 166 | A reclaimed generation (register 165's sessions aside) still kept about 130 KB a reload: every name was a fresh copy, kept because traces and profiler frames promise names outlive their generation, and its constructor descriptions, tables and inline caches were never freed, the descriptions because values made by old code point to them | **Changed (§11.7)** | A program loaded from an image keeps its code and tables in an arena of its own, destroyed when its generation is reclaimed. What must outlive a generation is shared per isolate instead: names are interned (a name reloaded a thousand times is stored once); records' shapes are one table per isolate; and constructor descriptions are interned by their whole identity (name, type, tag, field types), so an unchanged constructor is one description in every generation and values made by old code keep a valid one (when a reload reorders a type's constructors, the reused description is retagged and re-keyed, `examples/embed/reorder.c`). A function the current program no longer has stops being a collection root: its slot is cleared when the generation holding its code goes, and a call through a cleared slot runs the caller's own generation's code. Before, every removed function pinned its last generation, and the REPL, which drops its previous input's function each time, kept them all. `Eval` modules are isolates, so unrelated programs never share these tables. Inline caches come from the heap and go with their generation; a failed load frees its arena. Measured with a C host: resident memory over 300 reloads of a small script grows by about 600 KB in all (4.4 MB a reload before register 165, 133 KB after it); `examples/embed/reclaim.c` checks under 32 KB a reload, also under ASan. The REPL holds 11.4 MB after 220 inputs (1.08 GB before register 165; `tests/repl_memory.py`). Fallback criterion: none. |
| 167 | Windows didn't build at all: the native layer called POSIX directly, so the language, the compiler and the VM, which need none of it, were unavailable there too | **Changed (§20.2)** | The five POSIX files (sockets, buffered streams, child processes, signals, the POSIX-only file operations) build everywhere but Windows, and `posix_windows.odin` gives Windows the same interface: processes, sockets, TLS and signals fail with a message saying they are not ported yet (a script gets the `IoError` or `ProcessError` it handles anyway), temporary files and directories work through `core:os`, and the poller has nothing to wait on. `zl`, `zlrt`, `libzl` and `libzlrt` type-check for `windows_amd64` in the suite, and `zl` compiles to object code; nothing here can link or run them (no Windows SDK, no Windows). *Next:* IOCP for sockets and pipes, `CreateProcessW`, `ReadDirectoryChangesW`, Windows path rules, SChannel. *Trigger:* a Windows user, or a machine in CI that can run it. |
| 168 | `Path` knew only POSIX rules, so on Windows a program's paths would split, join and normalize wrongly | **Changed (§20.2)** | `Path` follows the rules of the system the program runs on, through a builtin that reports the style. On Windows, `\` and `/` both separate, `\` is written, a drive (`C:\`) or a share (`\\server\share\`) is a root, and relative paths compare names without case. A rooted path without a drive (`\a`) is not absolute, as in Python 3.13 and Windows itself, and paths on different drives have no relative path (`to` comes back normalized, where Python raises). `ZL_PATH_STYLE=windows` applies the Windows rules on any system, so `tests/run/fs_path_windows.zl` checks them here; every answer agrees with Python's `ntpath` apart from those two choices. `zl build` leaves a value that asks for the style uncomputed, so an image follows the rules where it runs, not where it was built (`tests/zbc/path_style.zl`). |

---

# §1 Principles and the cost model

## 1.1 Goals

| Goal | Commitment |
|---|---|
| Execution | Native speed wherever types are known, and they almost always are |
| Compilation | Sub-millisecond edit-to-running for local changes; ≥ 1M LOC/s/core cold (**target**) |
| Inference | Types, effects, errors, services, modes, linearity and layouts. Users write none of them. |
| Memory | No tracing GC, no boxing of known types, no per-object headers beyond a refcount word |
| CPU | No polling, no background threads by default, zero wakeups when idle |
| Hot reload | Function-granular, state-preserving and coherent: no half-reloaded state is ever observable |
| Concurrency | Transparent suspension, explicit concurrency, structured lifetimes, data-race freedom |
| Effects | Full algebraic effects, including multi-shot, that cost nothing when unused |
| Determinism | Bit-identical results across backends and platforms, and replayable sessions |
| Security | Object-capability by construction; resource budgets per isolate |
| Embedding | Small C ABI; the host drives the VM |
| Implementation | Odin throughout. No LLVM. |

## 1.2 Principles

1. **The compiler pays once.** Anything a type, effect or layout can determine statically is never rediscovered at run time.
2. **A feature you don't use costs zero**, in time, memory and code size. This is enforced by the cost model below, not hoped for.
3. **One mechanism per concept.** Services, errors, async, generators, dependency injection, loops-with-break and non-local exit are all effects, compiled by one strategy selector.
4. **Hot reload, debugging, deoptimization and continuation capture share one metadata format**: frame-state maps (§8.6).
5. **Nondeterminism exists only at the host boundary.** Everything inside is a deterministic function of effect results.
6. **The runtime sleeps.** Idle means zero instructions retired.
7. **Agents are first-class users.** One idiomatic form per construct, a compiler that answers with fixes, and signatures that state exact authority (§13).

## 1.3 The cost model (normative)

Every feature has a defined cost when it is unused, when it is statically resolved, and in the dynamic worst case. An implementation that exceeds the "unused" column has a bug.

| Feature | Unused | Statically resolved | Dynamic worst case |
|---|---|---|---|
| Effects in general | 0: pure functions take no hidden parameters | — | — |
| Service operation (tail-resumptive) | 0 | inlined, or a direct call | one indirect call through a capability |
| `Fail` / abortive operation | 0 | a jump (handler inlined into the same frame) | one flag test after each call that may fail (§9.3) |
| Suspension (async) | 0 | — | freeze live slots into a heap continuation, O(live slots in the frames up to the prompt) |
| Multi-shot resume | 0 | — | thaw a frozen continuation, O(live slots), shared immutably |
| Loop/`break` via effects | 0 | a jump | — (loops are always specialized) |
| Generic code | 0 | specialized per layout class | layout descriptor passed in a register |
| Record field access | 0 | load at a constant offset | load at an offset passed in a register (Ohori) |
| Refcounting | 0 on unboxed values | elided by borrow inference or reuse | one non-atomic increment/decrement; atomic only on values shared across threads |
| Cycle collection | 0 for every type that can't form cycles | — | candidate buffering for cycle-capable types only |
| Hot-reload dispatch (dev) | — | patched direct call under a generation guard | one load plus an indirect call |
| Hot reload (production AOT) | 0 | — | — |
| Interrupts / fuel | 0 when not configured | one decrement-and-branch per loop back-edge | — |

---

# §2 Surface language

## 2.1 Lexical structure

**Keywords (13, reserved):** `fn do end if then else match with type effect handler handle use`

**Literal and operator words (reserved):** `true false and or not`

**Contextual words** (meaningful only in position, otherwise ordinary identifiers): `value` (handler return clause), `distinct`, `self`.

**Not keywords:** `import`, `export`, `for`, `while`, `loop`, `break`, `continue`, `escape`, `panic`, `test`. All of these are library functions or effect operations.

**Identifiers:** a leading capital marks the *type namespace* (types, effects, constructors, handlers, abilities). A leading lowercase letter marks the *value namespace* (functions, locals, modules, fields). The parser relies on this: in a pattern, `Some(x)` is a constructor pattern and `x` is a binder, with no symbol table involved. There is one exception: top-level functions may be capitalized, following the UI convention for components (`fn ProfileCard()`). Functions never appear in patterns, so this introduces no ambiguity.

**Comments:** `--` to end of line. `---` is a doc comment that attaches to the next declaration.

**Shebang.** If a file begins with `#!`, the first line is ignored, so `#!/usr/bin/env zl` makes a script executable. This applies only at byte 0, so it can't be confused with an attribute (`#name` always starts a later line).

**Number literals.** Decimal `42`, hexadecimal `0xff`, binary `0b1010` and octal `0o755`, with `_` between digits as a separator (`1_000_000`, `0xffff_0000`). A float has digits on both sides of the point and an optional exponent: `1.5`, `2.0e-3`, `6e23`. `.5` and `5.` are not literals, because `5.abs()` is a method call. A hexadecimal, binary or octal literal denotes a 64-bit pattern, so `0xffff_ffff_ffff_ffff` is `-1` and hash constants such as `0x9e37_79b9_7f4a_7c15` are written as published (Java's rule); a decimal literal outside the range of `Int` is a compile-time error (Z0106), never a silent wrap.

**String literals.** `"…"` with the escapes `\n \t \r \0 \\ \" \{ \} \$` and `\u{1F600}` (one to six hex digits naming a Unicode scalar). `\{` writes a literal brace, since `{` starts an interpolation. A `$` directly before a hole is an error (Z0134): `"${n}"` is Kotlin's, Dart's and the shell's interpolation, which in Zlang would print the `$`, so the source says which it means, `"{n}"` or `"\${n}"` (a dollar sign, then `n`). A `{` followed (after spaces) by `\`, `}` or the end of the line is a literal brace without the escape: no expression starts that way, and it is how JSON is written in a string, whose quotes are escaped, so `"{\"id\": {id}}"` is the JSON text with `id` interpolated. A counted repetition, `{3}`, `{2,}` or `{2,5}`, is literal too (interpolating a number literal says nothing, and it is how regular expressions are written). (A bare `"` after `{` starts a hole holding a string literal, `{"abc".len()}`.) Any other escape is an error (Z0126) whose fix names the intended escape. `'''…'''` raw strings have no escapes and no interpolation (§2.8).

**Attributes:** `#name` or `#name(args)` before a declaration, for example `#inline_blocks`, `#fip` or `#tail`. Attributes never change a program's meaning. They request guarantees, which the compiler either proves or reports as errors.

**Operators** (from loosest to tightest binding):
```
=>                         lambda
or
and
not                        (prefix)
== != < <= > >=            non-associative
++                         concatenation (strings, lists)
..  ..=                    ranges (half-open, closed)
|                          bitwise or
^                          bitwise xor
&                          bitwise and
<< >> >>>                  shifts (>> arithmetic, >>> logical)
+ - +% -%                  (+% -% wrap)
* / % *%
- ~                        (prefix: negation, bitwise not)
. ( ) [ ]                  field/method, call, index
```

The bitwise operators work on `Int` (and on the sized integers, §3.2). They bind more tightly than comparisons, so `x & mask == 0` means `(x & mask) == 0`. C's ordering, which makes it `x & (mask == 0)`, is a well-known trap; Rust, Go and Swift avoid it the same way. A shift by a negative amount or by at least the bit width is a defect (§3.2); `n.rotateLeft(k)` rotates. `|` keeps its other meanings where an operator can't appear: or-patterns (`A | B then`), block parameters (`do |x|`) and error unions in types (`Fail<A | B>`).

**Newlines.** The language is free-form except for one rule: *a newline ends an expression unless the next line begins with a token that cannot start an expression* (a binary operator, `.`, `then`, `else`, `end`, `with`, `)`, `]`, `}`). A `(` or `[` that begins a line therefore never continues the previous expression as a call or index. That removes Lua's `f\n(g)` ambiguity. Starting a line with `.` continues a method chain:

```
result = users
    .filter(.active)
    .map(.name)
```

Indentation has no meaning, and `zfmt` is the single canonical formatter.

## 2.2 Functions

```
fn greet(name)
    "Hello, {name}"
end

fn factorial(n)
    if n <= 1 then 1 else n * factorial(n - 1) end
end

fn add(a: Int, b: Int) -> Int
    a + b
end
```

- The last expression of a block is its value.
- Every `fn` declaration is generalized (rank-1). Recursive and mutually recursive groups are inferred as strongly connected components.
- **Every call in tail position is a guaranteed tail call.** This holds for calls through closures and capabilities as well as direct calls, because loops are library functions and recursion is idiomatic. A call is *not* in tail position when an affine value's scope ends after it (§6.5), because the close has to run afterwards. `#tail` on a function makes that case an error instead of a silent loss of the guarantee.
- Annotations are optional everywhere except for higher-rank parameters and polymorphic recursion. A signature may annotate parameters, the result (`-> T`), the effects (`! {Log, Fail<E>}`), or any of them alone: `fn transfer(a, b) ! {Ledger, Fail<BankError>}` fixes the effects and leaves the result inferred.

## 2.3 Variables: mutable value semantics

*Values* are immutable. *Variables* can be reassigned. Without a declaration keyword, the rule is:

> `x = e` **assigns** if a local variable `x` is already in scope in the current function, or in an enclosing function when the current code is a *block* (§2.4). Otherwise it **declares** `x`.

As a consequence, locals can't be shadowed. Zig forbids shadowing for the same reason: it is mostly a source of bugs. A misspelled assignment would declare a new variable, so unused variables are a compile *error*, which catches that typo. Top-level bindings are constants and can't be reassigned.

Pattern binders (`Some(user) then`, `do |user|`, parameters) always declare. A binder that collides with a local already in scope is an error, never an implicit assignment. One collision is allowed, *refinement*: when a `match` scrutinee is a local variable, an arm's pattern may rebind that name to what it matched, `match user with Some(user) then …`. Inside the arm the name means the unwrapped value; after the `match` it means the original again. This is the explicit form of the narrowing that TypeScript and Kotlin do implicitly after `if x == null`, and of Rust's `if let Some(x) = x`, and it saves inventing a second name for the same thing. Any other name a pattern binds must still be new (Z0204). Inside a *first-class* closure, assigning to a variable from an enclosing scope is an error, never a silent new declaration. When a lambda's mode isn't known yet (which happens only inside a recursive SCC), it is checked conservatively as first-class.

**Pattern bindings.** A pattern on the left of `=` takes a value apart and declares its binders: `(total, count) = stats(xs)`, `{ name, price } = item`, `((a, b), c) = nested`, `(_, last) = pair`, `{ x: px } = point`. The rest of the block is the body of a one-arm `match` on the value, which is how ML reads `let (a, b) = e in …`, so the pattern is checked like any other: a tuple pattern names every element (a pair never matches a triple), field names must exist, and a pattern that can fail to match (`Some(user) = find(id)`) is an error, Z0313, whose help points at `match`. Binders always declare, as in any pattern. Refutable bindings with an `else` branch (Rust's `let … else`) are left out: `match` already says it, and a second form of the same thing is one more for agents to choose between.

Field and index updates are sugar for rebuilding the value and assigning it back:

```
user.name = "Bob"        -- means: user = { ...user, name: "Bob" }
scores[i] = 10           -- means: scores = scores.set(i, 10)
```

When the old value is uniquely owned, which is the common case, Perceus reuse turns both into an in-place store (§10.2). This gives value semantics with no observable aliasing and imperative performance with no copies. In Hylo's terms, it is mutable value semantics with uniqueness established statically.

What first-class closures may capture: a closure that *escapes* (§2.4) may capture a variable only if that variable is never reassigned after the capture. If it is, the compiler reports an error and suggests `Ref`. Blocks, which can't escape, may freely read and assign the variables of their enclosing scope.

## 2.4 Blocks, lambdas, and escape modes

A `do` block always ends at `end`. When it appears after a call expression, it is passed as the call's last argument:

```
users.each do |user|
    total = total + user.balance      -- assigns the enclosing `total`
end

ui.column(gap: 12) do
    ui.text("Hello")
end
```

Short forms:

```
users.map(u => u.name)
users.map(.name)                     -- field accessor function
ui.button("Send", send)              -- pass a function directly
while(=> i < n) do i = i + 1 end     -- `=> e` is a zero-argument thunk
```

**`use`: flattening callbacks.** Code that runs inside a callback (a scope, a transaction, a cleanup, a handler) nests one level per callback. `use` flattens it: it takes *the rest of the enclosing block* as the callback.

```
fn importOrders(path)
    use handle Postgres(url), Logger         -- handle <rest> with Postgres(url) Logger end
    use tx = Database.transaction()          -- Database.transaction() do |tx| <rest> end
    use ensure(=> Log.line("import done"))   -- ensure(=> ...) do <rest> end
    rows = readCsv(path)
    rows.each do |r| tx.insert(r) end
end
```

- `use expr` becomes `expr do <rest> end`, and `use a, b = expr` becomes `expr do |a, b| <rest> end`. If `expr` is not a call, it is called with the block as its only argument. Everything is ordinary after that: the block's mode (second-class or first-class) is inferred as for any block, so `use Async.retry(attempts: 3)` works even though the block runs more than once. No at-most-once qualifier is needed.
- `use handle H1, h2` becomes `handle <rest> with H1 h2 end`. It takes handler references and handler values. Inline clauses are not allowed after `use`: a clause's answer replaces the value of the entire rest of the block, which is control flow at a distance, so clauses stay in the visible `handle … with … end` form.
- `use` must be followed by code in the same block (Z0128). `use x = xs.each()` compiles, but it makes the rest of the block a loop body, so the idiom lint (Z0608) asks for an explicit `do` block instead.
- At the top level, `use` is not an import. Rust's and C#'s `use path` there gets the foreign-idiom diagnostic Z0111, which points to `name = import("path")`.

It is a keyword of its own rather than a second meaning of `with`, because `with` ends the body of a multi-line `handle`, so `with Foo()` inside one would be ambiguous to the parser and to a reader. Prior art: Gleam's `use`, which is this exact desugaring; Koka's `with` statement; OCaml's binding operators (`let*`); Roc's backpassing.

**Escape modes (inferred).** Every function-typed parameter is either **second-class**, meaning it is only called or passed on to other second-class parameters, or **first-class**, meaning it may be stored, returned or captured by something that escapes. The mode is inferred from the callee's body and is part of its signature. Effekt calls the second-class kind *blocks*, and Swift distinguishes non-escaping from `@escaping` closures.

Why it matters:

| | Second-class (block) | First-class (closure) |
|---|---|---|
| Allocation | none: the environment is the enclosing frame | one RC object, or none after escape analysis |
| May assign enclosing variables | yes | no |
| May capture scoped-control capabilities (§4.4) | yes | no (compile error) |
| Inlining | guaranteed when the callee is known (§8.5) | heuristic |

`each`, `map`, `for` and `while` take blocks. `ui.button` stores its callback, so it takes a closure. Users never write the mode, but the IDE shows it.

## 2.5 Control flow

`if`/`then`/`else`/`end` and `match`/`with`/`end` are expressions. If `else` is omitted, the type is `Unit`. When `else` is immediately followed by `if`, the chain shares a single `end`, which keeps multi-way conditionals from ending in `end end end` without adding an `elif` keyword:

```
label = if n > 0 then "pos" else if n < 0 then "neg" else "zero" end
```

```
fn area(shape)
    match shape with
        Circle(r) then Float.pi * r * r
        Rectangle(w, h) then w * h
        Triangle(a, b, c) then
            s = (a + b + c) / 2
            (s * (s - a) * (s - b) * (s - c)).sqrt()
    end
end
```

Patterns: constructors, literals, records (`{ name, age: a }`), tuples, lists (`[first, ...rest]`), or-patterns (`A | B`, nested as `Some(1 | 2)`; every alternative binds the same names at the same types, Z0311), guards (`Some(x) if x > 0 then`), and `_`. Matching must be exhaustive *relative to the scrutinee's constructor set* (§5.3). Matches compile to Maranget decision trees, which become jump tables over dense tags.

## 2.6 Loops and non-local exit come from the library

There are no loop keywords. The standard library defines them as ordinary functions taking blocks. Each one handles a `Loop` effect *declared in its parameter type*, so `break()` and `continue()` are effect operations that compile to jumps (§9.2):

```
for(0..n) do |i|
    if skip(i) then continue() end
    if done(i) then break() end
    work(i)
end

loop do
    msg = Channel.receive(inbox)
    if msg == Stop then break() end
end
```

A non-local early return uses `escape`, an escape continuation in the style of `call/ec`:

```
fn findFirst(xs, pred)
    escape do |found|
        xs.each do |x|
            if pred(x) then found(Some(x)) end
        end
        None
    end
end
```

When the loop function is known, which is always true for the standard library, the block is inlined and the `Loop` and `escape` handlers resolve statically. The result is the same machine code a `for` keyword would produce. This is a *guarantee* (§8.5), not an optimization the compiler may skip.

## 2.7 Method syntax

`x.f(a)` resolves in this order:

1. a record field `f` of `x`, called if it is a function;
2. a function `f` in the module that defines `x`'s nominal type;
3. an ability method `f` for `x`'s type;
4. a function `f` in lexical scope (uniform call syntax, as in Koka).

The lookup is type-directed. When the type of `x` isn't known yet, the constraint is deferred to the end of the declaration's SCC. If it is still ambiguous at generalization time, that is an error that lists the candidates. A record field and a method with the same name on the same type is a declaration error.

`x.f` without parentheses, where `f` isn't a field, is a *method reference*: the closure `(...args) => f(x, ...args)`.

A function declared on a type is a **method** when its first parameter is the receiver: unannotated (`fn Point.norm(p)`) or annotated with the owner type (`fn Float.sin(x: Float)`). Otherwise it is a **static function** called through the type (`fn Duration.ms(n: Int)`, `Duration.ms(5)`), and it never competes in `x.ms()` resolution, so `250.ms()` finds `Int.ms` unambiguously.

**Receivers nothing determines.** A call `x.each(...)` whose receiver's type is still unknown at the end of inference is resolved by learning the type elsewhere in the component (re-inference with a hint). If nothing determines it and `List` has the method, the receiver is a `List`, as an unconstrained numeric literal is an `Int`. So `fn total(xs) ... xs.each ... end` infers `(List<Int>) -> Int`, and adding `Channel.each` to the library breaks no program. A method `List` lacks (`x.unwrapOr(0)`: `Option` or `Result`) is still ambiguous (Z0210), and the help offers each annotation.

## 2.8 Strings

UTF-8 and immutable. `"Hello, {expr}"` interpolates any expression whose type has `Show`.

**Format specifications.** A hole may end with `:spec`, as in Python's and Rust's format strings: `"{price:.2}"`, `"{n:>8}"`, `"{id:08x}"`, `"{ratio:+.1e}"`. A spec is `[[fill]align][sign]['0'][width]['.' precision][kind]`, where align is `<`, `>` or `^`, sign is `+`, and kind is `x`, `X`, `b`, `o` (integers), `e` (floats) or `?` (the debug form, with strings quoted). The first `:` at the top level of the hole starts the spec. A record literal or a named argument inside the hole is inside braces or parentheses, so it is never confused with one. Specs are checked at compile time against the value's type: `.2` needs a `Float` or a `String`, and `x` an integer (Z0127). `value.format(spec)` applies a spec computed at run time. `'''…'''` delimits multi-line raw strings. Lengths, indexes and slices count Unicode scalars (code points), so a slice never splits a character, and iteration is over scalars (grapheme clusters through the library).

## 2.9 Grammar sketch

```
module      ::= item*
item        ::= attr* (fnDecl | typeDecl | effectDecl | handlerDecl | binding | expr)
attr        ::= '#' ident ('(' args ')')?
fnDecl      ::= 'fn' name '(' params? ')' ('->' type ('!' row)?)? block 'end'
typeDecl    ::= 'type' Name typeParams? ( '=' 'distinct'? type | typeBody 'end' )
typeBody    ::= ( ctorDecl | fieldDecl | fnSig )*            -- variants | record | ability
fieldDecl   ::= name ':' type ('=' expr)?                     -- a default (§3.3)
binding     ::= (Name '.')? name (':' type)? '=' expr          -- `Float.pi = …`: a constant that belongs to a type
effectDecl  ::= 'effect' Name typeParams? opSig* 'end'
handlerDecl ::= 'handler' Name ('(' params ')')? ':' type block? clause* 'end'   -- block: initialization (§4.3)
clause      ::= 'fn' opRef '(' patterns? ')' ('with' name)? block 'end'
handleExpr  ::= 'handle' (expr | NEWLINE block) 'with' (handlerRef | valueExpr | clause)* 'end'   -- valueExpr: a handler value (§4.4)
matchExpr   ::= 'match' expr 'with' (pattern ('if' expr)? 'then' block)* 'end'
ctorRef     ::= Upper ('.' Upper)?                         -- `Some`, `NetError.Timeout` (§3.4)
ifExpr      ::= 'if' expr 'then' block ('else' block)? 'end'
doBlock     ::= 'do' ('|' params '|')? block 'end'
useStmt     ::= 'use' ( 'handle' handlerItem (','? handlerItem)* | (name (',' name)* '=')? expr )   -- the rest of the block is the body (§2.4)
lambda      ::= ident '=>' expr | '(' params ')' '=>' expr | '=>' expr | '.' ident
```

The grammar is LL(1) apart from the lambda forms, which a bounded lookahead resolves (a `)` followed by `=>`).

---

# §3 Types

## 3.1 Foundation: HM + rows, not subtyping

The type system is Hindley–Milner with level-based generalization, extended with:

- **row polymorphism** for records (Leijen's scoped labels), effects (scoped labels, so duplicate labels are allowed) and restricted variant sets (§5.3);
- **qualified types** for abilities (§3.8);
- **modes** (§2.4) and **linearity qualifiers** (§5.5) as attributes on function and row types;
- **Rose-style row mapping** (§5.6).

*Rejected alternative:* algebraic subtyping (MLsub, Simple-sub, MLstruct). It is elegant and also principal, but rows serve this language better for three reasons. (1) A row type is a canonical, hashable value, which is the basis of interface-hash early cutoff (§7.2). (2) Exact types at every use site make record layouts static, whereas width subtyping forces dynamic lookup or coercions. (3) Displayed types stay small and readable.

## 3.2 Primitives

```
Unit  Never  Bool  Int  Float  String  Bytes  Char
I8 I16 I32 I64  U8 U16 U32 U64  F32 F64
```

`Int` is `I64` and `Float` is `F64`. Values never convert implicitly between them, but an integer *literal* is an `Int` or a `Float` as its context needs: `total = 0` followed by `total = total + price` makes `total` a `Float`, `[1, 2.5]` is a `List<Float>`, and `amount: Float = 3` is `3.0` (Go's untyped constants, Swift's and Haskell's literals). A literal nothing makes a `Float` is an `Int`, decided before the function is generalized, so `fn inc(x) x + 1` takes `Int`s; a method called on one makes it an `Int` at once; and a literal is never anything but a number (`1 + "two"` is still a mismatch). Integer overflow, division by zero, and shifts by a negative amount or by at least the bit width are **defects** (§5.4). The bitwise operators (§2.1) treat `Int` as 64-bit two's complement. `+% -% *%` wrap. `Float` follows IEEE-754 binary64, has no implicit FMA contraction, and canonicalizes NaNs at observation points (`==`, hashing, serialization), so results are bit-identical on every backend.

SIMD types `F32x4`, `I32x8` and so on are first-class values with lane-wise operators. They are not a separate dialect.

## 3.3 Records

```
user = { id: 42, name: "Alice", active: true }

fn getName(value)
    value.name
end
-- getName : { name: a | r } -> a
```

A record's layout is *canonical*: fields are sorted by (alignment descending, label name). Equal row types therefore have equal layouts in every module, every generation and every backend.

Named record types are structural aliases that may carry defaults:

```
type Settings
    theme: String
    fontSize: Int = 14
    animations: Bool = true
end

s = Settings({ theme: "dark" })    -- the type name constructs and fills defaults
s = Settings(theme: "dark")        -- the same, with named arguments
```

Field defaults are what make most state migrations automatic (§11.4). A default is a pure expression, evaluated afresh at every construction (each one is compiled as a function, so a generic default is instantiated per use, and a reload runs the *new* code's defaults). A field of type `Option<T>` without a default starts as `None`, the same value a reload gives a newly added `Option` field. A literal record of the right shape is also a `Settings`. Where a `Settings` is expected, because a function is declared to return one, a parameter or a binding is annotated with it, or an `if` or `match` branch flows into one of those, a literal that leaves out fields with defaults gets them: `fn settings() -> Settings` may end with `{ theme: "x" }`, and `s: Settings = { theme: "x" }` works. Inference already carries the expected type into branches and arguments, so this needs no annotation beyond the one that names the type; a literal that leaves out a field *without* a default is still Z0310 (or a type mismatch where no record type is expected).

## 3.4 Variants

```
type Shape
    Circle(radius: Float)
    Rectangle(w: Float, h: Float)
end

type Option<T>
    Some(T)
    None
end
```

Constructors are nominal: each belongs to exactly one type. A value of type `Shape` may be *refined* to a subset of its constructors (§5.3). A type with **one** constructor that names its fields (`type Point  Point(x: Float, y: Float)  end`) is a nominal record: `Point(1, 2)` builds one, `p.x` reads a field, and `{ ...p, x: 9 }` and `p.x = 9` rebuild it through the constructor, so it has a record's conveniences and a nominal type's identity (`print`, `==` and `<` use its own `show`/`compare`, unlike a structural `type P = { … }`, Z0435).

A constructor's identity is `Type.Ctor`, so two modules may each declare `Timeout`, and adding a module never changes the identity of a constructor that already exists (hot reload keys live values by it, §11.4). Source may always write `NetError.Timeout`, in expressions and patterns. A bare `Timeout` resolves, in order, to: the only constructor with that name; the constructor of the expected type (an annotated binding, a parameter, a pattern's scrutinee, the error types a `Fail.raise` clause can receive); the one declared in the current file. Anything else is ambiguous (Z0211), and the fixes offer each qualified form. Values print the bare name.

## 3.5 Tuples, lists, maps

`(a, b)` tuples are unboxed records (register 47); their fields are written by number, `pair.0` and `pair.1` (`t.1.0` for nesting), and a field past the end says how many the tuple has. The internal names `_0`, `_1` are accepted with an idiom lint (Z0609). `[1, 2, 3]` is a `List<Int>`: contiguous, with value semantics and in-place updates when unique. `Map<K, V>` and `Set<T>` are persistent sorted trees (register 43): iteration is in key order, so it is deterministic without hash seeds. A map literal is `["ann": 3, "bob": 9]`, with any expressions as keys (`[user.id: user]`), and `[:]` is the empty map: Swift's spelling, chosen because brackets can't be confused with a record (`{ name: v }`), so a variable key means its value, never a field name; Python's and JSON's `{"a": 1}` is Z0129 with a fix to brackets. A map prints in the same form. Their surface is `Map.new()`, `Map.fromList(pairs)`, `m.get(k) -> Option<V>`, `m.set(k, v)` (a new map), `m.has(k)`, `m.remove(k)`, `m.update(k, f)`, `m.len()`, `m.keys()`, `m.values()`, `m.entries()` and `m.each do |k, v| … end`.

## 3.6 Function types

```
(A, B) -> C ! e
```

`e` is the effect row. A function type also carries a *mode* for each function-typed parameter (§2.4) and *linearity qualifiers* on row entries (§5.5). Both are inferred and only displayed when relevant.

## 3.7 Distinct types

```
type UserId = distinct Int
```

A `distinct` type has a zero-cost representation, no implicit conversion, and its own ability instances. `UserId(5)` builds one; `id.value()` (synthesized for every distinct type) or a match on `UserId(n)` unwraps it, and `id.0`, `id.value`, `id.raw` are diagnosed with that fix. A distinct number keeps its base type's arithmetic.

## 3.8 Abilities

An ability is a `type` whose body contains only function signatures:

```
type Hash
    fn hash(self) -> U64
end
```

Rules, chosen for coherence and inference speed:

- An ability has a single type parameter (`self`). Multi-parameter abilities, overlapping instances and higher-kinded abilities are not supported.
- An instance for `T` is the set of correspondingly named functions with `self: T`. It must be declared in `T`'s module or in the ability's module (the orphan rule), so it is globally unique and coherent.
- `Eq`, `Ord`, `Hash` and `Show` are **derived structurally** for every type unless an instance is written by hand. Functions and capabilities have none of them.
- Numeric literals are polymorphic over the built-in `Num` ability and default to `Int` or `Float` at generalization.
- **Operators are abilities.** `+ - * / %` and prefix `-` call the prelude abilities `Add`, `Sub`, `Mul`, `Div`, `Rem` and `Neg`, whose methods take and return `Self` (`fn add(self, other: Self) -> Self`). `Int` and `Float` implement them as primitives, and any variant type may too: `type Vec2 V(Float, Float) end` with `fn Vec2.add(a, b) ... end`. At a known type the call resolves statically and costs nothing extra. In generic code it is an ordinary ability constraint, so `fn sum(a, b) a + b end` has type `(a, a) -> a where a: Add`, and an unconstrained use defaults to `Int`, as literals do. Comparison and equality stay structural unless a type writes `compare` or `eq` by hand (above). `distinct` types over numbers keep their base type's arithmetic (`Meters + Meters`), but mixing them with the base type needs an explicit conversion (§3.7). Wrapping, bitwise and shift operators are not overloadable; they are defined only for integers. Prior art: Rust's `std::ops` and Swift's operator protocols. Haskell's single `Num` class is too coarse: a `Duration` can be added to another but not multiplied by one.
- Abilities compile to dictionary passing, which the specializer removes for known types (§8.3).

Abilities resolve by *type*. Effects resolve by *scope*. A set needs one global ordering per type, which is why the two mechanisms are kept separate.

---

# §4 Effects: semantics

## 4.1 Declarations

```
effect Database
    find(id: Int) -> User ! Fail<UserError[UserNotFound]>
    insert(user: User) -> User
end

effect Choose
    pick() -> Bool
end

effect Fail<E>
    raise(error: E) -> Never
end
```

An operation's signature may include effects, as `find` does above. Those are *bidirectional effects* (Zhang et al., OOPSLA 2020): effects that the *handler's* implementation can raise *at the perform site*, so the *caller* must handle them. They are part of the public contract, which means an implementation can never smuggle in an error or a dependency the contract doesn't declare.

## 4.2 The core decision: lexical capability passing

Draft 0.1 had Koka's semantics: an operation goes to the dynamically nearest enclosing handler. That causes *accidental handling*. If a higher-order function installs its own `Fail` handler, it silently intercepts failures raised by the callback it was given. It also forces runtime handler lookup in polymorphic code.

Zlang adopts **lexical scoping via capability passing** (Effekt; System C; Lexa; and the *tunneling* semantics of Zhang & Myers, POPL 2019):

1. A function whose inferred row contains a *concrete* effect `E` receives an **implicit capability parameter** for `E`. The effect row *is* the list of implicit parameters.
2. An effect *variable* `e` in a row is passed as an **opaque capability bundle**. Code that is polymorphic in `e` can pass the bundle on but can never handle anything inside it. That is tunneling.
3. A function **value** (a lambda, a block, or a reference to a named `fn`) **captures** the capabilities in scope where it is *created*. There is one exception: concrete effects that appear in the *expected parameter type* it is passed to (bidirectional inference) stay **latent** and are supplied by the callee. This is how `for` gives its block the `Loop` capability.
4. `handle body with H` makes `H` the capability for `body`, by lexical scope.

What follows:

- `E.op(...)` *always* knows its target slot statically: a parameter register, a captured slot, or a known handler. There is no handler stack to search, ever.
- Accidental handling is impossible.
- A pure function has *no* capability parameters, so effects cost nothing in pure code. This is a literal fact of the calling convention.
- Dependency injection, mocking and configuration all reduce to "which capability is passed".

## 4.3 Handlers

```
handler LiveUsers: Users
    fn find(id)
        match Cache.get(id) with
            Some(user) then user
            None then
                user = Database.find(id)
                Cache.set(id, user)
                user
        end
    end

    fn create(user)
        Database.insert(user)
    end
end

handler Postgres(url: String): Database
    conn = Pg.connect(url)                   -- initialization; its effects are the handler's init effects
    fn find(id) conn.queryOne(...) end
    fn insert(user) conn.insert(...) end
end
```

Inferred:

```
LiveUsers : Handler<Users, needs { Cache, Database }>
Postgres  : (String) -> Handler<Database, needs { Net }> ! { Net, Fail<PgError> }
```

The type system distinguishes all five things Draft 0.1 asked for: the contract's effects (in the `effect` declaration), init effects (the function type of `Postgres`), per-operation effects (`needs`), the effects remaining after composition (the row of the `handle` expression), and the effects captured by closures (which appear in the row of whatever created the closure).

**Inline handlers and control:**

```
results = handle compute() with
    fn value(result) [result] end
    fn Choose.pick() with resume
        resume(true) ++ resume(false)
    end
end
-- [11, 12, 21, 22]
```

A clause written without `with resume` is **tail-resumptive**: its result becomes the operation's result. A clause with `with resume` receives the continuation. Handlers are **deep**: resuming reinstalls the handler. Shallow handlers are not provided, because they can be expressed with deep ones and every extra variant costs in the compiler and in documentation.

**Refutable clauses.** `fn Fail.raise(UserAlreadyExists) ... end` handles only that constructor. Values that don't match are forwarded to the outer capability, and the type subtracts the handled constructor (§5.3).

## 4.4 Capability classes and the lifetime problem

Every handler is classified at its definition from its clauses. The class decides whether its capability may escape:

| Class | Definition | Representation | First-class (may escape)? |
|---|---|---|---|
| **Service** | All clauses are tail-resumptive | a refcounted record of closures (a vtable plus an environment) | **Yes**: it lives as long as anything references it |
| **Root control** | Installed at the root of every fiber by the runtime: `Async` (the scheduler: suspension, spawning, cancellation), plus host effects such as `Console`, `Fs`, `Env`. Services are built on top of these. | a per-fiber slot | **Yes**: every fiber has one, and host entry always happens on a fiber |
| **Scoped control** | Uses `resume` non-tail, aborts (an operation returning `Never`), or resumes more than once, and is installed by `handle` | a prompt on the current stack | **No**: it is second-class |

A first-class closure that would capture a scoped-control capability is a compile error. Take a UI callback that calls an operation able to raise `Fail`, where `Fail` is handled by an enclosing `handle`. The error tells the user to handle the failure inside the callback, or to pass it to a callback parameter whose type declares it. This is the rule 0.1 was missing: **deferred callbacks can never outlive the handlers they depend on**, and the check is *static*.

Service handler values can also be called directly. That is how two instances of the same service coexist:

```
primary = Postgres(url1)
replica = Postgres(url2)
replica.find(42)                 -- explicit instance

handle App() with primary end    -- `Database` inside App means primary
```

(Prior art: Koka's named handlers, Xie et al., OOPSLA 2022. Here they fall out of capability passing and need no extra feature.)

## 4.5 Errors

```
type UserError
    UserNotFound(Int)
    UserAlreadyExists(String)
    InvalidId(Int)
end

fn fail(error)
    Fail.raise(error)
end
```

Errors are ordinary `Fail<E>` operations, specified fully in §5.3.

## 4.6 Composition: wiring by dependency

```
handle App() with
    LiveUsers
    MemoryCache
    Postgres(url)
end
```

`handle` *solves the dependency graph*. `LiveUsers` needs `{Cache, Database}`, which `MemoryCache` and `Postgres` provide. `Postgres` needs `{Net}`, which isn't provided in the list, so it stays in the row of the `handle` expression. Order in the list carries no meaning, except when **two handlers in one list handle the same effect**. In that case the list order is inner-to-outer, and the compiler requires an explicit `inner = ...` binding or warns about ambiguity. Cycles are errors. Handlers that are unused produce a warning.

This is Effect.ts's `Layer` composition and compile-time DI (Dagger), done by the type checker with no runtime registry.

---

# §5 Effects: typing

## 5.1 Inferred signatures

```
fn getProfile(id)
    if id <= 0 then fail(InvalidId(id)) end
    user = Users.find(id)
    Logger.info("Loaded {user.name}")
    user
end
```

Inferred, never written:

```
getProfile : (Int) -> User ! { Users, Logger, Fail<UserError[InvalidId | UserNotFound]> }
```

## 5.2 Effect rows

Rows use scoped labels, so duplicate labels are allowed. Under lexical semantics, duplicates appear only for *distinct capabilities*, for example two `State<Int>` instances. They are never collapsed.

A row is stored as a sorted, interned array of `(label, args, qualifier)` plus an optional tail variable (§7.5). Unifying two rows is a sorted merge, not a search.

## 5.3 Errors: restrictable variant sets

Precise error inference needs "this function can raise `InvalidId` or `UserNotFound`, but not `UserAlreadyExists`". Zlang uses **restrictable variants** (Flix, ECOOP 2023). A nominal variant type `T` may be indexed by a constructor set: `T[A | B]` is a value of `T` known to be built with `A` or `B`.

- A constructor expression `InvalidId(3)` has type `UserError[InvalidId | s]`, where the set variable `s` is open.
- `Fail<E>` is indexed by the restricted type. Raising different constructors of the same type unions their sets. Raising errors of *different types* gives distinct row entries: `Fail<UserError[...]>, Fail<PgError[...]>`.
- **Handling subtracts.** A refutable clause `fn Fail.raise(UserNotFound(_))` turns `Fail<UserError[s]>` into `Fail<UserError[s \ UserNotFound]>`. An empty set removes the entry.
- `match` is exhaustive relative to the set, so a `match` on a `UserError[InvalidId]` needs only one arm.
- Set constraints are solved by Boolean unification over constructor sets (Flix, OOPSLA 2020). That is decidable, and fast in practice for sets the size of real error enums.
- **Row identity.** `Fail` entries are keyed by the head constructor of the error type, so `Fail<UserError[..]>` and `Fail<PgError[..]>` are *different labels* and can be handled independently. A clause selects its entry through the type of its pattern. A catch-all `fn Fail.raise(e)` needs an annotation when several entries exist, rather than picking one silently.

```
handle register(name, email, password) with
    fn Fail.raise(UserAlreadyExists(_))
        Users.findByEmail(email)
    end
end
-- the remaining row has UserError[InvalidEmail | PasswordTooShort]; UserAlreadyExists is gone
```

There is no manual propagation syntax and no `?`. Propagation is the absence of a handler.

## 5.4 Errors versus defects

*Errors* are expected and typed. They live in rows, and callers must handle them or pass them on.

*Defects* are bugs: overflow, out-of-bounds indexing, `panic(msg)`, a violated assertion, a non-exhaustive match on a value from an older code generation. Defects are **not** in rows. A defect aborts the current fiber, cleanup runs (§6.5), and the fiber's supervisor observes `Defect(info)`. This matches Effect.ts's split between `Fail` and `Die`, and it keeps signatures honest without filling every row with `Panic`.

Indexing has two forms. `xs[i]` returns `T` and raises a defect when out of bounds. `xs.get(i)` returns `Option<T>`. Maps index the same way: `m[k]` is the value (a missing key is a defect) and `m.get(k)` the `Option`; `m[k] = v` is `m = m.set(k, v)`, as `xs[i] = v` updates a list (§2.3).

`Option` and `Result` follow the same split. `o.unwrap()` and `r.unwrap()` assert a value is there, so absence is a defect (Z0904, reported at the call); `o.expect("why it must be there")` says why. When absence or failure is expected, it is handled, not asserted: `match`, `unwrapOr(d)`, or a typed error, `o.orFail(NotFound(id))` and `r.orFail()`, which raise `Fail` with the concrete error type (both are rewritten at the call into a `match`, so the error type is the one written there). The rest of the surface: `isSome`/`isNone`, `isOk`/`isErr`, `map`, `mapErr`, `andThen`, `orElse`, `o.okOr(e) -> Result`, `r.ok() -> Option`.

## 5.5 Linearity and multi-shot continuations

Here is the hazard. A continuation that captures a live file handle and is resumed twice closes that file twice. Links had exactly this soundness bug (Tang et al., POPL 2024).

Zlang's solution, which is inferred and almost always invisible:

- Types have a **linearity kind**: *unrestricted*, or *affine* (used at most once). Native resource handles are affine because their descriptors say so (§12.2), and so is any type that contains one. A record holding a file is affine.
- Each row entry carries a **control-flow linearity qualifier**. `E` means continuations captured at `E` operations may be resumed any number of times, and `E¹` means at most once. A function that holds an affine value live across an `E` operation infers `E¹`.
- A handler whose clause resumes more than once (detected syntactically, or by flow when `resume` escapes into a data structure) discharges only `E`, never `E¹`. Applying it to a computation whose row has `E¹` is a type error that names the live affine value and the operation.
- Handlers that resume once (services, async, generators) discharge both.

**Ownership (implemented, register 66).** A parameter is *lent* unless the function moves it on some path (then it is a *sink*); both are inferred. Returning, storing in a constructor, record or list, binding to another name and passing to a sink move a value; reading, method calls, `show` and comparisons lend it. Using a moved resource (Z0447), moving what is lent or captured by a block (Z0448), copying or dropping it (Z0449), leaving it unowned (Z0450) and reassigning its name (Z0451) are errors. Generic code that copies or drops a value of type `a` carries the hidden constraint `a: $Unrestricted`, which is checked where `a` becomes a resource.

The IDE shows the `¹` qualifier only in error messages. (Prior art: Tang, Hillerström, Lindley and Morris, *Soundly Handling Linearity*, POPL 2024. Van Rooij and Krebbers, *Affect*, POPL 2025.)

## 5.6 Row-generic programming

`Async.all({ users: Users.list, projects: Projects.list })` has to produce `{ users: List<User>, projects: List<Project> }`. That is a *mapping over a row*. Zlang supports two primitive row combinators, `Row.map` and `Row.fold`. Their typing follows Rose (Morris & McKinna, POPL 2019; Hubers & Morris, ICFP 2023), restricted to type-level functions drawn from a fixed, first-order set: function result, `Option`, `Fiber`, `List`. That keeps inference decidable and fast. With them, `Async.all`, `Json.decode` of record types, form builders and similar library functions are typed precisely with no macros.

## 5.7 Inference boundaries

- Rank-1 polymorphism is inferred. Higher-rank polymorphism needs an annotation.
- Polymorphic recursion needs an annotation.
- Only `fn` declarations are generalized.
- Abilities resolve by type with no search: one instance per type (§3.8).
- There are no implicit conversions and no type-level computation beyond §5.6.
- Every inference problem is local to one SCC of declarations. Constraints never cross declarations except through generalized interfaces.

---

# §6 Concurrency, parallelism, resources, determinism

## 6.1 Async without coloring

```
fn loadProfile(id)
    user = Users.find(id)
    avatar = Http.get(user.avatarUrl)
    { user, avatar }
end
```

`Http.get` may perform `Suspend`, a root-control operation. A synchronous and an asynchronous implementation of `Users` share the interface. The caller's code is identical, and so is its *compiled* code, because the capability's class only affects code at the operation, never at the call.

## 6.2 Fibers and structured concurrency

```
Async.scope do
    agent = Async.spawn do Agent.run(prompt) end
    Logger.info("Agent started")
    response = agent.join()
    Console.print(response.text)
end
```

Follows Trio's nursery model, with the nursery passed as a **lexical capability** rather than a value:

- `Async.scope`'s block receives a `Spawn<E>` capability (a latent effect of its parameter, §4.2 rule 3). `Async.spawn` performs it, so a fiber belongs to the *lexically* enclosing scope, and a helper that starts fibers says so in its signature (`! {Spawn<HttpError>}`). There is no ambient "current scope" to get wrong.
- `Async.spawn(body: () -> a ! {Fail<e>}) -> Fiber<a> ! {Spawn<e>}`: the block's `Fail<e>` is latent, and the scope's `E` absorbs `e`. The scope's own row therefore lists the union of every child's failures, merged precisely (`Fail<Oops | Nope>`), and nothing is erased to a top type.
- **Fail-fast supervision.** When a child fails, the scope records the first failure, cancels every other fiber in it, and *interrupts its owner*: the owner fiber is unwound to the scope by raising the failure through the scope's own `Fail` capability at its current suspension point, which is the same abortive unwind as any `Fail` (§9.3). The scope then re-raises the failure to its caller. If the block itself fails, the children are cancelled the same way.
- `fiber.join() -> a` **never fails**. A failed child never returns to a joiner, because its scope is already unwinding, and joining it from outside its scope is a defect (Z0914). `Fiber<a>` therefore needs no error parameter, and `Async.all`, `race` and `timeout` are ordinary prelude functions over `Async.scope` with exact error types.
- A scope can't complete while its fibers run. Leaving it early (an abortive operation such as `escape`, or an outer failure, unwinding past it) cancels its fibers. No fiber outlives its scope.
- The program root also provides `Spawn`, but only for fibers that **cannot** fail: its `E` is the empty union. A fallible fiber outside any scope is a compile error (Z0431), not a lost exception. Starting a fiber through a `Spawn` capability that outlived its scope is a defect (Z0916).
- Detached work needs an explicit, longer-lived scope: open the scope around both the spawner and the work.
- `fiber.cancel()` and `fiber.status()` (`"running"`, `"done"`, `"cancelled"` or `"failed"`) are available.

**Cancellation** is delivered at suspension points and at explicit `Async.check()` calls, as an abortive unwind that runs cleanups. While cleanup code runs, cancellation is masked.

## 6.3 Library concurrency

`Async.all`, `Async.race`, `Async.timeout`, `Async.retry`, `Async.parallel(xs, limit: n)`, channels and semaphores are ordinary effect-polymorphic library functions. None of them is compiler magic. Their typing depends only on §5.

## 6.4 Parallelism and data-race freedom

The scheduler uses **one worker per core** with no work stealing by default, so fibers stay pinned (Seastar's model). That costs no atomics in the common path and keeps caches warm. Embedded hosts default to a single worker.

Values fall into three kinds, all inferred:

| Kind | What | Crossing threads |
|---|---|---|
| **Immutable** | records, variants, lists and strings that contain no `Ref` and no affine values | Freely. The first time a value is shared, its refcount is marked *shared* and switches to atomic operations from then on (Koka, Lean 4). Values that are never shared never pay atomics. |
| **Local** | contains a `Ref` or other mutable state | Never. Confined to its fiber. |
| **Affine** | contains native resources | Only by *move*, when the descriptor declares the resource thread-movable. |

`Parallel.map(xs) do |x| ... end` and `Async.parallel` run on several workers *only if* the block is `Send`, meaning it captures no Local values and uses only thread-safe service capabilities. The compiler checks this. Thread-safety is *inferred*: a handler is thread-safe when its environment is Immutable-kind and everything it needs is thread-safe. Native handlers declare it in their descriptor. Data races are impossible by construction (the same guarantee Pony and Verona provide, reached through inferred kinds rather than annotations).

## 6.5 Resources

Affine resources **close themselves at the end of their lexical scope**, deterministically and on every exit path: normal completion, error, defect or cancellation. A resource that is *moved* (returned, stored, sent) closes at the end of its new owner's scope.

**A program's own resources.** A nominal type (one with constructors) that declares `fn T.close(x)` is a resource too: ownership is checked as for a native handle, and where the owner's scope ends, `T.close(x)` runs and then the native handles `x` holds close (Rust's `Drop`: `drop`, then the fields). Inside `T.close` the parameter is not owned, so closing doesn't recurse. A structural record (`type T = { … }`) can't be one, because its values aren't marked with the type; a `close` defined for it is an ordinary function. The native handles' own `close` (`File.close`) is the early close that consumes the handle, not this rule.

```
fn copy(src, dst)
    input = File.open(src)          -- affine
    output = File.create(dst)       -- affine
    input.pipeTo(output)
end                                  -- both closed here, in reverse order
```

**Resources owned by handlers.** A handler instance lives exactly as long as the `handle` that installs it, so the `handle` owns the instance's resources, through its arguments (register 148). `handle app() with Postgres(Db.connect(url)) end` opens the connection, the instance's clauses borrow it, and it closes when the `handle` ends, on every exit path. A resource the program already owns is lent to the instance (`with Postgres(conn)`) and closes with its owner. Clauses may use a parameter but not move or close it (Z0448), and a resource opened in the handler's own initialization would have no owner (Z0455): the parameter is where it goes. Capabilities that refer to the instance are ordinary shared references. They can't outlive the `handle`, so a connection is never closed while one still refers to it. Using the resource through the handler's operations is serialized on the owning fiber.

```
handler FileLog(out: File): Log
    fn Log.line(text) writeText(out, "{text}\n")
end

handle run() with FileLog(File.create("app.log")) end   -- closed here, however run() ends
```

**Fibers that borrow resources.** A closure that outlives a resource's owner can't capture it (Z0449). A fiber spawned into an `Async.scope` that sits inside the owner's scope doesn't outlive the owner: the scope returns only after every fiber in it has ended, by finishing, failing or being cancelled with its cleanups run (§6.2). Such a fiber may borrow any resource owned outside the scope's body, so one fiber writes a child's stdin while another reads its stdout. The rule is lexical: the `Async.spawn` call must be inside the scope's body with no `handle` that could serve `Spawn` in between, and a resource owned inside the body is still refused, because the body's end closes it while its fibers may still run. Every closure between the owner and the use is checked, not only the innermost, so a block inside a stored closure can't smuggle a resource out. This is the Trio nursery argument applied to ownership, and it makes stage 1 linearity accept the streaming patterns of §20.2 without lifetimes or annotations.

`ensure(cleanup) do … end` attaches ad-hoc cleanup to a block (register 60). Cleanup runs before the fibers that depend on the resource are released, and never after (structured concurrency guarantees the ordering).

**Cleanups inside captured continuations.** A control clause's continuation holds the cleanups of the code it captured. Resumed, that code finishes and runs them. A continuation that can't outlive its clause and wasn't resumed by its end is finalized there (register 135). One that may outlive it (stored, passed on) and is never resumed gives up its cleanups when the program ends, newest capture first (register 147). Resources never wait that long: one live across an operation whose continuation may escape or be resumed twice is a compile-time error (Z0454).

## 6.6 Determinism and replay

All nondeterminism (time, randomness, I/O, scheduling decisions, host input) enters through handlers. Map iteration is insertion-ordered, floats are deterministic, and addresses can't be observed. As a result:

- **Record/replay.** The runtime can log every result crossing the host boundary, plus every scheduling decision, into a compact append-only log. Replaying the log reproduces the session *exactly* (rr, but at the language level, and cheap).
- **Time-travel debugging.** The debugger can step backwards by replaying from periodic checkpoints.
- **Edit-and-replay.** After a hot reload, the tool can re-run a recorded session against the new generation and report the first point where its effect trace *diverges*. A bug report becomes a regression test.
- **Simulation testing.** Swapping the root scheduler and the I/O handlers for deterministic simulated ones lets the test runner explore interleavings and inject faults reproducibly from a seed (FoundationDB, TigerBeetle VOPR).

**Time.** The scheduler's clock is either *real* or *virtual*, and the scheduling order is the same in both: FIFO, then timers by deadline. `zl run` uses real time, because a script's sleeps and timeouts meet real programs, pipes and people: `Async.sleep(1.seconds())` waits a second, and `c.waitFor(5.seconds())` gives a child five. `zl test`, `--replay` and `--virtual-time` use a virtual clock that jumps straight to the next deadline when nothing else can run, so a test of retries with minute-long backoff takes microseconds and prints the same timestamps every time. A virtual clock still meets the outside world: when fibers wait on descriptors, the scheduler waits for the earliest of a descriptor and the next deadline, and the virtual clock advances by the real time spent waiting. An embedding host drives time itself (§12.3). A trace records the scheduling decisions that depended on the outside world: which operation suspended its fiber, which completions one poll resumed together, and when each timer fired with the clock's value. Replay follows those records instead of the clock and the poller, so it reproduces the interleaving and every reading of the clock exactly, without waiting.

---

# §7 Compiler architecture

## 7.1 Shape

The compiler is a **library with no global state**. The CLI, the LSP server, the hot-reload engine, the build system and the test runner are thin clients of a single `Compiler_Session` API. The session is a pure function of its inputs (source snapshots and configuration), and all of its caches are content-addressed.

## 7.2 Incrementality: content-addressed queries with early cutoff

- **Units.** The unit of work is a top-level *declaration*, not a file.
- **Three hashes per declaration:**
  - *syntax hash*: of the token stream with trivia removed and spans stored relative to the declaration, so editing a comment or the line above changes nothing;
  - *interface hash*: of the generalized type scheme, effect row, parameter modes, linearity qualifiers and the layouts it exports;
  - *implementation hash*: of its Core IR.
- **Dependents depend on interface hashes only.** When a body changes and the interface hash doesn't, the change stops at that declaration (early cutoff).
- **Optimized code records what it inlined**, as the implementation hashes of the inlinees. Only those native bodies are invalidated, and only when they become hot again (§8.6).
- **Persistent store.** A content-addressed cache keyed by `(compiler build id, input hashes)`, memory-mapped and shared across branches, projects and machines. Checking out an older commit is a cache hit.
- **Durability levels** (rust-analyzer): the standard library and pinned packages are *durable* and are never revalidated during an edit session.
- **No-op rebuild.** The file watcher feeds dirty sets directly. A build with no changes does O(1) work and is independent of project size.

Prior art: Salsa and rust-analyzer, Build Systems à la Carte (early cutoff, verifying traces), Unison (content-addressed definitions), Roslyn (red-green trees).

## 7.3 Front end

- **Lexer.** Driven by a table, using SIMD to classify identifier, whitespace and string runs. It writes tokens into a struct-of-arrays (`kind: []u8, start: []u32`). Token lengths are recomputed on demand instead of being stored.
- **Parser.** Recursive descent with Pratt parsing for expressions. It produces a **flat post-order node array**, the Carbon toolchain's representation: no pointers, one `u32` per child-count or token reference, and a parse that runs as a single linear pass. Recovery is per declaration, so a syntax error affects only the declaration that contains it.
- **Resolution.** Interned symbols (`Symbol_Id :: distinct u32`). Scopes are walked over the flat tree with a reusable scratch stack.

## 7.4 Pipeline

```
Source ─► Tokens ─► Flat parse tree ─► Resolved + typed tree
                                            │
                                            ▼
                                     Core IR (ANF)
              explicit capabilities, decision trees, layouts,
              Perceus RC/reuse/borrow ops, frame-state points
                                            │
                                            ▼
                                     ZBC bytecode  ◄── canonical artifact: cached, shipped, verified
                                   ┌────────┼──────────────┐
                                   ▼        ▼              ▼
                           Interpreter  Copy-and-patch   SSA (built from ZBC + profile)
                           (generated)  baseline JIT     ─► optimizing JIT / AOT / Wasm
```

On the cold path and the edit path, no SSA is ever built. Effect lowering (§9) and Perceus (§10) run on Core because every tier needs their output.

## 7.5 Type inference engine

| Technique | Purpose |
|---|---|
| Types as `u32` handles in SoA stores (`kind`, `payload`, `level`, `parent`) | no per-type allocation, cache-dense |
| Union-find with path compression, *levels* for generalization (Rémy; Kiselyov's account of OCaml) | generalization without scanning the environment |
| Hash-consed type constructors | structural equality = `u32` equality, and cheap interface hashing |
| Rows as interned sorted label arrays plus a tail variable | row unification = linear merge |
| Bidirectional checking | uses annotations and expected parameter types (it also decides latent vs captured effects, §4.2) |
| SCC-ordered declaration inference | each problem is small and local |
| Deferred constraint worklist (methods, abilities) | resolves after more is known, never by search |
| Mode, linearity and layout inference as *attributes* solved in the same pass | no extra traversals |
| A **fast path with no provenance**. On error, the failing declaration is re-inferred in *explain mode*, which records reason chains and localizes the blame (SHErrLoc-style). | full-quality diagnostics without paying for them on success |

## 7.6 Allocation domains

| Arena | Lifetime |
|---|---|
| Source | source revision |
| Tokens + parse tree | declaration revision |
| Inference scratch | one SCC inference transaction, freed in bulk |
| Core / ZBC | compilation unit |
| Symbols, interned types | session (compacted when idle) |
| Persistent cache | mmap, until evicted |
| Machine code | code generation, reclaimed by epoch (§11.3) |

The lexer, parser and inference hot paths make no general-purpose heap allocations. The session releases its scratch arenas and trims retained memory when it is idle.

## 7.7 Parallelism in the compiler

SCCs form a DAG. Inference, lowering and code generation run on a work-stealing pool over that DAG, and interning tables are lock-free and sharded. Within one SCC, inference runs on a single thread, which is fast and deterministic. Output is deterministic whatever the thread count: hashes and IDs never depend on scheduling.

---

# §8 Execution engine

## 8.1 Value representation

| Type | Representation |
|---|---|
| `Int`, `Float`, fixed-width numerics, `Bool`, `Char` | unboxed, in registers |
| Records and tuples ≤ 32 bytes (**target** threshold, tuned per ABI) | inline and passed in registers; larger ones by borrowed pointer |
| Variants | tag plus payload inline. *Niche optimization*: `Option<Ref>` is a nullable pointer, and fieldless variants are a single byte. |
| `String` | 16 bytes: up to 15 bytes inline, or pointer, length and flags pointing into a refcounted UTF-8 buffer. Slices share the buffer. |
| `List<T>` | pointer to a refcounted header (`rc, len, cap`) plus unboxed contiguous elements |
| Closure | code ID plus an inline environment (refcounted object); blocks have no allocation |
| Service capability | refcounted record holding a vtable pointer and an environment |
| Heap object header | **one 64-bit word**: a 32-bit refcount (with a shared bit) and 32 bits of layout or tag. There is no type pointer, because types are static. |

## 8.2 Records: canonical layout and index passing

Code that knows a record's type loads fields at constant offsets. Row-polymorphic code (`getName : { name: a | r } -> a`) receives one hidden offset per accessed label (Ohori 1995), and the specializer turns these into constants wherever the caller is known. Most code is never polymorphic at run time.

## 8.3 Generics: specialization by layout class

Generic functions are compiled once per **layout class** of their type arguments (`word`, `f64`, `ptr`, `inline(size, align, has_refs)`), not once per type (as in GHC's levity polymorphism). The number of copies is bounded by the number of distinct layouts actually used. Where even that isn't wanted (cold code, or AOT built for size), generic code receives a *layout descriptor* holding size, alignment and the copy/drop routines, as Swift passes value witness tables. Hot, small generic functions are fully monomorphized by the optimizing tier.

## 8.4 Tiers

| Tier | What | Role |
|---|---|---|
| **T0: definitional evaluator** | evaluates Core directly; written for clarity, not speed | the oracle for differential testing (§15) |
| **T1p: portable interpreter** | plain Odin, switch dispatch | any platform, including ones without our native backends |
| **T1: generated interpreter** | x86-64 and ARM64 machine code **generated by our own backend** from the opcode semantics. VM state is pinned in registers and dispatch is tail-threaded through a table. | the default first execution of any code |
| **T2: copy-and-patch baseline** | per-opcode *stencils* generated from the *same* opcode semantics, stitched together with patched holes | near-zero compile cost, several times faster than T1 |
| **T3: optimizing** | SSA, e-graph rewriting, inlining, specialization, vectorization | hot code (JIT), and everything when compiled AOT |

**One source of truth.** Each opcode's semantics is written once, in an Odin-embedded opcode DSL. Our backend lowers it into the T1 handler, the T2 stencil and the T3 lowering rule, and a host-compiled version serves as T1p. The interpreter and the baseline JIT can't disagree because they come from the same definition. Prior art: V8's Ignition, which is generated by the TurboFan backend; LuaJIT's DynASM interpreter; Deegen; copy-and-patch compilation, which CPython's JIT also uses.

Odin offers no guaranteed tail calls or computed goto, so the C-style "write the interpreter loop and hope the compiler does well" approach falls short of the target. Generating the interpreter is the reliable route to LuaJIT-class dispatch quality.

## 8.5 Guaranteed specializations

These are **language guarantees**, not heuristics. Programs can rely on their performance:

1. A block argument passed to a known callee whose parameter is second-class is inlined together with the callee's loop structure, *if the callee is marked `#inline_blocks`*. The standard library's `for`, `while`, `loop`, `each`, `map`, `fold`, `escape` and `Scope.run` are all marked.
2. When a handler is statically known at a `handle` site and its operations are reached through inlined code, the operations become direct calls, or inline code when the clause is small.
3. `Loop.break`, `Loop.continue` and `escape` become jumps once (1) applies.
4. A `match` over the tags of a known type becomes a jump table or a branch tree, with no closure allocation.

## 8.6 Frame-state maps

At every *safepoint* (each call, each operation, each loop back-edge, each deoptimization guard), each tier records which values are live and where they are held, as `(stable local ID, type/layout, location)`. One format serves four consumers:

1. **Deoptimization** (Self, HotSpot): T3 code drops back to T1 when an assumption fails (§11.6).
2. **The debugger**: it can inspect optimized code with source-level locals.
3. **Continuation capture**: the runtime freezes exactly the live slots (§9.4).
4. **Hot-reload migration**: live locals in an old frame are matched to a new frame (§11.5).

## 8.7 ZBC bytecode

- **Registers are typed per function.** A function header declares its register file by class (`i64`, `f64`, `ref`, `inline(n)`, `cap`), and every register keeps one type for the whole function. Verification is therefore a single linear pass that checks operand classes, branch targets and table indices. It needs no dataflow analysis.
- **Encoding.** 32-bit instructions with an 8-bit opcode and A/B/C or A/Bx operand forms. An extension prefix widens operands. Superinstructions fuse common patterns (compare-and-branch, field-load-and-call, RC-decrement-and-free).
- **Type-specialized opcodes** throughout: `ADD_I64`, `ADD_I64_IMM`, `LOAD_FIELD_OFF`, `CALL_KNOWN`, `CALL_SLOT`, `CALL_CAP`, `PERFORM_TAIL`, `PERFORM_CTL`, `RESUME`, `RESUME_ONCE`, `DROP`, `DUP`, `REUSE_ALLOC`, `SAFEPOINT`.
- **Module layout.** Header, type and layout table, constant pool, function table (register files, code, frame-state maps, line tables, stable IDs), handler table, export table, content hashes. Everything is position-independent and uses relative offsets, so a module can be memory-mapped and executed with **no relocation pass and no parse step**.
- **In-place execution.** T1 interprets ZBC exactly as it is laid out in the mapped file, with no rewriting into an internal form (as in Titzer's in-place Wasm interpreter, OOPSLA 2022).

## 8.8 The optimizing tier

- The IR is SSA over a CFG with block arguments. It is *not* a sea of nodes: V8's 2025 retrospective on leaving the sea of nodes is the cautionary precedent.
- The mid-end rewrites over an acyclic e-graph (Cranelift's ægraphs), which handles GVN, LICM and algebraic simplification in one framework without phase-ordering problems.
- Inlining is driven by effect facts. Pure and service-only code can be freely reordered and its dead calls removed. Calls to known handlers are inlined.
- Escape analysis with scalar replacement, so non-escaping records and closures never touch the heap.
- RC optimization on the SSA form: pairs that cancel are fused or removed, and reuse is propagated across blocks.
- Bounds-check elimination, plus loop vectorization (SLP and loop-level) on unboxed lists and SIMD types.
- Register allocation is SSA-based with live-range splitting, in the style of regalloc2.
- Instruction selection uses rewrite rules whose correctness is checked offline by SMT (as Crocus does for Cranelift's ISLE).

## 8.9 Tiering policy: minimize total cost

A function is promoted from tier *k* to *k+1* only when

```
predicted_remaining_calls × (cost_k − cost_{k+1})  >  compile_cost_{k+1} + memory_cost_{k+1}
```

- The prediction uses exponentially decayed call and back-edge counters, which only T1 maintains.
- A function **edited recently** is penalized, because it is likely to be edited again. Live-coding sessions therefore stay in T1 and T2 and don't burn CPU on T3 compiles that will be thrown away.
- Each isolate has a JIT budget that caps compile CPU and code memory over a sliding window. No compilation is ever speculative or idle-time.
- Code that runs once, such as a button handler, stays in T1 for its whole life.

## 8.10 AOT and platform constraints

AOT runs T3 over the whole program, with MLton/Roc-style defunctionalization of lambda sets, specialization and dead-code elimination. It also *snapshots* the evaluated top-level values (§12.1). The output is a native executable, a static library for embedding, or an mmap-able `.zimg`. On platforms that forbid JIT (iOS, consoles), the shipped code is AOT, and code edited during development runs in T1.

**Wasm backend.** Generated from T3 SSA. Continuations use Wasm stack switching (WasmFX, OOPSLA 2023) where the engine supports it. Otherwise the backend falls back to a selective CPS transform, applied only to functions whose rows contain scoped-control or root-control effects.

---

# §9 Effect implementation

## 9.1 The strategy selector

Every operation site is compiled with the cheapest strategy its static information allows:

| What is known at the site | Strategy | Cost |
|---|---|---|
| The handler is known and inlinable (§8.5) | inline the clause | 0 |
| A service capability, handler unknown | `CALL_CAP slot, op` (indirect call through the vtable) | one indirect call |
| An operation returning `Never` (abortive) | the error-return protocol (§9.3) | one flag test per call frame on the way up |
| Scoped or root control, clause resumes *in tail position once* | run the clause on top of the stack, then return into the operation site | about one call |
| A control clause that stores `resume` or resumes later (async, generators) | freeze the continuation (§9.4) | O(live slots up to the prompt) |
| A control clause that resumes several times | freeze once, thaw for each resume | O(live slots) per resume |

Pure code is never touched by any of these.

## 9.2 Capability passing in the calling convention

- When a function has one or two capabilities, they are passed in registers.
- Beyond that, the caller passes one pointer to an immutable **capability frame** built at the `handle` site or the call site and reused across calls. When the callee's row is a prefix of the caller's, the caller's frame is passed as is.
- Capability-bundle variables (`e`) are a single pointer.
- Root-control capabilities never take parameter slots: they live at a fixed offset in the fiber header, which is held in a pinned register.

## 9.3 Abortive effects: the error-return protocol

`Fail` and other operations returning `Never` are the hottest kind of control effect, because they are how errors work. They are lowered like Swift's typed throws, and like Sutter's P0709 "deterministic exceptions":

- A function whose row has an abortive entry returns its result normally, plus a **status flag in a dedicated register**.
- The caller tests the flag after the call: one predictable branch. When it is set, the caller runs its compiled cleanup (RC drops and affine closes) and propagates.
- At the `handle` site, the flag dispatches to the clause.
- Once inlined, the whole thing collapses to jumps.

Compared with table-driven unwinding, there are no unwind tables to search when an error is raised, no personality routines, and a throw costs nanoseconds rather than microseconds. Functions without abortive effects in their row pay nothing at all.

## 9.4 Copy-out continuations

All fibers *run* on the worker's single contiguous native stack. There are no segmented-stack checks in function prologues and no per-fiber stack reservations.

**Capture (freeze).** When a control clause needs the continuation and doesn't just tail-resume it, the runtime walks the frames from the operation site up to the prompt. Using the frame-state maps (§8.6), it copies **only the live slots** of each frame into one immutable, refcounted heap object, the *frozen continuation*. Interior pointers into the stack, such as block environments, are recorded by the maps and rewritten as relative offsets (Go has relocated stack pointers this way since 1.3).

**Resume (thaw).** The runtime rebuilds frames on the stack from the frozen object. It thaws **lazily**: only the top frame is rebuilt, and a *return barrier* thaws the next frame when that one returns (Java Loom's design). A fiber that suspends again before returning through deep frames pays only for the frames it actually touched.

**One-shot versus multi-shot.** When the frozen continuation is uniquely owned (RC = 1, the case for all async and generator resumption), thawing *moves* the slots and frees the object. When it is shared, as with multi-shot resumption, thawing *copies* the slots and leaves the frozen object untouched. Both cases are the same code path, with Perceus deciding which one applies at run time. The §5.5 linearity check makes copying safe.

**Why this instead of segmented stacks (OCaml 5) or per-fiber stacks.** A suspended fiber costs only its live data: no stack reservation and no dead slots. Running code gets a contiguous stack and ordinary native call and return. Multi-shot needs no second mechanism. What it costs is copying on suspend and resume, proportional to the live slots in the frames that were touched. §17 gives the measurement that would trigger the fallback.

**Suspended fiber footprint (target).** A header of at most 64 B (status, scope link, generation, frozen continuation, waker, result) plus the frozen frames, each with a 16 B header and its live slots. A fiber suspended one frame deep with four live words takes **at most 128 B**.

**Stack depth.** Fibers share the worker's native stack, whose size is configurable (8 MB by default). Exceeding it is a defect raised at a prologue guard page, never memory corruption. A frozen fiber uses no native stack at all.

**Native frames.** A native (Odin or C) frame can't be frozen. Native-binding descriptors declare whether an operation *may suspend*, and the type checker rejects any path on which a suspending effect would cross a native frame not declared suspendable. Pinning, which Loom handles at run time, is ruled out at compile time here.

## 9.5 Handler specialization

When a handler is known (for example `handle calculate() with TestDatabase end`), the optimizer specializes the whole call chain under it. `Database.find(42)` can then fold down to `{ id: 42, name: "Alice" }`. This is the static-DI advantage: the abstraction disappears completely (staging; Schuster et al., GPCE 2019). Whole-program AOT goes further: when an image contains exactly one handler for an effect, every operation on that effect is devirtualized.

---

# §10 Memory

## 10.1 Principles

- There is no tracing GC, no GC thread and no pauses. Memory is reclaimed promptly and deterministically.
- RC operations are *inserted precisely* by the compiler (Perceus): every owned value is consumed exactly once, and values are dropped as soon as they are dead, not at the end of their scope. The exception is affine resources, which follow §6.5.
- **Borrow inference** (Lean 4's *Counting Immutable Beans*): parameters that are only read are passed borrowed, with no increment or decrement.
- **Reuse analysis** (Perceus, plus Koka's frame-limited reuse): a dropped cell of matching size is reused for the next allocation in the same function. Functional updates of uniquely owned values then become in-place writes.
- **FBIP** (Koka's FP²): functions can be checked to be *fully in place*. The `#fip` attribute is optional and asks the compiler to *prove* zero allocation.

## 10.2 Mutable value semantics plus uniqueness

`user.name = "Bob"` and `xs[i] = v` (§2.3) compile to the following: *if unique then store in place, otherwise copy and then store*. The uniqueness test is a single load-and-compare of the RC word, and it is often discharged statically. `List.push` amortizes to O(1). Persistent structures are library types for code that genuinely needs sharing, such as undo history and snapshots: `Vector<T>` (a 32-way trie with a tail, register 155) and the sorted `Map` (register 43, in a HAMT's place).

## 10.3 Allocator

A size-class allocator with thread-local heaps and **free-list sharding**, following mimalloc's design and written in Odin. Objects freed by another thread go to a separate per-page list, so frees never take a lock. Pages are given back to the OS (`madvise`/`VirtualFree`) once they have been idle past a configurable threshold. Every isolate keeps an exact allocation count for its budget (§12.4).

## 10.4 Cycles: type-directed cycle collection

Immutable data built bottom-up can't form cycles. Cycles need mutation (`Ref`) or recursive closures over mutable state. The compiler knows which types can participate:

> A type is **cycle-capable** when it can (transitively) contain a `Ref` whose contents can (transitively) reach a value of that type, or a closure whose environment is cycle-capable.

- Values of types that can't form cycles are never collection candidates. They never cost a bit, a buffer entry or a scan.
- When a cycle-capable object is decremented without reaching zero, it is buffered as a *candidate root*. A synchronous trial-deletion pass (Bacon & Rajan, ECOOP 2001) runs when the buffer passes a threshold, or at an idle point, scanning only the subgraph reachable from the candidates.
- UI and other component-scoped state lives in **scope arenas**: the signals, effects and closures of a component instance are freed in bulk when it unmounts, the same ownership tree that Solid uses. Cycles inside a component never reach the collector.

## 10.5 Idle behaviour

There are no background threads and no periodic work. RC is prompt, cycle collection runs only when candidates exist, and an idle VM reaches a fixed point: zero instructions retired and a shrinking resident set.

---

# §11 Hot reload

## 11.1 Requirements

- Reload one function in under a millisecond (**target**) while preserving all state.
- Coherence: no execution ever observes a mixture of incompatible versions.
- A failed compile leaves the running program untouched.
- No accumulation: old code is reclaimed.
- Migration is never destructive or ambiguous without the user knowing.

## 11.2 Identity

| Entity | Identity | Version |
|---|---|---|
| Declaration | **slot**: interned module path plus name, e.g. `shop.orders.place` | content hash (§7.2) |
| Call site, state-cell site, operation site | **stable site ID**: an anchored path from the enclosing declaration (the `let` a value is assigned to, the call and argument position, field, arm, clause; never a statement's position), so inserting a line above a `UiCells.cell` doesn't change that cell's identity (register 138, 146) | — |
| UI state cell | (component slot, path of site IDs from the component root, optional `key:`) | type hash |

Repeated cells at one site within a render (a loop's body) are told apart by their order there, as React tells apart unkeyed children. Explicit keys (`UiCells.cellAt(0, "counter")`) settle the cases a path can't: a cell that moves to another `let`, or loop items that are reordered.

## 11.3 Generations: coherent snapshots

- A **generation** is an immutable snapshot of the slot table: an array of code pointers indexed by slot.
- A reload transaction builds the next generation off to the side (parse, infer, compile, verify). It then validates that every caller whose assumptions changed was recompiled *into the same generation*, and publishes the generation with a single atomic pointer store.
- **Each fiber observes exactly one generation.** Code reaches the slot table through a per-fiber pinned register. A fiber moves to a newer generation only at a **generation boundary**: when a new event enters from the host, when a new fiber is spawned, or at an explicit upgrade (§11.5). Old frames keep calling code from their own generation, which is consistent by construction. *A half-reloaded application is unobservable by design.*
- **Fast path for single-declaration body edits.** When an edit changes only one declaration's implementation hash and not its interface hash, the new generation differs from the current one in exactly one slot. Running fibers are then moved to it *immediately*, without waiting for a boundary (the Erlang model of a "new version of one function"). This is coherent because the only difference is one function with an identical interface. Generations stay immutable, and the new one shares every other page of the slot table.
- **Reclamation.** Epoch-based. A generation's code is freed when no fiber pins it and no closure or continuation references its code. In development, closures hold *slot IDs*, not code pointers (§11.4).

## 11.4 State preservation and migration

- UI state cells, handler instances, fibers and `Ref`s are all values held by the runtime. Code holds no state. There is no global mutable state (§12.1), so nothing is lost when code changes.
- **Closures** created in generation *g* hold a slot ID and an *environment layout hash*. When they are invoked after a reload: if the new code's environment layout matches, they run the new code. If it doesn't, they keep running *g*'s code (draining) and are reported in the reload panel.
- **When a state type changes**, the runtime compares the old declaration with the new one *and the live values*. It runs a full collection first, so every object it counts is reachable, and the census is exact. A record value belongs to a named record type by its exact field set (records are structural). A variant value carries its constructor's identity, which is stable across generations while the constructor's type, arity and field types are unchanged.

| Change | Behaviour |
|---|---|
| Field added with a default | automatic: every live value gets the *new* code's default |
| Field added with an `Option` type | automatic (`None`) |
| Variant constructor added | automatic |
| Field removed | **destructive**: refused while live values hold the field; otherwise a `Reload.migrate` |
| Field retyped or renamed | **ambiguous**: refused while live values are affected; otherwise a `Reload.migrate` |
| Variant constructor removed or changed | automatic *if no live value uses it* (the census is precise); otherwise a `Reload.migrate(T.Ctor)`, or refused |
| Two changed record types with the same old fields | refused: their live values can't be told apart |
| Any change with no live values of the type | automatic: there is nothing to migrate |

```
Reload.migrate(Settings) do |old|
    { theme: old.theme, fontSize: old.size, animations: true }
end
```

`old` gets a structural type inferred from what the block reads, so the new code never needs the old declaration. Before anything is published, the runtime checks that the old values have every field the block reads, with the same types.

A variant's migration names the old constructor, and its block takes that constructor's fields:

```
Reload.migrate(Shape.Square) do |side|
    Rect(side, side)
end
```

The parameter types are inferred from the block (or annotated, `|r: Float|`) and checked against the live values' field types before publishing; a parameter the block never constrains accepts any type. Only a constructor that was removed or changed is migrated, so a block left in the source after its reload never runs again.

**Coherence decides when a migration may run.** An automatic migration only *adds* fields. Code of the running version ignores fields it does not know, so it runs in place at once: live records are rebuilt where they are, and a record that still-draining old code builds later is migrated lazily the first time new code reads it. An explicit migration rewrites values that old code may still read in their old shape, so it runs only when no code of the running version is active: no user frame on a stack, in a suspended fiber or in a continuation, and no block created by old code still alive. Between the events of an embedding host (UI state in runtime cells), that is the normal state. A long-running loop on the old version blocks the migration, and the reload is refused with the reason.

Refusal is all or nothing (Z0960): nothing is published, the running version continues, and every reason is reported. Destructive and ambiguous migrations therefore never happen silently.

## 11.5 Reloading running and suspended fibers

The policies are **Preserve**, **Drain** (the default), **Restart** and **Upgrade**.

**Upgrade** reuses frame-state maps. A suspended fiber's frozen continuation is a list of frames, each with a code version, an operation site ID and its live locals. A frame can be migrated when:

1. the new version has an operation site with the same *stable site ID*;
2. the live locals that the new version needs at that site are a subset, by stable local ID and type, of the old version's live locals, with the rest filled from defaults; and
3. the handler context, meaning the capability types, is unchanged.

The runtime then *materializes* a new frame at the new resume point, as deoptimization does. This is the DSU approach (Kitsune, Ginseng) made automatic by the metadata we already keep. A semantic equivalence the types can't prove is never assumed: Upgrade is a policy the developer or host turns on (`--upgrade`, `zl_set_upgrade`), the reload reports how many frames moved and how many drain, and the default stays Drain.

As built (register 151), a site's stable ID is its callee and its ordinal among the function's calls to that callee, a frame moves only where nothing but named locals is live (the state of a specialized loop is named), and "filled from defaults" is not used: a local the new code needs at the site must exist in the old frame with the same type.

## 11.6 Optimized code under reload

- **Development builds**: T1 and T2 call through slots (one load plus an indirect call). T3 may inline across slots under *generation dependencies*, which are recorded per optimized body.
- On publication, dependent T3 bodies are invalidated. Frames that are still running them deoptimize lazily at their next safepoint (Hölzle, Chambers & Ungar, PLDI 1992), and new calls go to T1 or T2 until the code is hot again.
- **Production AOT**: direct calls with no slots. Production hot reload is optional and uses the same generation dependencies with patchable call sites.

## 11.7 Reload transaction (end to end)

1. The file watcher marks dirty declarations.
2. Incremental parse, then inference for the affected SCCs only.
3. Interface-hash comparison gives the set of dependents to recompile.
4. Core, ZBC and verification for the changed set.
5. Validation of ABIs and modes, the state-type diff, and the migration plan.
6. Atomic publication of the generation.
7. Invalidation of affected UI computations (fine-grained reactive dependencies) and of dependent T3 bodies.
8. Epoch reclamation of unreachable generations.

If anything fails in steps 2–5, the transaction is discarded. The running program never sees a broken generation, and diagnostics appear in the IDE.

---

# §12 Modules, embedding, security

## 12.1 Modules

```
geometry = import("lib/geometry")
json = import("std/json")

fn describe(shape) json.encode({ area: geometry.area(shape) }) end

export({ describe })
```

- `import` and `export` are compiler-recognized functions, not keywords.
- **The prelude's `_names` are private.** A prelude declaration whose name starts with `_` is visible only inside the prelude, so helpers that expose a representation (`_raw` on `Bytes`) can't be used to forge values.
- **The program's names shadow the prelude's.** A top-level function or value with the same name as a prelude one hides it in the program's code; the prelude's own code keeps using its own. Adding a function to the prelude therefore never breaks an existing program (Rust's and Haskell's preludes behave this way), and the prelude's private helpers can't collide with anything.
- **Top-level bindings must be pure.** Their effect row must be empty, so module loading can't perform effects. The rule is enforced by types.
- **Build-time evaluation.** Pure top-level values are evaluated at compile time with a fuel limit, and their heap is serialized into the image (Smalltalk images, V8 and Dart snapshots). Startup is an mmap.
- **No global mutable state.** A top-level binding must have an Immutable-kind type (§6.4), so a top-level `Ref` is a kind error. This needs no extra effect, so it adds nothing to anyone's signatures. Long-lived state lives in handlers (`State` services) that `main` or the host installs. This single rule makes hot reload, capability security and determinism all simpler.
- **Packages** are content-addressed. Resolution is deterministic, and builds are reproducible bit for bit. A dependency cycle is reported with the full cycle path. The manifest, lockfile, import paths, type namespaces and single-file builds are specified in §20.6.

## 12.2 Native bindings

Native operations are registered as **handlers**. Each one comes with a descriptor that the compiler trusts and the verifier checks:

Shown schematically below. Descriptors are produced on the host side by the Odin, C, Rust or Zig binding generators. They are not Zlang source.

```
binding File
    open(path: String) -> File.Handle ! { Fail<IoError[...]> }
        suspends: yes
        affine: File.Handle (close = file_close)
        thread: movable
        reload: stable
```

A descriptor declares argument and return types, effects, ownership transfer (owned, borrowed or moved), whether the operation may suspend, which handles are affine, thread affinity and reload stability. Native code can't introduce effects that aren't declared.

**Zero-copy buffers.** `Bytes` and `Slice<T>` can be passed as **second-class borrowed** values: valid for the duration of the call and statically unable to escape. Graphics primitives (ZGX) can therefore exchange vertex and pixel buffers with no copying and no lifetime bugs. Batched native calls and unboxed numeric arguments are part of the ABI.

## 12.3 Embedding ABI (C-compatible)

```
zvm_create(const ZvmConfig*)            -> Zvm*     // allocator callbacks, limits, worker count (default 1)
zvm_load_image(Zvm*, bytes, len)        -> ZModule*  // mmap-friendly; verification is a linear pass
zvm_register_handler(Zvm*, descriptor, fns, ctx)
zvm_spawn(Zvm*, ZModule*, entry, args)  -> ZFiber*
zvm_run(Zvm*, budget_ns)                -> ZvmStatus // { IDLE, RUNNABLE, BUDGET_EXHAUSTED }
zvm_wait_handle(Zvm*)                   -> OsHandle  // one epoll/kqueue fd or IOCP handle
zvm_next_deadline(Zvm*)                 -> u64       // the earliest timer, or none
zvm_reload(Zvm*, ZPatch*)               -> ZReloadResult
```

**The host drives the VM.** The VM never blocks and starts no threads unless `workers > 1`. A host such as Zeron's renderer folds `zvm_wait_handle` and `zvm_next_deadline` into its own damage-driven loop. Nothing wakes up periodically, ever.

Bindings for Odin, C, Rust and Zig are thin wrappers over this ABI. Values of every type cross it as `ZVal`, hosts retain script callbacks as `ZRef`, and shared host objects are reference-counted handles with a release callback (§20.4).

## 12.4 Security

**Object capabilities by construction.** Code can only perform an effect if it was *given* the capability: lexical capability passing (§4.2), no ambient authority, no global mutable state, unforgeable handler values and verified bytecode. A plugin can't fabricate a filesystem capability. Its inferred signature (`ReviewPanel : () -> Unit ! { Git, Agent, Ui }`) *is* its exact authority, and the host decides which handlers to supply. This is the E-language / Mark Miller model, delivered by the type system and the verifier.

Isolation tiers:

| Trust | Mechanism |
|---|---|
| Trusted code | same isolate |
| Untrusted plugin | **separate isolate**: its own heap, its own budgets, communication only by copied or transferred immutable values. The bytecode is verified, plugins get no FFI, and fuel is metered on back-edges and calls. Memory is capped through allocator accounting, execution can be interrupted at safepoints, and cancellation guarantees cleanup. |
| Hostile code with access to secrets | **separate process**: in-process isolation can't fully stop speculative side channels (the conclusion browsers reached with site isolation) |

---

# §13 Designed for agents

Most Zlang will be written by AI agents, and most of the rest will be reviewed by them. That makes agents primary users: language and toolchain decisions are judged by how quickly an agent reaches *correct, idiomatic* code with no human help. Three pillars carry this.

1. **One obvious way.** Every construct has exactly one idiomatic form, so an agent's first guess is likely to be the right one.
2. **The compiler teaches.** Every failure comes back as structured data that contains the fix.
3. **Semantics are legible to machines.** Inferred signatures state exactly what code can do, and execution is deterministic. An agent can understand a module, and a reviewer can check a change, without reading every line.

Items marked **(bootstrap)** are implemented in the current `zl`. Items marked **(planned)** are design commitments.

## 13.1 One obvious way

The language decisions elsewhere in this spec already serve this pillar: 13 keywords, no shadowing, unused variables as errors, no implicit conversions, capitalization that is meaningful to the lexer, one lambda form per situation (§2.4), loops as library functions instead of keyword variants, and errors as effects instead of three competing mechanisms. On top of that:

- **The canonical style guide is part of the toolchain.** `zl idioms` prints it **(bootstrap)**. It is versioned with the compiler, so it can't drift from the language the way web docs do.
- **A canonical formatter with zero options** (`zl fmt`) **(bootstrap)**. Model output comes in many styles, and the formatter collapses them into one. It owns indentation and the spacing within a line (one space around binary operators and `=`, after `,` and `:`, inside record braces; none inside parentheses, brackets and effect rows, around `.` and `..`, before a call's `(` or a type's `<…>`), keeping comments and string contents exactly; `>=` straight after type arguments is read and written as `> =`.
- **Idiom lints with machine fixes (bootstrap).** A machine fix never changes what the program does, and is applied whole or not at all (one that overlaps another waits for the next pass): a rewrite that moves an expression (`.unwrapOr(d)` evaluates `d` first) applies only when the expression has no effects and no cost, and spliced text keeps its parentheses (`tests/fix/lints.zl` runs a program before and after `zl fix` and compares). For example, `xs.fold(0, (a, b) => a + b)` → `xs.sum()`, `match o with Some(x) then x None then d end` → `o.unwrapOr(d)`, and `if c then true else false end` → `c`. The lint set grows from a corpus of real agent output (§17).

## 13.2 The diagnostics contract (bootstrap)

`zl check --json` returns diagnostics in a fixed structure that agents can rely on:

```json
{"code":"Z0307","severity":"error","message":"`match` is not exhaustive: `Tri(_, _, _)` is not covered",
 "file":"shapes.zl","span":{"start":{"offset":312,"line":18,"col":11},"end":{...}},
 "help":"add an arm for `Tri(_, _, _)`, or a final `_ then ...` arm",
 "notes":[...], "fixes":[{"title":"add an arm","applicability":"review",
 "edits":[{"span":{...},"replace":"    Tri(_, _, _) then ?\n    "}]}],
 "explain":"zl explain Z0307"}
```

- **Codes are stable forever and never reused.** `zl explain CODE` gives the explanation with an idiomatic example, and `zl codes --json` lists the whole catalog.
- **Message, help and fix are separate fields.** The message states the problem, the help states the fix, and fixes are exact byte-span edits marked `machine` (safe to apply blindly) or `review`.
- **One root cause, one diagnostic.** Error types absorb further mismatches, and parsing recovers per declaration, so a single mistake never produces a cascade an agent would have to untangle.
- **Messages use the program's own names.** Declared record types print as `User`, not as a field list. Effects print with their arguments (`Fail<UserError>`).
- **Fixes produce code with holes.** An incomplete handler gets stubs for the missing operations. A non-exhaustive match gets the missing arm. Either way, the bodies are `?` holes the next `zl check` reports on.
- **Ordering is deterministic** (by file, then position), so diffs of diagnostic output are meaningful.

## 13.3 Recovering foreign idioms (bootstrap)

What a model expects comes from Python, JavaScript, TypeScript, Rust, Go, Lua, Ruby, Java and C. The lexer and parser recognize those languages' constructs and answer each one with the Zlang form, instead of a generic syntax error:

| Written | Diagnosis and fix |
|---|---|
| `let`/`var`/`const`/`local x = 1` | Z0111: remove the keyword (machine fix) |
| `function`/`def`/`func` | Z0111: `fn` (machine fix) |
| `return x` | Z0111: the last expression is the value; `escape` for early exit |
| `&&`, `\|\|`, `!x`, `===`, `x += 1`, `x++`, `;`, `//` | Z0103/Z0105/Z0104: the exact replacement |
| `while x {` | Z0111: `while(=> x) do … end` |
| `for x in xs { … }` / `do … end` / `:`, `for i in range(a, b)` | Z0111: `xs.each do \|x\| … end`, `for(a..b) do \|i\| … end` (machine fix, `}` becomes `end`) |
| `for (i = 0; i < n; i++) { … }` | Z0110: `for(0..n) do \|i\| … end` (machine fix; the header's `;` are not reported again) |
| `switch (x) { case A: … break; case B, C: … default: … }` | Z0111: `match x with A then … B \| C then … _ then … end` (machine fix; empty cases fall through into an or-pattern, `break` lines go, a missing `default` becomes `_ then ()` unless every case is a constructor) |
| `\| Pattern then` (OCaml, F#) | Z0110: remove the `\|` (machine fix) |
| `enum Cell { Empty, X, O }` (TypeScript, Rust, Java; Swift's `case`) | Z0111: `type Cell` with one constructor per line, payload types kept (`f64` → `Float`) (machine fix; parsed as the type) |
| `fn f(): T {` … `}` | Z0110/Z0112: `fn f() -> T` … `end` (machine fix) |
| `if c {` … `} else if d {` … `} else {` … `}` | Z0110: `if c then … else if d then … else … end` (machine fix; the chain shares one `end`) |
| `return x` inside a loop's block (an early exit) | Z0111: the body becomes `escape do \|done\| … done(x) … end` (machine fix; parsed as that) |
| Go: `package main`, `type T struct { Name string }` (and Rust/C `struct T { … }`), `func f(a int) int {`, `x := e`, `T{Name: v}`, `for _, x := range xs {`, `xs[a:b]`, `append(xs, x)`, `strings.Split(s, ",")`, `strconv.Atoi(s)`, `fmt.Printf("%d\\n", n)`, `p.Name` | Z0111/Z0110/Z0201/Z0208: the line goes; a record `type` with lowercase fields; `fn f(a: Int) -> Int`; `x = e`; `T({ name: v })`; `xs.each do \|x\|`; `xs.slice(a, b)` (`drop`, `take`); `xs.push(x)`; `s.split(",")`; `s.toInt()`; `print("{n}")`; `p.name` (machine fixes). Go's `(T, error)` results and `v, err := f()` are explained, not rewritten: Zlang raises typed errors with `fail`, and which type is the author's decision |
| Python's blocks: `def f(x):`, `if c:` / `elif` / `else:`, `for x in xs:`, `while c:` with indented bodies; `# comment` | Z0110/Z0111/Z0104: `fn f(x) … end`, `if c then … else if … else … end`, `xs.each do \|x\| … end`, `while(=> c) do … end`, `--` (machine fixes; the parser reads the block by its indentation, and a draft that already wrote `end` keeps it). A `return` in tail position just loses the keyword |
| Python's files: `with open(p) as f:` / `open(p, "w")`, `f.read()`, `f.readlines()`, `f.write(text)`; `int(x)`, `float(x)` | Z0111/Z0201/Z0303: `f = File.open(p)` with `f.close()` where the body ends (Python's close, so a later read sees the writes), `File.create`/`File.append`, `readAll(f)`, `readAll(f).lines()`, `writeText(f, text)`; `x.toInt()` for a `Float` (truncating, as `int` does) and `n.toFloat()` for an `Int` (machine fixes); text to a number stays `s.toInt().unwrap()` for review |
| Python's counting and records: `Counter()`, `defaultdict(int)`, `dict()`, `m[k] += x`, `sorted(m)`, `sorted(xs, key=f, reverse=True)`, `{"name": "Ada", "age": 36}`, `d["name"]`, `csv.DictReader(f)`, `'text'` | `[:]`; on a map `m = m.update(k, n => n + x, x)` (a missing key counts from zero) and on a list `xs[i] = xs[i] + x`, chosen by the target's type; `m.keys()` (already in order); `xs.sortByDescending(f)` (stable, like Python's); a dict whose values differ in kind is a record `{ name: "Ada", age: 36 }` and its reads `d.name`; `Csv.records(readAll(f))`; `"text"` (machine fixes) |
| TypeScript: `` `${x}` ``, `interface T { a: number; }`, `T[]`, `string`/`number`/`boolean`, `continue;`, `JSON.stringify(v)`, `const v: T = JSON.parse(s)`, `if (x !== undefined) { x.f }`, `export` | Z0102/Z0111/Z0130/Z0131: `"{x}"`, `type T a: Float end`, `List<T>`, `String`/`Float`/`Bool`, `continue()`, `Json.encode(v)`, `Json.decode(s)`, `match x with Some(x) then … None then () end`, removed (machine fixes) |
| Python's narrowing and generators: `x is None`, `x is not None`, `(f(x) for x in xs if c)`, `next((x for x in xs if c), None)`, `if user is not None: user["name"]` | Z0103/Z0111/Z0201/Z0131: `==`/`!=`, the list it yields (`xs.filter(…).map(…)`), `xs.find(x => c)`, the refining `match user with Some(user) then user.name … end` (machine fixes) |
| Go's concurrency: `import (…)`, `chan T`/`<-chan T`/`*T`/`[]T`/`map[K]V`, `make(chan T, n)`, `make(chan T)`, `ch <- v`, `<-ch`, `close(ch)`, `go f(x)`, `go func() {…}()`, `for i := 0; i < n; i++ {`, `var wg sync.WaitGroup` … `wg.Wait()`, `select` with `time.After`, `time.Sleep(10 * time.Millisecond)`, `fmt.Println(a, b)` | removed; `Channel<T>`, `T`, `List<T>`, `Map<K, V>`; `Channel.bounded(n)`, `Channel.bounded(0)` (a rendezvous, as unbuffered); `ch.send(v)`, `ch.receive()`, `ch.close()`; `Async.spawn(=> f(x))`, `Async.spawn do … end`; `for(0..n) do \|i\|` with its body parsed; `Async.scope do` … `end` placed where the wait was (Add/Done and the `wg` parameter and arguments go); `match Async.timeout(d, => ch.receive()) with Some(v) … None … end`; `Async.sleep(Duration.ms(10))`; `print("{a} {b}")` (machine fixes) |
| Python classes: `class Point:` with `__init__` storing its parameters, methods, `__str__`, `"Point"` annotations, `def f() -> T:`, `math.pi`, `x ** 2` | Z0132: `type Point  Point(x: Float, y: Float)  end` (calls `Point(0, 0)` unchanged), `fn Point.m(self, …)`, `fn Point.show(self)`, `Point`, `Float.pi`, `x.pow(2)` (machine fixes); an `__init__` that computes fields gets `fn Point.new(…)`; a method that assigns `self.f` is Z0133 (return the new value), and inheritance or class attributes are reported without a fix |
| JavaScript: `x => { …; return y; }`, `xs.forEach((x, i) => …)`, `list.reduce(f, 0)`, `some`/`every`, `toFixed(2)`, `const [a, b] = xs`, `const { name } = item`, `[...xs, y]`, `const counts = {}` then `counts[k] = …`, `main();` | Z0112/Z0301/Z0208/Z0118/Z0110/Z0129/Z0115: a call's last argument becomes its `do \|x\| … end` block (elsewhere `fn(x) … end`), the final `return` dropped; `xs.indexed().each do \|(i, x)\|`; `list.fold(0, f)` (arguments in Zlang's order, also on an unannotated parameter); `any`/`all`; `format(".2")`; `a = xs[0]`…; `name = item.name`; `xs ++ [y]`; `[:]`; removed (machine fixes) |
| Rust: `use std::…;`, `#[derive(…)]`, `impl T { fn m(&self) }`, `pub fn`, `Level::High`, `&str`/`&[T]`, `println!("{}: {:.1}", a, b)`, `format!`, `vec![…]`, `assert_eq!`, `matches!(x, P)`, `\|r\| r.value`, `s.parse::<f64>()`, `x as f64`, `.iter()`/`.collect()`/`.clone()`/`.to_string()`, `.count()`, `x = e?`, `m.entry(k).or_insert_with(Vec::new).push(v)`, `*m.entry(k).or_insert(0) += 1`, `Reading { sensor, value }` | removed; removed (derived anyway); `fn T.m(self)` (`&mut self` is Z0133); removed; `Level.High`; `String`/`List<T>`; `print("{a}: {b:.1}")`; the string; `[…]`; `assertEq`; `x == P` or a `match`; `r => r.value`; `s.toFloat()`; `x.toFloat()`/`x.toInt()` by type; removed (eager lists, immutable values); `.len()`; `match e with Some(x) then … None then None end` in an `Option` function, `e.orFail()` for a `Result`; `m = m.update(k, vs => vs.push(v), [v])`, `m = m.update(k, c => c + 1, 1)`; `Reading({ sensor, value })` (machine fixes) |
| Java and C#: `import java.util.*;`, `public class Main { static … }`, `public static void main(String[] args)`, `static int f(String s) {`, `int count = 0;`, `List<String> xs = new ArrayList<>();`, `new HashMap<>()`, `for (char c : s.toCharArray())`, `xs.add(x)`, `m.put(k, v)`, `Collections.sort(xs)`, `System.out.println(a + ": " + b)`, `String.format("%s (%d)", a, n)`, `s.indexOf(c) >= 0`, `xs.stream().max(Comparator.comparing(String::length)).orElse("")` | removed; the methods as top-level functions; `fn main()`; `fn f(s: String) -> Int`; `count: Int = 0`; `xs: List<String> = []`; `[:]`; `s.chars().each do \|c\|`; `xs = xs.push(x)`; `m = m.set(k, v)`; `xs = xs.sort()`; `print("{a}: {b}")`; `"{a} ({n})"`; `s.contains(c)`; `xs.maxBy(x => x.len()).unwrapOr("")` (machine fixes) |
| Tests: `def test_x():`, `assert a == b`, `assertEqual`, Jest's `describe`/`it(…, () => { … })`/`expect(x).toBe(y)`/`.not.toBe`/`.toBeTruthy()`/`.toThrow()` | `test("x") do … end`, `assertEq(a, b)`, `assertNe`, `assert`, `assertFails(=> …)`; a `describe` group's name prefixes its tests' (machine fixes) |
| `try { … } catch (e) { … } finally { … }` | Z0111: `handle … with fn Fail.raise(e) … end end`, inside `ensure(=> cleanup) do … end` for a one-statement `finally` (machine fix; a typed catch keeps its type, `fn Fail.raise(e: ParseError)`, and a catch-all type such as `Exception` is dropped; a multi-catch is for review) |
| `throw x` | Z0111: `fail(x)` |
| `async`/`await` (anywhere), `null`/`nil`, `class`/`struct` | Z0111: transparent suspension (machine fix removes `await`), `None`, `type` + `fn Type.method` |
| `lambda x, y: e`, `c ? a : b`, `f"…{x}"` | Z0111/Z0110: `(x, y) => e`, `if c then a else b end`, `"…{x}"` (machine fixes) |
| `elif`/`elseif` (also on one line), `'text'`, `{ … }` blocks | Z0111/Z0102/Z0112 with fixes |
| `console.log`, `len(xs)`, `sorted(xs)`, `str(x)` | Z0201: `print`, `xs.len()`, `xs.sort()`, `show(x)` (machine fixes) |
| `xs.length`, `.size()`, `.forEach`, `.append`, `.toUpperCase`, `m.toList()`, `m.containsKey(k)` … | Z0208: `xs.len()`, `.each`, `.push`, `.upper`, `m.entries()`, `m.has(k)` (machine fixes from one table of foreign method names, each mapped to the first candidate the receiver's type has) |
| `Fs.readText(p)`, `Map.empty()`, `readFile(p)` … | Z0203/Z0201: `Fs.read(p)`, `Map.new()`, `Fs.read(p)` (machine fixes from a table of other languages' names for a type's functions; the nearest spelling otherwise, for review) |
| `s.split()`, `xs.sortBy((a, b) => …)`, `t._0` | Z0303/Z0301/Z0609: `s.words()`, `xs.sortWith(…)`, `t.0` (machine fixes) |
| `if c then return v end` followed by more of a function's body (a guard clause) | Z0111: `if c then v else <rest> end`, and for `if x == None` / `x.isNone()`, `match x with None then v Some(x) then <rest> end`, which narrows `x` by refinement (§2.3) (machine fix; the parser reads the guard that way, so the rest is checked) |
| `for (const x of xs) {`, `for (T x : xs) {`, `for (k, v) in m {`, `for k, v in m:` | Z0111: `xs.each do \|x\| … end`, `m.each do \|k, v\| … end` (machine fixes) |
| `parseInt(s)`, `{x:.2f}`, `{n:5d}`, `m.text()` on a field, `re.match(s)` | Z0201/Z0127/Z0301/Z0208: `s.toInt().unwrap()` (for review: `toInt` is an `Option`), `{x:.2}`, `{n:5}`, `m.text`, `re.find(s)` |
| `"a" + "b"` | Z0305: `++` (machine fix) |

Recovery continues after each diagnosis, so one pass reports every foreign construct in a file. Where the construct has a Zlang equivalent, the parser *parses it as that equivalent*: `for x in xs { … }` becomes the `xs.each` call with `x` bound, so the body is checked and nothing cascades from the foreign header. (The C-style `for` is the exception: its body is skipped, so it is checked only once the fix is applied.) The contract is that `zl fix` on such a draft yields a program that runs; `tests/fix/idioms.zl` holds that for every row with a machine fix (the fixed file must match a golden and print a golden output). **(Planned)** The table becomes data-driven: the most common unrecognized parse failures in agent transcripts are reviewed and added.

## 13.4 Typed holes: asking the compiler (bootstrap)

`?` or `?name` can stand anywhere an expression can (prior art: Agda, Idris, GHC typed holes, and Hazel's live holes). The program still type-checks, and it still runs until execution reaches a hole, which is defect Z0906. For each hole the compiler reports the expected type, the effects available at that point, the values in scope that fit, and the functions whose result fits:

```
hole[Z0501]: hole `?summary` has type `String`
  note: effects available here: Console
  note: values in scope that fit: name: String
  note: functions returning a fitting type: describe : (Shape) -> String
```

Holes are how an agent asks the compiler "what goes here?". Generated stubs are holes, so the fix-and-check loop always converges on concrete questions.

## 13.5 Interface views (bootstrap)

- `zl sig file.zl [--json]` prints every declaration's inferred signature, effects and doc comment. This is the module's complete interface in a few hundred tokens, read without opening any function body.
- `zl type file.zl:LINE:COL [--json]` says what is at a position, the agent's equivalent of hovering, and is the same answer as LSP hover and the MCP `zl_type` tool. A declaration's name gives its signature as `zl sig` prints it; a binding's name, the type it binds; a reference to a declaration, that declaration's signature, whose effects are the authority a call needs, and, when the declaration is generic, `here`, its instance at this use; any other position, the innermost expression's type. A reference's use-site type is not its signature: its effect row has been unified with the caller's, so a pure function used inside `main` would read as performing `main`'s effects (register 162). `errors` counts the file's errors, since a type read from a file that doesn't check comes from a recovered tree.
- **`zl diff --git REV file` (bootstrap): capability review.** Because effects are inferred and exact (§4), a change's *authority delta* can be computed: "this change adds `Net` to `placeOrder` and `Fail<PgError>` to `loadUser`". Reviewing agent-written code becomes checking a signature diff, not auditing every line. This is the security model of §12.4 made into a code-review tool.

## 13.6 Safe execution for agents

- `zl run --fuel N` **(bootstrap)** bounds execution by evaluation steps. Running a fragment an agent wrote can't hang the agent.
- **Capability-scoped runs (bootstrap).** `zl run --allow Console,Http` grants exactly those root handlers, and the type checker rejects anything else before execution starts. Combined with deterministic execution (§6.6), agents can try code freely.
- **Effect traces and replay (bootstrap).** `zl run --trace` records every effect at the host boundary as JSON lines, with the result of every input (`Fs`, `Env`, host effects). `zl run --replay trace.jsonl` feeds those results back instead of performing the effects, so a failure reproduces exactly with no files, environment or host. The first input that differs is reported as a divergence (Z0919).
- Results are machine-readable: `zl run --json` returns `{output, steps, defect?, diagnostics?}`, and `zl test --json` returns per-test pass/fail with output and defect location **(bootstrap)**.

## 13.7 Locality and token economy

- **Edits stay local.** Incremental checking works per declaration (§7.2). An agent edit that keeps a declaration's interface hash re-checks only that declaration (target: < 1 ms), and its diagnostics can't spread to other declarations. `zl diff` **(bootstrap)** says which interfaces *did* change (and what authority was gained or dropped) and lists, for each changed or removed declaration, the declarations that use it: the ones that need attention.
- **The syntax is economical.** It has little punctuation, no ceremony and no imports needed for the prelude. The idiom guide, the diagnostic catalog and the doc comments all ship in the binary.
- **Protocol.** `zl mcp` and `zl lsp` **(bootstrap)** expose check, sig, type, holes, explain, run, test, fmt and fix (`zl_fix`: every machine fix of a draft, then the canonical layout, returning the source and what remains) as tools over the same incremental compiler session (§7.1). Agents talk to the compiler directly instead of shelling out and parsing text.

---

# §14 Performance targets and benchmarks

These are **targets**, not measurements. Each will be evaluated on named reference hardware with a fixed workload suite.

| Metric | Target |
|---|---|
| Lex + parse | ≥ 10M LOC/s/core |
| Cold full pipeline to verified ZBC (including type, effect, mode and linearity inference) | ≥ 1M LOC/s/core, scaling across cores |
| No-op rebuild | O(1), < 1 ms regardless of project size |
| Body-only edit to running code | p50 < 1 ms, p99 < 5 ms (including UI invalidation) |
| Interface-changing edit | proportional to dependents, not to the project |
| VM create (no modules) | < 32 KB private memory, < 50 µs |
| Runtime-only library (`libzlrt`: VM, collector, loader, verifier, builtins) | ≤ 300 KB stripped, x86-64 |
| Full toolchain (`zl`: compiler, runtime, language server) | ≤ 4 MB stripped, x86-64 |
| Image load | mmap with no relocation; verification ≥ 1 GB/s |
| Suspended fiber (one frame, four live words) | ≤ 128 B |
| Idle | 0 wakeups, 0 instructions retired |
| T1 interpreter | competitive with the LuaJIT interpreter on comparable typed workloads |
| T3 numeric kernels | within 10–20% of optimized Odin/C under equivalent semantics (bounds and overflow checks counted on both sides) |
| Known service operation | indistinguishable from a direct call |
| `Fail` raise to handler, one frame up | within 2× of a branch plus return |
| Long-running steady state | flat retained memory |
| Repeated hot reload | flat code memory |

**Baselines.** Lua 5.4, Luau, LuaJIT (interpreter and JIT), Odin and C, Koka, Effekt, OCaml 5, Go, Erlang/BEAM, Java Loom.

**What is measured.** Instructions retired, cycles, branch mispredictions, allocations, peak and retained memory, code size, wakeups, energy, and p50/p95/p99 latency. Comparisons hold semantics fixed: an unchecked C loop is not compared with a checked Zlang loop without saying so.

---

# §15 Verification

| Layer | Method |
|---|---|
| Core calculus λZ (capability-passing handlers, rows, restrictable variants, modes, linearity) | **Mechanized in Lean 4**: progress and preservation, effect safety (no unhandled operations), capability safety (no forging), linearity (no duplicated affine values), and second-class non-escape. Prior mechanizations to build on: System C (Coq), Affect (Iris). |
| Reference semantics | The Lean definitional interpreter is compiled and differentially tested against T0. |
| Tiers | T0, T1p, T1, T2 and T3 run differentially on generated programs. Every optimization is testable against T0. |
| Program generation | Random **well-typed, effectful** programs, generated type-directed with handlers, multi-shot and affine resources (in the tradition of Pałka et al.). |
| Verifier | Coverage-guided fuzzing of ZBC, with the property that verified bytecode never violates memory safety in T1. |
| Optimizer | E-graph rewrite rules and instruction-selection rules are verified offline with SMT (as Crocus does). Translation validation runs per function in CI. |
| Memory | Perceus invariants (each owned value consumed once) are checked in debug builds. Leak and double-free detection uses allocator shadow state. |
| Concurrency | Deterministic simulation (§6.6) explores interleavings and cancellation points from seeds. |
| Hot reload | Random edit scripts: applying edits *e₁…eₙ* with reloads must yield a state equivalent to a cold start at *eₙ* with migrated state, or else the reload is correctly rejected. |
| Determinism | The same program and log must give bit-identical traces across platforms and tiers. |

*An optimization that produces a faster wrong program is a bug, not an optimization.*

---

# §16 Decisions

| Area | Decision |
|---|---|
| Implementation | Odin. No LLVM, no Luau. |
| Syntax | Lua-inspired, 13 keywords, `end`-terminated, free-form with one newline rule, lexical capitalization; `use` flattens callbacks and handlers |
| Variables | Mutable value semantics; immutable values; reassignable locals; no shadowing |
| Iteration | Library functions taking blocks; guaranteed specialization; guaranteed tail calls |
| Types | HM with levels plus rows (scoped labels), restrictable variants, abilities, Rose-style row mapping |
| Effects | Full algebraic effects, *lexically scoped*, compiled by capability passing with tunneling |
| Handler composition | Dependency-wired `handle … with` lists |
| Lifetimes | Service, root and scoped capability classes; second-class blocks; static non-escape |
| Errors | `Fail<T[set]>` with set subtraction; defects kept separate |
| Multi-shot safety | Control-flow linearity qualifiers, inferred |
| Resources | Affine, closed by their owner's scope on every exit path; ownership moves into `Ref`s and channels and out through `swap`, `receive` and destructuring (register 143) |
| Async | Root-control `Suspend`; no coloring |
| Concurrency | Structured: Trio nurseries as a lexical `Spawn<E>` capability; typed fail-fast supervision (first failure cancels the scope and is re-raised with the merged error row); cooperative cancellation at suspension points |
| Parallelism | One worker per core, `Send` inferred, atomic RC only once shared |
| Memory | Perceus RC with borrowing and reuse, mutable value semantics, type-directed cycle collection, scope arenas, no tracing GC |
| Maps | Persistent sorted maps (AVL), structural key order, value semantics |
| Constructors | Namespaced by type (`Type.Ctor` identity); bare names resolve by uniqueness, expected type, then current file (Z0211 otherwise) |
| Continuations | Copy-out of live slots; lazy thaw; one mechanism for one-shot and multi-shot |
| Bytecode | Typed-register ZBC, verified in one linear pass, mmap-executable, the canonical artifact |
| Tiers | T0 oracle; T1/T1p interpreter; T2 copy-and-patch; T3 SSA with ægraphs. T1 and T2 are generated from one opcode DSL. |
| Tiering | Total-cost model, edit-frequency aware, budgeted |
| Hot reload | Slot identity plus content-hash versions; coherent generation snapshots; anchored-path site IDs for blocks and state cells (registers 138, 146); call-site Upgrade of suspended frames (register 151); migration of records and constructors (registers 54, 145) |
| Determinism | All nondeterminism goes through handlers; record/replay; simulation testing |
| Modules | Pure top-level, build-time evaluation, image snapshots, content-addressed packages |
| Embedding | C ABI; host-driven; one wait handle |
| Entry and exit | `main` returns `Unit` or a status and may raise (status 1); defects exit 70; `Process.exit` unwinds with cleanups; signals cancel the root scope; a `.zbc` image runs exactly like its source (grants, statuses, reports) |
| Host capabilities | `Console`, `Stderr`, `Stdin`, `Fs` (+ pure `Path`), `Process`, `Signal`, `Clock`, `Random`, `Net`, `Http`, `Debug`, `Eval`, `Native`; all effects, all traced; blocking operations suspend fibers on the VM's poller |
| TLS | Platform library loaded on demand; BearSSL by build flag as the fallback |
| Operators | Bitwise operators with Rust precedence; arithmetic through `Add`/`Sub`/`Mul`/`Div`/`Rem`/`Neg` abilities |
| Strings | Interpolation with compile-time-checked format specifications; frontier append instead of builders |
| Streams | `Reader`/`Writer` abilities over every byte handle; held handles need only `Async` and `Fail<IoError>`; `Http.stream`; bounded, closable channels; no `Stream<T>` library |
| Standard formats | `Json` (dynamic value plus derived typed codecs), `Base64`, `Hex`, `Url`, `Csv`, `Crypto` (SHA-2, HMAC), RE2-semantics `Regex`, derived `Args` |
| Packages | Manifest as a pure Zlang record; content-hash pinning, no solver; lockfile; module-qualified types; single-file images and executables |
| Security | Object capabilities by construction; isolates; process tier for hostile code |
| Verification | Lean 4 mechanized core plus differential and translation-validation testing |
| Agent experience | JSON diagnostics with stable codes and span-edit fixes, foreign-idiom recovery that parses each construct as its rewrite (so `zl fix` on a foreign draft yields a program that runs), idiom lints and `zl fix`, typed holes, `sig`/`type`/`explain`/`idioms` views, `zl fmt`, fuel-bounded and `--allow`-scoped runs, effect traces, capability diffs (`zl diff`), and an MCP server (`zl mcp`) |
| Errors (implemented stage) | Unions of error types keyed by head constructor, subtraction by exhaustive clauses, run-time forwarding, `Error<U>` re-raise for error polymorphism |
| Concurrency surface | One root `Async` effect; deterministic scheduler, real time under `zl run` and a virtual clock under tests and replay; channels; scopes; `retry`/`race`/`timeout` as library functions; fibers in a scope may borrow the owner's resources |
| Embedding | `zl_*` C ABI: host effects, typed calls, host-driven `zl_spawn`/`zl_step`/`zl_next_deadline`, hot reload |

---

# §17 Regret audit

The standard is "nothing left you wish you'd done differently". This section lists every place where we can name a way in which the design might still disappoint. Each has a decision, the evidence that would trigger the fallback, and the fallback itself. None of them is an unexplained caveat.

| Risk | Current decision | Trigger (measured) | Fallback |
|---|---|---|---|
| Copy-out continuations are slow for deep, frequently suspending stacks | Copy-out with lazy thaw | Suspend/resume microbenchmarks with depth > 32 and > 1M switches/s fall below segmented stacks (OCaml 5, Lexa) by > 2× | A per-fiber *hybrid*: after N suspensions, a fiber is promoted to a dedicated growable segment. The frame-state format stays the same. |
| Lexical effect semantics feel unfamiliar | Lexical, because accidental handling is a correctness bug | Usability study: users repeatedly expect dynamic resolution | None semantically. Invest in diagnostics instead: every unresolved-capability error shows where the capability *would* come from. |
| Inference cost grows with modes, linearity, restricted sets and Rose mapping | Attributes solved in the same pass; set solving only on demand | Inference < 1M LOC/s/core on the reference corpus | Profile first. If set unification dominates, cap set sizes, falling back to unrestricted `T` beyond 64 constructors. |
| No user-defined multi-parameter or higher-kinded abilities | Single-parameter coherent abilities | Standard-library authors need `Functor`/`Monad`-style abstraction in more than one place | Effects cover the monadic cases. Higher-kinded abilities can be added later without breaking anything. |
| No tracing GC, so leaks are possible through cycle-capable graphs | Type-directed cycle collection plus scope arenas | Retained memory grows under steady-state Zeron workloads | Raise collection frequency for that type. The design already tolerates a tracing pass *per isolate* that runs only over cycle-capable types. |
| The generated-interpreter toolchain is complex | DSL feeding our backend | T1 dispatch is not measurably better than T1p by ≥ 1.5× | Ship T1p together with T2 while the generator matures. Semantics are unaffected. |
| Odin toolchain maturity on every platform | Odin throughout | A platform blocker in the Odin compiler | T1p and the runtime are plain Odin. Only the *build-time* generator depends on our backend. |
| Escape-mode inference rejects a reasonable program | Inferred modes | A real program is rejected despite being correct | Allow explicit mode annotations (`f: block (...) -> ...`) so the user can override. Inference stays the default. |
| Growth of an e-graph mid-end | Acyclic e-graph (ægraph) | T3 compile time > budget | Fixed-iteration rewriting, as Cranelift does. |
| The foreign-idiom table misses what agents actually write | Hand-written table covering the most common constructs from about ten languages | Unrecognized-construct parse errors are more than 5% of first-attempt agent diagnostics in transcript sampling | A data-driven table regenerated from transcripts, with each entry tested by a check test |
| Re-inference for deferred methods costs compile time | Up to three passes per SCC, only when an ambiguity was learned | More than 5% of SCCs in the reference corpus need a second pass, or the pass count shows up in the compile-time profile | Constraint-based deferral: suspend the call's constraints in a worklist instead of re-running the SCC |
| The interim tracing collector is mistaken for the design | Precise mark-sweep at safepoints | Pause times above 1 ms at the reference heap size, or any production use before Perceus | Perceus RC with borrowing and reuse on a Core IR (§10). Keep the collector only for the cycle-capable types of §10.4. |
| Two modules declare the same type, effect or handler name | Module identities on collision (registers 94, 140), members named through the alias (`net.Error.Timeout`) or by the expected type (register 144) | An agent hits Z0212 on a name it did not write, in more than a few percent of multi-module programs | Resolve a bare name by what the file imports most, and report only when the imports tie |
| A new std method with an existing name makes an unannotated receiver ambiguous in code that inferred it before | Receivers nothing determines default to `List` when `List` has the method (§2.7, register 86) | A std release breaks a published program through a name `List` lacks | Rank candidates by the program's other uses of the same variable, and report an ambiguity only when they disagree |
| Platform TLS is missing or too old on a deployment target | `dlopen` of the platform library | A supported target has no usable system TLS | BearSSL linked by build flag (§20.2) |
| Frontier append keeps large buffers alive through small old values | Shared buffers with a frontier | Retained memory from buffers kept alive only by short prefixes exceeds 10% in a profile | Copy on append when the value uses less than half its buffer (the BEAM's rule) |
| Derived JSON and argument codecs slow down compiles | Elaboration at each use site | Derived code is more than 5% of compile time for the reference corpus | Memoize one codec per type in the module that declares it |
| Escape analysis treats calls through function values as blocks | A dynamic Z0907 check covers that boundary | A Z0907 defect in real code that static modes would have caught | Mode polymorphism in function types |
| Abilities dispatch on the run-time type, so records can't implement them | Bootstrap dispatch for variants and built-ins; constraints are fully typed | A real program wants an ability on a record type, or ability dispatch shows up in profiles | Dictionary passing with specialization (§8.3), which also serves records |
| Error sets close when a handled body's remainder is forwarded | Row-encoded sets, final at the `handle` | A correct program inside a recursive component is rejected with a set conflict | Flix-style Boolean unification over constructor sets |
| An escaped continuation that is never resumed keeps its cleanups until the program ends (register 147) | Weakly registered; cleanups run at program end, newest first; resources across such operations are rejected (Z0454) | A program reported to hold `ensure` work across many dropped continuations | An explicit `k.discard()` now; prompt finalization once Perceus (§10) tracks the drop |
| `Parallel.map` copies inputs and results between heaps | Per-worker heaps under the tracing collector | Copying is more than 20% of a `Parallel.map` profile for the reference workloads | Perceus with shared immutable values and atomic refcounts (§6.4, register 64) |
| One-line clauses and their `end` | A clause on one line needs no `end` (register 136); one that runs onto more lines does (Z0123 with a fix) | Z0123 in the top 5 first-attempt agent diagnostics | Close a multi-line clause at the next clause or the `handle`'s `end` when indentation makes it unambiguous |
| The language server re-checks the whole document on every change | Full re-check (the bootstrap checker is fast on files of normal size) | Hover or diagnostics latency above 50 ms on a 5k-line file | Incremental per-declaration checking with interface hashes (§7.2) |
| Upgrade matches a suspended frame's call site by callee and ordinal (register 151) | Ordinal sites; frames that can't be matched soundly drain | An edit reported to move a frame to the wrong call of the same callee (two calls swapped) | Anchored-path call sites, as lambdas have (register 138) |
| `Vector` is a plain 32-way trie, not RRB (register 155) | Concatenation and slicing go through lists | A program slicing or concatenating large vectors in a loop, with that as its bottleneck | Relaxed RRB nodes |
| Images grow with build-time values (register 152) | Every plain-data top-level value is serialized | Image bytes per millisecond of startup saved falls below what loading those bytes costs | A size cap per value, with larger ones left lazy |
| A handler can't open its own resources (Z0455, register 148) | The `handle` owns the instance's resources through its arguments | A standard-library or example handler that must open a resource from configuration (a URL) | Init-owned resources, closed by the `handle`'s frame after the `value` clause |
| Every image is checked at run time rather than verified (register 149) | Tag-checked accessors and pattern bounds; Z0951 on a mismatch | The checks cost more than 3% on a benchmark | Trusted (content-hash pinned) images run an unchecked dispatch; typed-register verification for T1 |

---

# §18 Build order

Each milestone ends with a measurable exit criterion. Benchmarking starts at M2, not at the end.

**Progress (2026-11-28).** Implemented and tested, with `docs/status.md` as the authoritative list:

- **Front end.** The full surface syntax of §2, foreign-idiom recovery, modules with `import`/`export`, tuples, named arguments, aliases, `distinct` types, record field defaults and annotated bindings.
- **Inference.** HM with rows and lexical effects, typed error unions with restrictable constructor sets (§5.3) and error polymorphism, abilities with constrained polymorphism (§3.8), static escape modes and capability classes (Z0420–Z0422), handler initialization and first-class handler values (§4.3–4.4), deferred method resolution, structural ordering, and idiom lints.
- **T0.** The oracle.
- **ZVM, the T1p portable interpreter.** Copy-out continuations, guaranteed loop specialization (§8.5) and a precise collector.
- **Concurrency and reload.** Fibers with typed, fail-fast supervision through a lexical `Spawn<E>` capability (§6.2), `ensure` cleanups on every exit path (§6.5), and a deterministic scheduler, in both engines. `Parallel.map` on all cores for Send blocks (§6.4). Record/replay of host inputs (§6.6). Hot reload with §11.3 coherence and §11.4 state migration (automatic, refused, or explicit with `Reload.migrate`).
- **ZBC.** Images with a structural verifier.
- **Host.** I/O root effects, and the `zl_*` embedding ABI with a host-driven scheduler.
- **Tooling.** `zl fmt`/`fix`/`diff`/`mcp`/`dev`, and the §19 application running with its test.
- **Verification.** About 700 regression checks, differential fuzzing of the VM against T0, collector stress under AddressSanitizer, and ZBC corruption fuzzing.

Since built: `Row.map`/`Row.fold` by elaboration (register 142), `Bytes` (register 82), affine resources with ownership through `Ref`s, channels and handlers (registers 111, 137, 143, 148), isolates with their own heaps and budgets (§12.4), site IDs from anchored paths for blocks and UI cells (registers 138, 146), variant migrations (145), Upgrade of suspended fibers (151), build-time values in images (152), memory-safe images (149), `libzlrt` (150), native handles as resources and native suspension (156, 157), package signatures (158), `Vector` (155), and kqueue on macOS and the BSDs. Not yet built: Perceus (§10), the generated T1, T2 and T3 tiers (§8.4), typed ZBC verification, sized numerics (§3.2, staged), per-row `E¹` qualifiers (register 137's fallback), Upgrade of suspended frames (§11.5), and the Lean mechanization (§15). `docs/status.md` is the current account.

| M | Deliverable | Exit criterion |
|---|---|---|
| **M0** | λZ core calculus in Lean 4; T0 evaluator in Odin; differential harness | Soundness theorems stated, with progress and preservation proved for the core without linearity. T0 agrees with the Lean interpreter on 10⁶ generated programs. |
| **M1** | Lexer, flat parser, resolver, HM + rows + abilities; diagnostics; LSP hover | Measured LOC/s on the corpus. Hover shows inferred signatures in < 5 ms. |
| **M2** | Effects: capability passing, classes, restricted sets, modes, linearity; Core IR; Perceus | Examples from §4–§5 typecheck. T0 runs them. Effect and memory microbenchmarks against Koka and Effekt. |
| **M3** | ZBC, verifier, T1p; images and snapshots | Benchmarks against Lua 5.4 and the Luau interpreter. A verifier fuzzing campaign is clean. |
| **M4** | Fibers (copy-out), root scheduler, structured concurrency, embedding ABI, record/replay | Fiber footprint and switch-cost targets. Zero idle wakeups (verified with OS tracing). |
| **M5** | Hot reload: generations, site IDs, state migration, Drain/Upgrade | Edit-to-swap targets. Random edit-script fuzzing is clean. |
| **M6** | Opcode DSL, generated T1, copy-and-patch T2 (x86-64, ARM64) | T1 ≥ 1.5× T1p and comparable to the LuaJIT interpreter. T2 compile cost below the tiering budget. |
| **M7** | T3: SSA, ægraphs, inlining, escape analysis, regalloc, vectorization; AOT; deoptimization | Numeric kernels within 20% of Odin. Translation validation in CI. |
| **M8** | Parallel workers, isolates, fuel, budgets; Wasm backend | Data-race-freedom tests, plugin sandbox red-team. |
| **MS** | The scripting surface (§20): syntax completions, host capabilities with asynchronous I/O, the standard library, interop, traces and profiling, packages and single-file builds | Each §20 entry has a run test in both engines. A suite of glue scripts (process pipelines, file trees, JSON over HTTP, CSV reports) runs unchanged under `zl run`, `--trace` and `--replay`. `libzlrt` meets its size target. |

---

# §19 A complete application

This listing is `examples/orders.zl`. The bootstrap toolchain runs it on both engines, and its test passes (`zl test examples/orders.zl`).

```
-- Spec §19, running: an order service. Its business logic names what it needs (effects);
-- `main` and the test supply different implementations of the same interfaces.

type Order
    id: Int
    item: String
    quantity: Int
    express: Bool = false
end

type OrderError
    OutOfStock(String)
    InvalidQuantity(Int)
end

type PaymentError
    Declined(Int)
end

effect Inventory
    reserve(item: String, quantity: Int) -> Bool
end

effect Payments
    charge(order: Int, cents: Int) -> Bool
end

effect Log
    info(line: String) -> Unit
end

--- Prices in cents; express shipping costs extra.
fn price(order: Order) -> Int
    base = order.quantity * 250
    if order.express then base + 900 else base end
end

--- Places one order. Its signature is its exact authority:
--- `(Order) -> Int ! {Inventory, Payments, Log, Fail<OrderError | PaymentError>}`
fn place(order: Order) -> Int
    if order.quantity <= 0 then fail(InvalidQuantity(order.quantity)) end
    if not Inventory.reserve(order.item, order.quantity) then fail(OutOfStock(order.item)) end
    cents = price(order)
    if not Payments.charge(order.id, cents) then fail(Declined(order.id)) end
    Log.info("order {order.id}: {order.quantity} x {order.item} for {cents}c")
    cents
end

--- Places orders concurrently. The first failure cancels the rest and is re-raised here,
--- with its precise type.
fn placeAll(orders: List<Order>) -> Int
    Async.scope do
        orders.map(o => Async.spawn(=> place(o))).map(f => f.join()).sum()
    end
end

--- In-memory stock, set up when the handler is installed.
handler Warehouse(stock: List<(String, Int)>): Inventory
    levels = Ref.new(stock)
    fn reserve(item, quantity)
        match levels.get().find(p => p.0 == item) with
            Some((_, have)) then
                if have < quantity then false else
                    levels.set(levels.get().map(p => if p.0 == item then (item, have - quantity) else p end))
                    true
                end
            None then false
        end
    end
end

handler Card(limit: Int): Payments
    fn charge(order, cents)
        Log.info("charging {cents}c for order {order}")
        cents <= limit
    end
end

handler PrintLog: Log
    fn info(line) print(line) end
end

fn report(orders: List<Order>) -> String
    handle
        total = placeAll(orders)
        "placed {orders.len()} orders: {total}c"
    with
        fn Fail.raise(OutOfStock(item)) "failed: {item} is out of stock" end
        fn Fail.raise(InvalidQuantity(n)) "failed: invalid quantity {n}" end
        fn Fail.raise(Declined(id)) "failed: payment declined for order {id}" end
    end
end

fn main()
    stock = [("lamp", 3), ("desk", 1)]
    handle
        print(report([Order({ id: 1, item: "lamp", quantity: 2 }), Order(id: 2, item: "desk", quantity: 1, express: true)]))
        print(report([Order(id: 3, item: "lamp", quantity: 1), Order(id: 4, item: "desk", quantity: 1)]))
        print(report([Order(id: 5, item: "lamp", quantity: 0)]))
    with
        Warehouse(stock)
        Card(5000)
        PrintLog
    end
end

test("a declined card stops the order") do
    quiet = handle Card(100) with
        fn Log.info(_line) () end
    end
    result = handle report([Order(id: 9, item: "lamp", quantity: 1)]) with
        Warehouse([("lamp", 5)])
        quiet
        fn Log.info(_line) () end
    end
    assert(result == "failed: payment declined for order 9")
end
```

What the compiler knows and uses:

- **Exact authority.** `place` performs `Inventory`, `Payments` and `Log`, and may fail with `OrderError | PaymentError`, all inferred. `zl sig` prints it, and `zl diff` reports any change to it (§13.5).
- **Typed, fail-fast concurrency.** `placeAll` starts one fiber per order inside `Async.scope`. The scope's `Spawn` capability collects the error types of every fiber, so `placeAll` raises exactly `Fail<OrderError | PaymentError>`. The first failure cancels the other fibers (§6.2), and `report` handles every member, so its signature has no `Fail` left.
- **Handlers.** `Warehouse` initializes its stock where it is installed (§4.3). `Card` needs `Log`, and the `handle` in `main` wires it from `PrintLog`, listed beside it (§4.6). Stock persists across `report` calls, so the desk sold in the first batch is out of stock in the second.
- **Records.** `Order` fills `express` from its default (§3.3), with a record argument or named arguments.
- **Tests.** The test installs a *handler value* made earlier, `quiet = handle Card(100) with … end`. It captured a silent `Log` where it was made (§4.4), and the test checks the declined payment.
- **Hot reload.** Adding a field with a default to `Order` while the service runs migrates every live `Order` (§11.4).

---

# §20 The scripting surface

Zlang has two jobs that Lua-family languages have shown belong together: **standalone scripts** (CLI tools, glue, build steps, data munging) and **embedded scripting** inside a host application. This section specifies everything such a language needs beyond the core calculus: the standard host capabilities, the standard library, host interop, observability and packaging. Each entry states the decision, the prior art, and, where the choice is uncertain, the fallback and what would trigger it. `docs/status.md` tracks which entries are implemented.

Three rules apply throughout:

- **Every host interaction is an effect.** Scripts get no ambient authority. A capability that a script doesn't hold appears in its signature as a requirement, `zl run --allow` grants it, and `--trace`/`--replay` (§6.6) record its inputs.
- **One obvious way** (§13.1). Each job has one API. Where two are offered, they differ in kind (a one-shot `Process.run` against a streamed `Process.spawn`), not in style.
- **The standard library is small and versioned with the toolchain.** It covers what a script needs to talk to the operating system, the network and common formats. Everything else is a package (§20.6).

## 20.1 Program entry and exit

`zl run file.zl` (or a file starting with `#!/usr/bin/env zl`, §2.1) calls `main`.

- `main()` returns `Unit` or `Int`. An `Int` is the exit status and must be in 0–255 (otherwise defect Z0923). `Unit` means 0.
- **`main` may raise.** Its row may contain `Fail<E>` for any `E`. An error that reaches the top is printed to stderr as `error: <show of E>` with the raise-site trace (§20.5), and the exit status is 1. This is Rust's `fn main() -> Result<(), E>`, without the wrapper type: Zlang errors are effects, so the runtime's root handler plays the role of `Termination`.
- A **defect** prints its code, message and trace and exits with status 70 (`EX_SOFTWARE`).
- `Process.exit(code) -> Never` is an abortive root operation: it unwinds every fiber, running `ensure` cleanups and closing resources (§6.5), and then exits. Nothing is skipped, unlike C's `exit`.
- **Signals.** By default `SIGINT` and `SIGTERM` cancel the root scope. Cancellation runs cleanups innermost first (§6.2), then the process exits with status 130 or 143, the shell conventions. A script that wants to react differently waits for signals as ordinary events: `Signal.next([Sigint, Sigterm])` (kinds `Sigint`, `Sigterm`, `Sighup`, `Sigusr1`, `Sigusr2`) suspends a fiber until one arrives (Trio's `open_signal_receiver`, Go's `signal.Notify`). A script that does so takes over the default for those signals.
- Command-line arguments are `Env.args()`. The typed parser is `Args.parse` (§20.3). An `ArgsError` that reaches the top prints the usage: `HelpRequested` to stdout with status 0, `BadArgs` to stderr after the message with status 2 (the usage-error convention).

Embedded code has no `main`. The host calls exported functions (§12.3), and `Process`, `Signal` and `Env` are absent unless the host grants them.

## 20.2 Host capabilities

Root effects implemented by the runtime. `zl run` grants `Console`, `Stderr`, `Stdin`, `Fs`, `Env`, `Clock`, `Random` and `Debug` unless `--allow` narrows the set; `Process`, `Signal`, `Net` and `Native` must be granted by name. Reading the stream a script was given grants no authority beyond that stream, and `cat data | zl run filter.zl` is the most common script there is, so `Stdin` is granted by default. Starting programs, talking to the network and loading native code are new authority. The check is static (Z0430, before anything runs). `--allow Console,Fs` grants exactly the listed effects (a sandbox); `--allow +Process,+Net` adds named grants to the defaults (one `+` makes the whole list additive: `+Process,Net` means the same, since a list of exact grants never contains one), and a script states that on its first line: `#!/usr/bin/env -S zl run --allow +Process`. An embedding host grants exactly the effects it implements or enables.

**Console, Stderr, Stdin.** Three effects, not one, so that output-only code can't read input, and so that a trace records stdin exactly.

```
effect Console    print(text: String) -> Unit;  write(text: String) -> Unit
effect Stderr     print(text: String) -> Unit;  write(text: String) -> Unit
effect Stdin      readLine() -> Option<String>; readAll() -> String; isTty() -> Bool
```

`print` appends a newline and `write` doesn't. Both flush at line ends when the stream is a terminal and on exit otherwise (C stdio's policy). `eprint(x)` is the prelude shorthand for `Stderr.print(show(x))`.

**Process.** Subprocesses, never through a shell:

```
Process.run(cmd: String, args: List<String>, opts: RunOptions) -> Output
    ! {Process, Async, Fail<ProcessError | IoError>}
type Output = { code: Int, stdout: String, stderr: String }
type RunOptions = { stdin: String = "", cwd: String = ".",
                    env: Map<String, String> = Map.new(), timeout: Option<Duration> }
-- every option has a default, so callers name only what they change, and may omit the options
-- entirely: named arguments to a final parameter of a declared record type build that record
-- with its defaults (§3.3)
-- Process.run("git", ["log", "-1"], cwd: repo)
type SpawnOptions = { cwd: String = ".", env: Map<String, String> = Map.new() }
Process.spawn(cmd, args, opts: SpawnOptions) -> Child  -- a resource (§6.5)
child.write(bytes); writeText(child, text); child.closeStdin()  -- a Writer to its stdin
child.readLine() -> Option<String>; child.read(n)     -- a Reader of its stdout
child.stderr() -> ChildStderr                         -- a Reader of its stderr
child.wait() -> Int; child.waitFor(limit) -> Option<Int>; child.kill()
Process.exit(code: Int) -> Never
Process.pid() -> Int
```

Arguments are passed as a list, so there is no quoting and no injection. A script that wants a shell says so: `Process.run("sh", ["-c", line])`. A `Child` is a resource: if its owner's scope ends while it still runs, it is killed and reaped, so a script can't leak zombies. `spawn` has its own options: input is written while the child runs and a time limit is `waitFor`, so options that would mean something different for a running child don't exist. Writes never block the program: data the pipe can't take yet waits in the child's buffer and the writing fiber waits for the pipe, so one fiber can feed a child while another drains it. A child that stopped reading makes the write fail with `IoError` instead of killing the program with `SIGPIPE`. Reading and waiting suspend the fiber, not the thread (§20.2, asynchronous I/O). `Process.run` is written in the library on top of `spawn` (feeding stdin and draining both outputs on their own fibers), so waiting for a program suspends only the calling fiber: an enclosing `Async.timeout` or a sibling fiber keeps running, and a cancelled run kills and reaps its child. Its row says so, `Async`, and reading the output can fail with `IoError`. A program that doesn't read the input it was given is not an error. A nonzero exit status is data (`Output.code`), not an error. `ProcessError` covers failing to start the program (`ProgramNotFound`, `NotPermitted`, `SpawnFailed`) and exceeding `timeout` (`TimedOut`, after which the child is killed and reaped). Prior art: Python's `subprocess.run`, Rust's `std::process::Command`, Deno's `Deno.Command`.

**Fs and Path.** `Fs` is the filesystem; `Path` is pure string manipulation and needs no capability.

```
-- whole files
Fs.read(path) -> String           Fs.write(path, text)       Fs.append(path, text)
Fs.readBytes(path) -> Bytes           Fs.writeBytes(path, bytes)
-- streaming: File is a resource (§6.5)
File.open(path) / File.create(path) / File.append(path) -> File
f.readLine() -> Option<String>     f.read(n) -> Option<Bytes>  f.readAll() -> String
f.writeText(text)                  f.write(bytes)               f.close()     -- Reader and Writer, below
-- metadata and directory operations
Fs.exists(path) -> Bool            Fs.stat(path) -> Stat        Fs.list(dir) -> List<String>
Fs.mkdir(path)  Fs.mkdirAll(path)  Fs.remove(path)              Fs.removeAll(path)
Fs.rename(from, to)                Fs.copy(from, to)            Fs.glob(pattern) -> List<String>
Fs.cwd() -> String                 Fs.tempDir() -> TempDir      Fs.tempFile() -> TempFile
Fs.symlink(target, link)           Fs.readLink(path) -> String  Fs.watch(path) -> Watcher
type Stat = { size: Int, kind: FileKind, modified: Time, mode: Int }
type FileKind  File | Dir | Symlink | Other  end
-- Path (pure)
Path.join(a, b)  Path.dir(p)  Path.base(p)  Path.ext(p)  Path.stem(p)
Path.normalize(p)  Path.isAbsolute(p)  Path.relative(from, to)  Path.split(p)
```

Every fallible operation raises `Fail<IoError>` (`FileNotFound`, `AccessDenied`, `AlreadyExists`, `NotADirectory`, `IoFailed`). `TempDir` and `TempFile` are resources that delete themselves when their scope ends. There is no `chdir`: the working directory is process-global state, which would break both determinism and embedding, so scripts build paths instead (`Path.join(root, "x")`), and `Process.run` takes `cwd`. `Fs.watch` returns a resource whose `next()` suspends until a change (inotify, kqueue, `ReadDirectoryChangesW`). Paths are `String`s in every API (Go's `path/filepath`, Node's `path`), which avoids conversion noise for the common case.

**Clock and time.**

```
effect Clock      now() -> Time; monotonic() -> Instant
type Duration = distinct Int              -- nanoseconds
Duration.ns/us/ms/seconds/minutes/hours(n)  250.ms()  2.seconds()  d.toMs()  d.toSeconds() -> Float
type Time = distinct Int                  -- UTC, nanoseconds since the Unix epoch
t.format("%Y-%m-%d %H:%M:%S")  t.toIso() -> String  Time.parseIso(s) -> Time ! {Fail<TimeError>}
t.year/month/day/hour/minute/second/weekday   t.add(d)   t.since(u) -> Duration
type Instant = distinct Int               -- monotonic; only differences are meaningful
```

`Async.sleep` and `Async.timeout` take a `Duration` (`Async.sleep(250.ms())`). `Time` is a UTC instant with the calendar computed in UTC (proleptic Gregorian, RFC 3339 and ISO 8601 for text). Nanoseconds in an `Int` cover the years 1678 to 2261; arithmetic outside that range is an overflow defect, never a wrong date. Dates outside it are a `Date` value of the calendar library, not of `Time`. Time zones come from the host's IANA database, read the way Go's `time.LoadLocation` reads it (`$ZONEINFO`, then the zoneinfo directories; TZif versions 1 to 4, with the POSIX rule in the file's footer for instants past its last transition): `Zone.load("Europe/Paris")` is a `Clock` input (traced and replayed, the zone's bytes being the result), and `t.inZone(z)`, `z.offsetAt(t)` and `z.at(year, …)` are pure. A wall-clock time that happens twice is the earlier instant and one that never happens is read with the offset before the change (Java's `ZonedDateTime.of`). `t.toLocal()` is `t.inZone(Zone.local())` (`TZ`, a name, a file or a POSIX rule, else `/etc/localtime`), falling back to the C library's offset where the host has no zone data. Nothing is embedded: the database is the host's, as it already is for every other program on it; a host without one (Windows) gets `UnknownZone`, and embedding a copy is a build option to add when such a host matters (the measurable trigger: a supported target without zoneinfo). Under the deterministic scheduler, `Clock` reads virtual time in tests and simulations (§6.6), and `--trace` records it in real runs.

**Random.**

```
effect Random     int(lo: Int, hi: Int) -> Int; float() -> Float; bool() -> Bool; bytes(n: Int) -> Bytes
xs.shuffle() -> List<a> ! {Random}    xs.choose() -> Option<a> ! {Random}
Random.seeded(seed: Int) do ... end      -- a handler: deterministic for its body
```

The default handler is xoshiro256** seeded from the OS once per run, and the seed is recorded in the trace, so `--replay` reproduces every random choice. `Random.seeded` gives reproducible streams in tests. `Random` is not suitable for secrets; `Crypto.randomBytes` (§20.3) reads the OS CSPRNG. Prior art: Rust's `rand` split between `SmallRng` and `OsRng`.

**Net and Http.**

```
Net.connect(host, port) -> Socket        Net.listen(host, port) -> Listener
Net.connectTls(host, port) -> Socket     Net.listenTls(host, port, cert: String, key: String) -> Listener
listener.accept() -> Socket              socket.read(n) -> Bytes   socket.readLine() -> Option<String>
socket.write(bytes)  socket.writeText(s)  socket.close()
Net.udp(host, port) -> UdpSocket         Net.unix(path) -> Socket   Net.listenUnix(path) -> Listener
udp.sendTo(host, port, bytes)            udp.receive(maxBytes) -> Datagram   udp.port() -> Int
type Datagram = { data: Bytes, host: String, port: Int }
Http.get(url) -> Response                Http.request(req: Request) -> Response
type Request = { method: String = "GET", url: String, headers: Map<String, String> = Map.new(),
                 body: Bytes = Bytes.empty, timeout: Option<Duration> }
type Response = { status: Int, headers: Map<String, String>, body: Bytes }
resp.text() -> String   resp.json() -> Json
Http.serve(host, port, handle: (Request) -> Response ! {e}) ! {Net, e}
```

Sockets, listeners and UDP sockets are resources. A datagram goes to an IP address or a name; a name (`localhost` included) is looked up off the scheduler thread, like a connect's, for the socket's own address family, and the first address is used (an IPv6 socket reaches IPv4 hosts through mapped addresses). A lookup that fails is an `IoError` that names the host. A request reuses an open connection to the same scheme, host and port when one is parked (HTTP/1.1 keep-alive), and an idempotent request that meets one the server closed is retried on a new connection. A TLS listener takes its certificate (then any intermediates) and key as PEM *text*, not file names, so loading them is the program's visible `Fs.read` (or a secret store's value) rather than ambient file access inside `Net`; a file name where PEM belongs is a `TlsFailed` that says to read the file. Its connections handshake in their own fibers under `serve` (a slow or failing client delays no one, and a failed handshake ends that connection alone), while `accept` returns the next connection whose handshake succeeded. `Http.serveOn(Net.listenTls(...), respond)` is an https server. Every read, write, connect, accept, send and receive suspends the fiber, so a server is a loop that spawns one fiber per connection in a scope (§6.2). A non-2xx status is data, not an error; DNS, connection, TLS and timeout failures raise `Fail<NetError>`. `Http.serve` is a small HTTP/1.1 server for tools, tests and local services, not a production web stack.

**Streams: `Reader` and `Writer`.** Every handle that produces or consumes bytes implements two abilities (§3.8), so one vocabulary covers files, sockets, child-process pipes, standard input and streamed HTTP bodies, and helpers are written once:

```
type Reader
    fn read(self, maxBytes: Int) -> Option<Bytes> ! {Async, Fail<IoError>}   -- None at end of stream
    fn readLine(self) -> Option<String> ! {Async, Fail<IoError>}            -- without the terminator
end
type Writer
    fn write(self, data: Bytes) -> Unit ! {Async, Fail<IoError>}
end
-- written once, for every Reader or Writer:
r.eachLine do |line| ... end      r.readAll() -> String      r.pipeTo(w)      w.writeText(s)
```

- Implementations: `File`, `Socket`, `Child` (its stdout and stdin) and `child.stderr()`, `Stdin.reader()`, and `HttpStream`. A variant type that wraps one can implement them too, for example a test double that reads from a list of strings.
- **Holding a handle is the authority to use it.** Opening a file, connecting a socket or spawning a child needs `Fs`, `Net` or `Process`; reading or writing a handle already held needs only `Async` (the operation may suspend the fiber) and `Fail<IoError>`. This is the object-capability rule of §12.4: whoever was handed the handle may use it, and nothing else. It also keeps the ability signatures uniform, since no implementation needs a different effect. The trace still records every read, because the runtime's I/O operations are recorded regardless of which effect label they carry.
- `readLine` is a method of the ability rather than a helper. A helper over `read` alone would have to give back the bytes after the newline, which needs a buffer per handle; every implementation already buffers, so it provides `readLine` directly. `eachLine`, `readAll`, `pipeTo` and `writeText` are ordinary generic functions over the abilities.
- One write vocabulary: `write(Bytes)` and `writeText(String)` on every handle, replacing per-type names such as `writeStdin` or `writeBytes`.
- Not specified, on purpose: a `Stream<T>` combinator library. Blocks (`eachLine do … end`, `ch.each do … end`) compose with `break()`, `continue()`, `ensure` and resource closing already, and a generator is a user-level `Yield<T>` effect (§4). Format-specific readers (server-sent events, NDJSON) are a few lines over `eachLine`.

**Streaming HTTP.** `Http.get` and `Http.request` buffer the whole body, which is right for most calls. `Http.stream(req) -> HttpStream` returns as soon as the headers arrive: an `HttpStream` is a resource with `status` and `headers` that implements `Reader`, so a large download or a server-sent-events stream from an AI API is read line by line without holding the body in memory:

```
resp = Http.stream({ url: api, method: "POST", body: Body.Full(request.toBytes()) })
resp.eachLine do |line|
    if line.startsWith("data: ") then handleEvent(line.slice(6, line.len())) end
end
```

Request bodies, and the responses `Http.serve` produces, are `type Body Full(Bytes) | Streamed((BodyWriter) -> Unit ! {Async, Fail<IoError>}) end`. A streamed body is a block that writes to the connection as it goes, with chunked transfer encoding; `BodyWriter` is a `Writer` that sends each write as one chunk. `Request` and `Response` both carry a `Body`, so one type describes what goes over the wire in either direction; `resp.bytes()`, `resp.text()` and `resp.json()` read a response's. HTTP is written in Zlang over `Socket` (the library is Zlang over a small set of builtins, §20.3), so it is traced and replayed like any other socket I/O, and it runs the same in both engines.

**Channels with backpressure and end of stream.** `Channel.new()` is unbounded, as today. `Channel.bounded(capacity)` makes `send` suspend while the channel is full, which is how a fast producer is slowed to a slow consumer's pace. `ch.close()` ends the stream: later `send`s are defect Z0925, and `ch.next() -> Option<a>` returns `None` once the channel is closed and drained. `ch.each do |item| ... end` consumes until then. Fan-in is several producer fibers in one scope, each sending to the same channel, with the scope closing it once they finish:

```
results = Channel.bounded(16)
Async.scope do
    urls.each do |u| Async.spawn(=> results.send(fetch(u))) end
    Async.spawn do results.each do |r| save(r) end end
end
```

**TLS.** `https` and `Net.connectTls` use the platform's TLS library: SChannel on Windows, Network.framework on macOS and iOS, and OpenSSL 3 or LibreSSL on Linux and the BSDs, loaded with `dlopen` on first use. That adds nothing to the binary, uses the operating system's certificate store, and receives security updates from the OS vendor. This is the approach of Rust's `native-tls` and of .NET. *Fallback:* when no system library is available (static containers, embedded Linux), a build flag links BearSSL, which is designed for small code size and no dynamic allocation. *Trigger:* a supported deployment target without a system TLS library. The build never vendors a large TLS stack by default. A TLS socket stays non-blocking: when the library needs the socket readable or writable (a read can need to write during a key update), the fiber waits for exactly that, so the poller records each wait's direction from the operation's last attempt rather than from its name.

**Asynchronous host I/O.** Host operations that can block (reads and writes on sockets, pipes and terminals, `accept`, `connect`, `Process.wait`, `Signal.next`, `Fs.watch`) never block the scheduler thread. The operation registers interest with the VM's poller (epoll on Linux, kqueue on macOS and the BSDs, IOCP on Windows; io_uring is a later optimization) and the fiber suspends. When the descriptor is ready, the fiber is runnable again. Operations the OS can't make non-blocking (regular-file I/O on most systems, DNS through `getaddrinfo`) run on a small helper pool, two threads by default, whose completions are posted to the same poller. This is libuv's division and Go's netpoller. The poller's descriptor is exactly the `zvm_wait_handle` of §12.3: an embedding host folds it into its own loop, and an idle VM still makes no wakeups (§10.5). `zl run` simply waits on that handle when every fiber is suspended.

## 20.3 Standard library

The library is written in Zlang over a small set of builtins. Values have value semantics (§2.3), and every function's effects are inferred like any other.

**Numbers and math.** Methods on `Int` and `Float`, plus constants on the types, rather than a separate `Math` module, so there is one place to look. A constant belongs to a type when it is declared `Float.pi = 3.141592653589793` and is read as `Float.pi`, like Swift's `static let`. It is an ordinary pure top-level value keyed by its type, so any module can give its own types constants (`Config.defaultPort = 8080`):

```
x.abs() x.min(y) x.max(y) x.clamp(lo, hi) x.pow(n) x.sqrt() x.cbrt() x.exp() x.ln() x.log2()
x.log10() x.sin() x.cos() x.tan() x.asin() x.acos() x.atan() x.sinh() x.cosh() x.tanh()
x.floor() x.ceil() x.round() x.trunc() x.isNan() x.isInfinite() x.isFinite() x.hypot(y)
Float.atan2(y, x)   Float.pi  Float.e  Float.inf  Float.nan  Int.maxValue  Int.minValue
n.popCount() n.leadingZeros() n.trailingZeros() n.rotateLeft(k) n.rotateRight(k)
n.toString()   n.toStringRadix(radix)   Int.parse(s, radix) -> Option<Int>
```

**Text.** `String` methods (`split(sep)`, `words()` (split on whitespace, no empty pieces: Python's `split()`), `trim`, `replace`, `startsWith`, `padStart`, `lines`, `chars`, `codes`, `find`, `upper`, `lower`, `repeat`, `toInt`, `toFloat`), interpolation with format specifications (§2.8), and `x.format(spec)` for a specification computed at run time.

**Regular expressions.** `Regex` uses RE2 syntax and semantics: matching in time linear in the input, no backreferences or lookaround. The engine is a Pike VM with captures, with a lazy DFA added when profiles call for it (Russ Cox's design, as in RE2, Go's `regexp` and Rust's `regex`). Linear time matters because scripts match untrusted input.

```
re = Regex.new("(?P<key>\\w+)=(?P<val>\\d+)")  -- a literal pattern is compiled and checked at compile time
re.matches(s) -> Bool   re.find(s) -> Option<Match>   re.findAll(s) -> List<Match>
m.text  m.start  m.end  m.group(1) -> Option<String>  m.named("key") -> Option<String>
re.replace(s, "$key")   re.replaceWith(s, m => ...)   re.split(s) -> List<String>
Regex.parse(pattern) -> Regex ! {Fail<RegexError>}  -- for patterns computed at run time
```

An invalid literal pattern is a compile-time error (Z0216) with the position inside the pattern, and `Regex.new` requires a literal (Z0217). Patterns with backslashes read best as raw strings, `Regex.new('''^\d{3}-\d{4}$''')`; counted repetitions need no escape in an ordinary string either (§2.1). Classes are RE2's exactly: every Unicode general category and script (`\p{Greek}`), `\p{Any}`, POSIX classes, and case folding by simple folding orbits; a lazy DFA finds each match's span before the Pike VM fills in captures. A star over something that can match the empty string compiles as `(x+)?`, as Go's does, and inline flags last to the end of their group across `|`; with those two rules, the engine agrees with Go's `regexp` on every match span and capture in the differential test.

**Collections.** `List<T>`, `Map<K, V>` and `Set<T>` (persistent and sorted, with structural key order, §16), `Deque<T>` (Okasaki's banker's deque: amortized O(1) at both ends), `Vector<T>` (persistent, O(log₃₂ n) `at`, `set` and `push`: the sequence to update in place many times) and `Bytes`. The list surface includes `sortBy(key)` and `sortWith(cmp)` (both stable), `groupBy(key) -> Map`, `chunks(n)`, `windows(n)`, `zip`, `indexed`, `partition`, `distinct`, `flatMap`, `sum`, `minBy`, `maxBy` and `find`. A `Set` and a `Deque` print as `Set { 1, 2 }` and `Deque [1, 2]`.

**Appending without builders.** `s ++ t` on strings and `xs.push(x)` on lists append in place when the value is at its buffer's *frontier*, that is, when no other value has appended past it. The value keeps its own length, so older values sharing the buffer still see their prefix, and value semantics hold without a uniqueness check. Building a string or list by repeated appending is therefore amortized O(1) per append even under the interim collector. This is the BEAM's writable-binary optimization and the mechanism behind Go's `append`. There is no separate `StringBuilder` or `Buffer` type. *Fallback:* a `Rope` type in the library, if appends to non-frontier values show up in real profiles (the pattern of keeping many versions of one growing string).

**Bytes.** An immutable byte string. Indexing gives an `Int` in 0–255, slices share storage, `b.toString()` validates UTF-8 (raising `Fail<Utf8Error>`) and `s.toBytes()` encodes. Binary layouts are read and written with typed accessors, `b.u16le(offset)`, `b.i32be(offset)`, `b.f64le(offset)`, and built with `Bytes.build do |w| w.u32le(n); w.bytes(payload) end`. This is the API register 62 staged.

**Data formats.**

- `Json`. The dynamic value is a variant: `type Json Null | Bool(Bool) | Num(Float) | Str(String) | Arr(List<Json>) | Obj(Map<String, Json>) end`. `Json.parse(text) -> Json ! {Fail<JsonError>}`, `j.stringify()` and `j.pretty()`. **Typed conversion** is derived by the compiler for every type built from records, variants, primitives, `List`, `Map<String, _>` and `Option`: `Json.encode(value)`, and `Json.decode(text)` whose target is the expected type (`user: User = Json.decode(body)`). Records map to objects by field name, `Option` to the value or `null`, nullary constructors to strings, and other constructors to `{"Ctor": [args…]}`. A missing field that has a default takes the default (§3.3). The derivation is type-directed elaboration, the first consumer of row mapping (§5.6), in the spirit of Rust's `serde` derive but needing no annotation.
- `Base64` (standard and URL-safe alphabets, RFC 4648), `Hex`, `Url` (`Url.parse`, `Url.encode`/`decode` for components, `Url.query(map)`), and `Csv` (RFC 4180: `Csv.parse(text) -> List<List<String>>`, `Csv.records(text)` using the header row, `Csv.write(rows)`).
- `Crypto`: `sha256`, `sha512`, `hmacSha256`, `randomBytes`, and a constant-time `equal`, built on Odin's `core:crypto` with no third-party code. Digests return `Bytes`; `.toHex()` formats them (one naming pattern with `toString` and `toList`).
- TOML is not in std. *Trigger to add it:* a real script needs to read a TOML configuration file and the package version proves widely used.

**Command-line arguments.** `Args.parse()` fills the expected record type from the command line:

```
--- Copies files, skipping ones that are newer at the destination.
type Opts = {
    --- Show each file as it is copied.
    verbose: Bool = false,
    --- Maximum files to copy.
    limit: Option<Int>,
    paths: List<String>,      -- positional arguments
}
opts: Opts = Args.parse()     -- ! {Env, Fail<ArgsError>}
```

`Bool` fields are flags (`--verbose`), other fields take a value (`--limit 10` or `--limit=10`), `Option` fields are optional, fields with defaults take the default, and a `List<String>` field named `paths` or `rest` collects positional arguments. A *required* field (no default, not an `Option`, a `List` or a flag) is also an argument: positional arguments fill the required fields not given as `--name value`, in declaration order, and the rest go to `paths`, so `zgrep PATTERN` needs no `--pattern` (Python's Typer makes the same split between arguments and options). Field names in camelCase become kebab-case flags. `--help` prints usage generated from the type's doc comments. An `ArgsError` that reaches `main` prints the usage too. The derivation is the same as `Json`'s. Prior art: Rust's `clap` derive, Swift ArgumentParser, Python's Typer.

## 20.4 Host interop and extensibility

**Native bindings and resources.** §12.2 descriptors declare each host type as **affine** (a resource such as a file, closed exactly once, §6.5) or **shared**. A shared handle is the counterpart of Lua's full userdata: a reference-counted host object (a window, an entity, a texture) that scripts may copy, store and pass freely. The host supplies a release callback that runs when the last script reference is gone: promptly under Perceus (§10), at the next collection under the interim collector. The runtime calls release on the thread that owns the VM.

**Calling from the host back into scripts.** A host stores a script closure (an `onClick` handler, an event listener) as a *retained reference*:

```
ZRef zl_retain(Zvm*, ZVal closure);          // a GC root until released
ZStatus zl_call_ref(Zvm*, ZRef, const ZVal* args, int n, ZVal* out);
void zl_release(Zvm*, ZRef);
```

A closure can be retained only if it is first-class (§2.4) and its effects are among those the host provides. The host operation that receives it declares that type, so the checker enforces it. Under hot reload, a retained closure keeps running the code it was created with; the host re-registers callbacks on a reload notification if it wants new code (`zl_on_reload`).

**Values across the boundary.** `ZVal` is a tagged value with constructors and accessors for every Zlang value:

```
zl_int(i64) zl_float(f64) zl_bool zl_str(ptr, len) zl_bytes(ptr, len) zl_unit
zl_list_new(n) zl_list_push(list, v)        zl_list_len zl_list_get
zl_record_new(names[], vals[], n)           zl_record_get(v, name)
zl_variant(ctor_key, args[], n)             zl_variant_ctor(v) -> "Type.Ctor"  zl_variant_arg(v, i)
zl_some(v) zl_none                          zl_map_new zl_map_set zl_map_get zl_map_iter
zl_kind(v) -> ZL_INT | ZL_FLOAT | … | ZL_VARIANT | ZL_HANDLE
```

`zl_call` checks the arguments against the function's inferred type (Z0940). A `Fail` that escapes returns `ZL_FAILED`, with the error value in `out`. Strings and bytes passed in are copied; those passed out stay valid until the next call into the VM, or longer under `zl_retain`. `zl_call_json` remains as a convenience for hosts that would rather exchange JSON.

**Evaluating code at run time.** `Eval.compile(source, name) -> Module ! {Eval, Fail<CompileError>}` compiles a module, and `module.call("f", args)` calls it through the same typed boundary as the C ABI. The compiled code receives *only* the capabilities passed to it explicitly: `module.run(main, { Console: console })` (object capabilities, §12.4). It can't reach anything the caller didn't hand over. This serves configuration scripts, plugin consoles and `zl repl`. The REPL is a session module that grows one declaration or expression at a time, checked incrementally and published through hot reload (§11), so a redefined function takes effect in place. Prior art: Lua's `load` with an explicit environment, and Swift's and GHCi's incremental REPLs.

**Native extensions for standalone scripts.** A script that needs a native library imports a binding module: `sqlite = import("native/sqlite")`. The module consists of a descriptor (§12.2) and a shared library built by a binding generator. Loading it is the `Native` capability, which `zl run` grants only by name and path: `--allow Native:./libsqlite_zl.so`. The library's operations are typed by the descriptor, and their effects are declared there, so a native call can't do anything its signature hides. A native library runs in-process; a plugin that is not trusted runs in an isolate or the process tier (§12.4).

## 20.5 Debugging and observability

**Stack traces.** A defect and an unhandled `Fail` print the stack at the point where the error arose. The frames come from the bytecode's span tables (§8.7): function, `file:line:col`, and inlined frames marked as such. The trace *crosses fibers*: below the fiber's own frames it shows `spawned at` and the spawning fiber's frames, recursively. Async stack traces work this way in .NET and Zig. Handler frames appear as `handled by Cache at app.zl:12` between the operation and the clause that ran it. A call in tail position replaces its caller's frame (§2.2), so that caller does not appear; the trace shows what the stack really holds. Prelude internals and lambdas are left out, so the trace is the program's own code. Capturing costs nothing until it is needed: an unhandled error reaches the root handler *before* unwinding (handlers run on top of the stack that raised), so the root handler reads the live stack. `--json` gives the same trace as structured data.

**Debug printing.** `dbg(expr)` prints `file:line: expr = <value>` to stderr and returns the value, like Rust's `dbg!`. It is a compiler intrinsic, because it prints the source text of its argument. It performs the `Debug` effect, which `zl run` grants by default and an embedding host may route anywhere; idiom lint Z0607 flags a `dbg` left in code. `x.pretty()` renders a value over several lines with indentation (Wadler's pretty printer, 80 columns), for nested records, lists and maps that `show` would put on one line.

**Profiling.** `zl run --profile out.folded` samples the running fiber's stack at safepoints, every 1 ms of VM time by default, and writes collapsed stacks for flame graphs (Brendan Gregg's format). Allocation sampling records a stack every N bytes allocated (`--profile-alloc 512K`). An embedding host gets the same through `zl_set_sampler(vm, period_ns, callback, ctx)`, which receives a stack of frame descriptors per sample, attributed per VM, so a host profiles each plugin separately (`zl_set_alloc_sampling(vm, bytes)` adds allocation samples through the same callback). A block is named after the function that wrote it (`hot.<lambda>`): with guaranteed tail calls, a function whose last act is a loop over a block leaves no frame of its own, and the block's name is what still attributes the time. Sampling at safepoints adds no cost to code that is not being sampled, because it piggybacks on the fuel counter's existing check.

## 20.6 Packages and distribution

**Manifest.** A package is a directory with a `package.zl`, which is a Zlang module whose only content is a pure record:

```
export({
    name: "csvtool",
    version: "1.2.0",
    deps: {
        http_extra: { url: "https://example.org/http_extra-0.4.tar.gz",
                      hash: "sha256-3f1c…" },
        shared: { path: "../shared" },
    },
})
```

A manifest in the language itself needs no second parser, gets the checker's diagnostics, and is data, because top-level bindings must be pure (§12.1). Zig's `build.zig.zon` makes the same choice.

**Resolution.** Dependencies are pinned by **content hash**, not by version ranges: `zl add <url>` fetches the archive, computes its hash and writes it to the manifest. There is no version solver. A program may contain two versions of a package when two dependencies pin different hashes; their types are distinct, because type identity includes the module path (below). `zl.lock` records the complete transitive set of hashes, and a build with a lockfile never touches the network. Prior art: Zig's package manager, Nix, Go's checksum database. Imports resolve as `import("std/json")` (shipped with the toolchain and versioned with it), `import("http_extra/client")` (a dependency named in the manifest), or `import("./lib/x")` (relative to the importing file).

**Module-level type namespaces.** A type's identity is its module path plus its name, as functions' already are (§11.2). A bare type name resolves to the only type with that name, then to the one declared in the current file. In `Type.Ctor`, a constructor reference, it resolves in a bare constructor's order (§3.4): the only type of that name with that constructor, then the expected type's, then the current file's. Otherwise it is ambiguous (Z0212), and the fix qualifies it through the module alias: `net.Error`, `net.Error.Timeout` (also in patterns). An annotation has no expected type, and `Type.method(x)` resolved by `x` would be overloading, so those stay ambiguous (register 144). This resolves the regret-audit risk for type names (§17).

**Single-file distribution.** `zl build app.zl -o app.zbc` produces one image containing the program, its dependencies and the parts of std it uses (tree-shaken by reachability), together with embedded assets (`embed("logo.png")` gives `Bytes` at compile time). `zl build --exe -o app` appends that image to a copy of the runtime binary, giving one self-contained executable. This is how Deno's `compile`, Bun's `--compile` and Node's single-executable applications work. A `.zbc` file with a `#!/usr/bin/env zl` line runs directly.

**Runtime size.** The runtime alone (VM, collector, ZBC loader and verifier, standard builtins, without the compiler) is a separate artifact, `libzlrt`, for hosts that ship precompiled images. Target: **≤ 300 KB** stripped on x86-64 (§14). Lua 5.4's interpreter library is the reference point: a complete runtime of the same order of size. The full toolchain (`zl`, including the compiler and language server) has its own target of ≤ 4 MB.

---

# §21 References

**Effects and handlers**
- Leijen. *Koka: Programming with Row Polymorphic Effect Types.* MSFP 2014. arXiv:1406.2061
- Leijen. *Extensible Records with Scoped Labels.* TFP 2005
- Xie, Brachthäuser, Hillerström, Schuster, Leijen. *Effect Handlers, Evidently.* ICFP 2020
- Xie, Leijen. *Generalized Evidence Passing for Effect Handlers.* ICFP 2021
- Xie, Cong, Ikemori, Leijen. *First-Class Names for Effect Handlers.* OOPSLA 2022
- Brachthäuser, Schuster, Ostermann. *Effects as Capabilities.* OOPSLA 2020
- Schuster, Brachthäuser, Ostermann. *Compiling Effect Handlers in Capability-Passing Style.* ICFP 2020
- Brachthäuser, Schuster, Lee, Boruch-Gruszecki. *Effects, Capabilities, and Boxes (System C).* OOPSLA 2022
- Schuster, Brachthäuser, Ostermann. *Zero-Cost Effect Handlers by Staging.* GPCE 2019
- Zhang, Myers. *Abstraction-Safe Effect Handlers via Tunneling.* POPL 2019
- Zhang, Salvaneschi, Beightol, Liskov, Myers. *Handling Bidirectional Control Flow.* OOPSLA 2020
- Ma, Ge, Lee, Zhang. *Lexical Effect Handlers, Directly (Lexa).* OOPSLA 2024
- Sivaramakrishnan et al. *Retrofitting Effect Handlers onto OCaml.* PLDI 2021
- Phipps-Costin et al. *Continuing WebAssembly with Effect Handlers (WasmFX).* OOPSLA 2023
- Tang, Hillerström, Lindley, Morris. *Soundly Handling Linearity.* POPL 2024
- van Rooij, Krebbers. *Affect: An Affine Type and Effect System.* POPL 2025

**Types**
- Vytiniotis, Peyton Jones, Schrijvers. *Let Should Not Be Generalised.* TLDI 2010
- Ohori. *A Polymorphic Record Calculus and Its Compilation.* TOPLAS 1995
- Morris, McKinna. *Abstracting Extensible Data Types (Rose).* POPL 2019; Hubers, Morris. *Generic Programming with Extensible Data Types.* ICFP 2023
- Madsen, van de Pol. *Polymorphic Types and Effects with Boolean Unification.* OOPSLA 2020
- Starup, Madsen, Lhoták. *Restrictable Variants.* ECOOP 2023
- Dolan, Mycroft. *Polymorphism, Subtyping, and Type Inference in MLsub.* POPL 2017; Parreaux. *The Simple Essence of Algebraic Subtyping.* ICFP 2020
- Eisenberg, Peyton Jones. *Levity Polymorphism.* PLDI 2017
- Zhang, Myers. *Toward General Diagnosis of Static Errors (SHErrLoc).* POPL 2014
- Maranget. *Compiling Pattern Matching to Good Decision Trees.* ML Workshop 2008
- Roc language: abilities, lambda sets, platforms

**Memory**
- Reinking, Xie, de Moura, Leijen. *Perceus: Garbage Free Reference Counting with Reuse.* PLDI 2021
- Lorenzen, Leijen. *Reference Counting with Frame-Limited Reuse.* ICFP 2022
- Lorenzen, Leijen, Swierstra. *FP²: Fully in-Place Functional Programming.* ICFP 2023
- Ullrich, de Moura. *Counting Immutable Beans.* IFL 2019
- Racordon et al. *Implementation Strategies for Mutable Value Semantics.* JOT 2022
- Bacon, Rajan. *Concurrent Cycle Collection in Reference Counted Systems.* ECOOP 2001
- Arvidsson et al. *Reference Capabilities for Flexible Memory Management (Verona).* OOPSLA 2023
- Leijen, Zorn, de Moura. *Mimalloc: Free List Sharding in Action.* APLAS 2019

**Execution**
- Xu, Kjolstad. *Copy-and-Patch Compilation.* OOPSLA 2021; Xu, Kjolstad. *Deegen.* 2024
- Titzer. *A Fast In-Place Interpreter for WebAssembly.* OOPSLA 2022
- V8: Ignition; *Land ahoy: leaving the Sea of Nodes* (2025)
- Fallin. *ægraphs: Acyclic E-graphs for Efficient Optimization in a Production Compiler.* EGRAPHS 2023; regalloc2
- VanHattum et al. *Lightweight, Modular Verification for WebAssembly-to-Native Instruction Selection (Crocus).* ASPLOS 2024
- Hölzle, Chambers, Ungar. *Debugging Optimized Code with Dynamic Deoptimization.* PLDI 1992
- Pall. LuaJIT 2 interpreter (DynASM); Luau performance notes
- Java Loom (JEP 444) continuation freezing and lazy thaw; Go contiguous stack copying
- Cejtin, Jagannathan, Weeks. *Flow-Directed Closure Conversion for Typed Languages* (MLton). ESOP 2000

**Incrementality and live code**
- Mokhov, Mitchell, Peyton Jones. *Build Systems à la Carte.* ICFP 2018
- Salsa / rust-analyzer (durability, early cutoff); Roslyn red-green trees
- Unison: content-addressed code
- Carbon toolchain and Zig: data-oriented compiler design
- Falleri et al. *Fine-grained and Accurate Source Code Differencing (GumTree).* ASE 2014
- Hayden et al. *Kitsune: Efficient, General-purpose Dynamic Software Updating for C.* OOPSLA 2012
- Erlang code loading; Dart/Flutter stateful hot reload; React Fast Refresh; Elm debugger

**Concurrency, determinism and security**
- Smith. *Notes on Structured Concurrency, or: Go Statement Considered Harmful.* 2018
- Seastar (thread-per-core); Tokio scheduler
- FoundationDB deterministic simulation; TigerBeetle VOPR; rr
- Miller. *Robust Composition* (object capabilities, E). 2006
- Pałka, Claessen, Russo, Hughes. *Testing an Optimising Compiler by Generating Random Lambda Terms.* AST 2011
- Effect.ts (Layers, `Cause` with Fail vs Die); Solid (reactive ownership)
