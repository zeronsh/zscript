# Zlang idioms: the one way to write each thing

This is the canonical style guide, and it's short on purpose. Every construct has exactly one idiomatic form. If you are an agent writing Zlang, read this first, then use `zl check --json`, `zl sig` and `?` holes to let the compiler guide you. Print this guide with `zl idioms`.

## The loop that works

1. Write the code. Put `?` wherever you're unsure what goes there.
2. Run `zl check --json file.zl`. Each diagnostic has a stable `code`, a `message`, a `help` line, and `fixes`, which are exact text edits. Apply the fixes marked `"machine"` directly. Read the ones marked `"review"` first.
3. For any hole, the report gives the type needed, the effects available, and the values in scope that fit.
4. Run `zl sig file.zl` to see every inferred signature, including effects, without reading bodies.
5. Run `zl explain Z0301` for the idiomatic fix for any code.
6. Run `zl fix file.zl` to apply every machine-safe fix at once (constructs from other languages, idiom lints), then format.

## Values and variables

```
name = "Ada"              -- declares
name = "Grace"            -- assigns: the variable already exists
user = { name, age: 36 }  -- record literal (`name` is short for `name: name`)
user.age = 37             -- rebuilds the record; other copies are unaffected (value semantics)
xs = [1, 2, 3]
xs[0] = 10                -- same: value semantics
_ = sideEffect()          -- discard deliberately
total: Int = 0            -- an annotation, when it helps the reader (or the checker)
sum = 0                   -- an integer literal is a Float where the context needs one: sum + 2.5 is fine
sql = '''
    SELECT name FROM users
    WHERE id = ?
    '''                     -- raw string: no escapes or {interpolation}; this indentation is removed
```

Shadowing is forbidden and unused variables are errors. There is no `let`, `var` or `const`.

## Functions

```
fn area(w, h)
    w * h                   -- the last expression is the result; there is no `return`
end

fn clamp(x: Int, lo: Int, hi: Int) -> Int    -- annotations are optional
    if x < lo then lo else if x > hi then hi else x end
end

fn Point.norm(p)            -- a method on type Point, called as p.norm()
    sqrt(p.x * p.x + p.y * p.y)
end
```

Lambdas come in one form per situation:

| Situation | Write |
|---|---|
| one expression | `x => x * 2`, `(a, b) => a + b` |
| zero-argument thunk | `=> i < n` |
| field accessor | `.name` |
| multi-line body passed as the last argument | `do \|x\| ... end` |
| passing an existing function | `xs.map(show)` |

## Control flow

```
label = if n > 0 then "pos" else if n < 0 then "neg" else "zero" end

match shape with
    Circle(r) then 3.14159 * r * r
    Rect(w, h) if w == h then w * w     -- a guard: the arm applies only when it holds
    Rect(w, h) then w * h
end                                     -- must be exhaustive; `_ then ...` is the catch-all

xs.each do |x| print(x) end             -- iterate a list
for(0..n) do |i| print(i) end           -- 0, 1, ..., n-1   (0..=n includes n)
while(=> i < n) do i = i + 1 end
loop do
    if done() then break() end
end
total = 0
xs.each do |x| total = total + x end    -- blocks may update the enclosing variables

first = escape do |found|               -- early exit with a value
    xs.each do |x| if x > 10 then found(Some(x)) end end
    None
end
```

Blocks may update the enclosing variables because they only run while the enclosing function is running. A function value that is *stored* (in a variable, record, list, or by a function that keeps callbacks, such as an event registry) can't do that. Keep its state in a `Ref` instead:

```
count = Ref.new(0)
onClick = () => count.set(count.get() + 1)
```

## Collections

```
xs.len()  xs.isEmpty()  xs.get(i)        -- get returns an Option; xs[i] is a defect when out of range
xs.push(x)  xs.slice(lo, hi)  xs.reverse()  a ++ b
xs.map(f)  xs.filter(p)  xs.fold(init, (acc, x) => ...)  xs.sum()
xs.find(p)  xs.any(p)  xs.all(p)  xs.contains(v)  xs.count(p)  words.join(", ")
xs.first()  xs.last()  xs.take(n)  xs.drop(n)  xs.zip(ys)  xs.indexed()  xs.flatMap(f)
xs.sort()  xs.sortBy(p => p.age)  xs.distinct()  xs.min()  xs.max()  (0..5).toList()
s.len()  s.split(",")  s.trim()  s.upper()  s.lower()  s.chars()  s.contains("x")  s.lines()
s.startsWith("a")  s.endsWith("z")  s.indexOf("x")  s.replace("a", "b")  s.repeat(3)
"42".toInt()  "2.5".toFloat()                -- Option: parsing never throws
o.orElse(other)  o.andThen(f)  r.unwrapOr(d)  r.isOk()  r.map(f)
r.orFail()                                   -- Result to typed Fail: ! {Fail<E>}
min(a, b)  max(a, b)                         -- any ordered values
"Hello, {name}! You have {n} messages."   -- text is built by interpolation
```

A list is a value: `xs[i] = v` makes a new list, copying it. For a sequence you update by index many times (a grid, a table, undo history) use a `Vector`, whose updates share all but one path:

```
v = Vector.fromList(xs)
v[i] = v[i] + 1                              -- O(log n), not a copy
v.push(x)  v.pop()  v.get(i)  v.toList()

m = ["a": 1, "b": 2]                       -- a map literal (`[:]` is the empty one); sorted, value semantics
m["a"]  m.get("a")  m.has("a")  m.remove("a")  m.len()  m.keys()  m.values()  m.entries()
counts = counts.update(word, n => n + 1, 1)
compare(a, b)   a < b                      -- every value except functions is ordered structurally
```

## Data

```
type Shape                     -- variants
    Circle(Float)
    Rect(w: Float, h: Float)
end

type User                      -- records (structural: any record with these fields fits)
    name: String
    age: Int
end

type Point                     -- a nominal record: one constructor that names its fields
    Point(x: Float, y: Float)
end
p = Point(1.0, 2.0)            -- p.x reads a field; { ...p, x: 9.0 } and p.x = 9.0 rebuild it
                               -- (nominal: its own fn Point.show applies to print, ==, <)

type Settings                  -- fields may have defaults
    theme: String
    fontSize: Int = 14
    note: Option<String>       -- an Option field without a default starts as None
end
s = Settings({ theme: "dark" })   -- or Settings(theme: "dark"): the defaults are filled in

o.unwrapOr(default)   o.map(f)   o.isSome()     -- Option<T>: Some(x) / None
```

An *ability* names methods that several types implement; generic code calls them and the requirement is inferred:

```
type Shape
    fn area(self) -> Float
end
fn Circle.area(c) ... end               -- each variant type implements it with methods
fn total(xs: List<a>) xs.map(x => x.area()).sum() end
-- zl sig:  total : (List<a>) -> Float where a: Shape
```

Printing, `==`, `<` and sorting are derived for every type. To change them for a variant type, write its instance; it then applies everywhere:

```
fn Card.show(c) "{c.rank}{c.suit}" end           -- print, interpolation, show
fn Card.compare(a, b) a.rank - b.rank end         -- <, compare, sort, map keys (and ==)
```

## Tuples, named arguments, aliases

```
pair = (7, "item")                     -- a tuple; type (Int, String)
match pair with (n, s) then "{s}#{n}" end
Order(id: 7, item: "lamp")             -- named arguments are a trailing record
type Pair = (Int, String)              -- alias
type UserId = distinct Int             -- nominal wrapper: UserId(5); id.value() unwraps it
```

## Hot reload and state

`zl dev app.zl` reloads on save and keeps all state: fibers, `Ref`s, channels and UI cells. When a reload changes a type that live values use:

- **Add fields with a default, or as an `Option`.** Live values are migrated automatically.
- Removing, renaming or retyping a field that live values hold is refused (Z0960), and the running version continues. Write the migration explicitly. It runs when no code of the old version is active (between host events):

```
Reload.migrate(Settings) do |old|
    { theme: old.theme, fontSize: old.size }
end

Reload.migrate(Shape.Square) do |side|  -- a removed constructor: the block takes its old fields
    Rect(side, side)
end
```

UI state cells (`UiCells.cell(init)`) are found by where they are called, not by their order, so a cell behind an `if`, or a new one, never takes another's state; `UiCells.cellAt(init, "key")` names one explicitly. With `zl dev --upgrade`, fibers suspended in a loop move into the new code at the same call, so the rest of the loop runs the new version.

## Modules

```
geo = import("lib/geometry")   -- loads lib/geometry.zl relative to this file
geo.area(Circle(1.0))          -- functions and values through the alias
export({ area, bounds })       -- in a module: what `alias.name` may reach
```

Types, constructors, effects and handlers are global. Functions and values belong to their module.

## Errors

Errors are effects: `fail` raises one and `handle` recovers. Propagation is automatic and typed. There is no `?`, no `try` and no `throw`.

```
type ParseError
    Empty
    NotANumber(String)
end

fn parse(s)
    if s == "" then fail(Empty) end
    ...
end
-- zl sig:  parse : (String) -> Int ! {Fail<ParseError[Empty]>}   (exactly what it can raise)

n = handle parse(input) with
    fn Fail.raise(e) 0 end            -- the clause's value becomes the result of `handle`
end

fn loadOrGuest(id)                    -- several error types: Fail<UserError | DbError>
    handle load(id) with
        fn Fail.raise(NotFound(_)) "guest" end     -- select by constructor
        fn Fail.raise(Banned(why)) "banned: {why}" end
    end                               -- every UserError that load raises is covered, so the
end                                   -- signature drops it: loadOrGuest : (Int) -> String ! {Fail<DbError>}
```

A clause selects errors with a constructor pattern (`NotFound(id)`), a type (`e: DbError`), or a catch-all name (`e`). Errors that match no clause are forwarded to the next handler outward. Signatures track constructors: handling `NotFound` leaves `Fail<UserError[Banned]>`, and you only need clauses for what can actually be raised. Declare a set to promise no more: `-> User ! {Fail<UserError[NotFound]>}`. A catch-all over several error types receives an `Error` that supports only `show`.

Bugs are *defects*, not errors: `panic(msg)`, `assert(c)`, `assertEq(a, b)`, overflow, and out-of-range `xs[i]`. They never appear in signatures.

## Effects and handlers

An effect is an interface that is supplied by whoever calls the code. Services, dependency injection, mocking, generators, early exit and control flow are all handled this way.

```
effect Users
    find(id: Int) -> User
end

handler TestUsers: Users
    fn find(id) { name: "Ada", age: 36 } end     -- plain clause: its value returns to the caller
end

fn greet(id)
    user = Users.find(id)
    "Hello, {user.name}"
end
-- greet : (Int) -> String ! {Users}

fn main()
    print(handle greet(1) with TestUsers end)
end
```

A handler may take parameters and start with initialization statements. They run where the handler is installed, and their locals serve every operation:

```
handler Db(url: String): Store
    conn = connect(url)                 -- its effects are the installation's
    fn get(key) conn.lookup(key) end
    fn put(key, value) conn.write(key, value) end
end

handle app() with Db("mem://") end
```

A *service* handler, one whose every clause returns to the operation, is also a value. Two instances coexist, and a value captures what its operations need where it is made:

```
primary = Db(url1)
replica = Db(url2)
replica.get("k")                        -- call an operation directly
handle app() with primary end           -- or install it
```

Advanced handlers take the continuation with `with resume` and may call it zero, one or many times:

```
results = handle compute() with
    fn value(x) [x] end
    fn Choose.pick() with resume
        resume(true) ++ resume(false)
    end
end
```

Rules worth knowing:

- Effects are **lexical**. A lambda uses the handlers that are in scope where it was *written*, never the ones in scope where it is called. A helper that installs its own handler therefore can't intercept your callback's effects by accident.
- `main` and tests may perform only the runtime's root effects: `Console`, `Async` (with `Spawn` for fibers that cannot fail), and, when granted, `Fs` and `Env`. Every other effect, including `Fail`, needs a `handle`.
- To handle a callback's failures, declare them latent in the parameter's type: `fn report(body: () -> a ! {Fail<e>})`. Without the annotation, the callback's failures belong to the code that created it.
- `print(x)` is `Console.print(show(x))`.

## Flattening callbacks with `use`

When the rest of a function runs inside a callback or a handler, `use` keeps it flat. It takes the rest of the block as the callback (spec §2.4):

```
fn main()
    use handle LiveUsers, Logger          -- handle <rest> with LiveUsers Logger end
    use ensure(=> print("done"))          -- ensure(=> ...) do <rest> end
    use n, word = pairs()                 -- pairs() do |n, word| <rest> end
    print(greet(n))
end
```

Use it for scopes, cleanups, transactions and handlers. Don't use it over a loop (`use x = xs.each()`, Z0608): write the loop as a `do` block so the repeated code is visibly inside it. Inline clauses (`fn Fail.raise(e) ... end`) stay in `handle ... with ... end`.

## Concurrency

Plain calls never need `await`: a function that sleeps or waits simply suspends. Fibers run inside an `Async.scope`, which returns only when all of them have finished. If a fiber fails, the scope cancels the others and re-raises the failure with its exact type.

```
total = Async.scope do                  -- the supervisor
    a = Async.spawn do fetch(1) end     -- may fail with HttpError
    b = Async.spawn do fetch(2) end
    a.join() + b.join()                 -- join never fails: the scope re-raises
end                                     -- total : Int, and the caller sees Fail<HttpError>
results = Async.all([=> load(1), => load(2)])        -- first failure cancels the rest
page = Async.all({ users: => Users.list(), projects: => Projects.list() })
                                                     -- a record of results: page.users, page.projects
page = Async.retry(attempts: 3) do fetch(url) end    -- keeps fetch's exact error types
fastest = Async.race([=> primary(), => backup()])    -- first to finish wins
maybe = Async.timeout(500.ms(), => slowCall())            -- Some(result) or None
pages = Async.parallel(jobs, limit: 4)               -- at most 4 at once, results in order
gate = Semaphore.new(1)   gate.hold do ... end       -- mutual exclusion between fibers
Async.sleep(100.ms())   Async.now()   Async.yield()   f.cancel()   f.status()
```

- A fiber that **cannot** fail may be spawned anywhere. One that may fail needs a scope (Z0431): put `Async.scope do ... end` around the code that spawns it, or handle the failure inside the fiber.
- A helper that spawns fibers shows it in its signature: `fn startAll() -> Unit ! {Spawn<HttpError>}`. Call it inside a scope.
- Leaving a scope early (`escape`, or a failure) cancels its fibers. Nothing outlives its scope.
- Resources close themselves: a `File`, a socket, or your own type with `fn T.close(x)` closes where its owner's scope ends, on every exit (return, error, early exit, cancellation). Don't write `f.close()` at the end. Use `ensure(=> cleanup()) do ... end` for other cleanup. A resource can move into a `Ref` (`Ref.new(f)`; `old = r.swap(next)` takes it out), a channel (`ch.send(f)`; the receiver owns it), a handler (`with FileLog(File.create(p))`: the `handle` owns it), or a record you destructure (`{ file } = job`).
- Channels: `ch = Channel.new()`, `ch.send(x)` (never blocks), `ch.receive()` (waits).

For CPU-bound work over a list, use all cores: `sizes = Parallel.map(files) do |text| analyze(text) end`. The block may not perform effects or capture a `Ref` or `Channel` (it runs on another worker); results come back in order.

Scheduling is deterministic. `zl run` sleeps in real time; `zl test` uses a virtual clock that jumps to the next deadline (pass `zl run --virtual-time` for the same), so concurrent tests are fast and reproducible. When every fiber is blocked, the program stops with a deadlock defect (Z0915) that points at a waiting fiber.

## Tests

```
test("area of a circle") do
    assertEq(area(Circle(1.0)) > 3.0, true)
end
```

Run them with `zl test file.zl`, and add `--json` for machine-readable results.
