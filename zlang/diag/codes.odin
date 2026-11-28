package diag

// The diagnostic catalog. Codes are stable forever: a code is never reused for a different
// problem. `zl explain CODE` prints the entry; each one ends with the idiomatic fix.

Code_Info :: struct {
	code:    string,
	title:   string,
	explain: string,
}

CODES := [?]Code_Info {
	{"Z0101", "unexpected character", `The lexer met a character that is not part of Zlang's syntax.`},
	{"Z0102", "string literal problem", `Strings use double quotes and end on the same line. Interpolate with braces:

    name = "Ada"
    greeting = "Hello, {name}"     -- any expression works inside {...}
    braces = "use {{ and }} for literal braces"`},
	{"Z0103", "operator from another language", `Zlang spells logic with words and has no compound assignment:

    if ready and not done then ... end     -- not: && ! ||
    count = count + 1                      -- not: count += 1, count++
    a == b                                 -- not: ===`},
	{"Z0104", "comment syntax", `Comments start with -- and run to the end of the line. Doc comments use ---
and attach to the next declaration (they appear in ` + "`zl sig`" + ` output).

    --- Area of a shape.
    fn area(shape) ... end`},
	{"Z0105", "semicolon", `Newlines end expressions. There are no semicolons.`},
	{"Z0106", "integer literal out of range", `Int is a signed 64-bit integer.`},
	{"Z0107", "bad interpolation", `Only a single expression may appear inside {...} in a string.`},
	{"Z0110", "syntax error", `Every block is closed by ` + "`end`" + `:

    fn f(x)
        if x > 0 then "pos" else "non-pos" end
    end

    xs.each do |x|
        print(x)
    end

    match shape with
        Circle(r) then r
        Square(s) then s
    end`},
	{"Z0111", "construct from another language", `Zlang has a deliberately small core (12 keywords). The idiomatic forms:

    x = 1                         -- declare (no let/var/const); assigning again updates it
    fn add(a, b) a + b end        -- functions; the last expression is the result (no return)
    escape do |ret| ... ret(v) ... end   -- early exit
    xs.each do |x| ... end        -- iterate a list (no for-in)
    for(0..n) do |i| ... end      -- numeric loop
    while(=> i < n) do ... end    -- while loop (library function)
    loop do ... break() ... end   -- infinite loop
    match v with A then ... B then ... end   -- (no switch)
    fail(MyError)                 -- raise (no throw)
    handle f() with fn Fail.raise(e) ... end end   -- recover (no try/catch)
    None / Some(x)                -- absence (no null/nil)
    type User name: String end    -- data (no class/struct)
    fn User.greet(u) ... end      -- methods
    plain calls                   -- no async/await: suspension is transparent
                                  -- (Async.spawn for concurrency is planned, not yet in the runtime)`},
	{"Z0112", "braces as blocks", `Braces only build records: { name: "Ada", age: 36 }. Blocks run until ` + "`end`" + `.`},
	{"Z0115", "statement at top level", `Top level holds declarations: fn, type, effect, handler, tests, and pure
bindings (name = value). Put program logic in fn main():

    fn main()
        print("hello")
    end`},
	{"Z0116", "(retired) type aliases unsupported", `Retired: type aliases are supported (type Id = Int, type Id = distinct Int).`},
	{"Z0117", "record and variant mixed", `A type is either a record (fields) or a variant (constructors). For a
variant with named data, give the constructor a record: Circle({ radius: Float }).`},
	{"Z0118", "invalid assignment target", `Assignable: a variable (x = v), a field path (user.name = v) or a list
element (xs[i] = v). Field and index assignment rebuild the value (value semantics).`},
	{"Z0119", "chained comparison", `Write a < b and b < c.`},
	{"Z0120", "positional argument after named ones", `Named arguments are a trailing record and come last:

    ui.column(items, gap: 12, fill: true)     -- means ui.column(items, { gap: 12, fill: true })`},
	{"Z0121", "(retired) tuples unsupported", `Retired: tuples are supported: (a, b), patterns (x, y), types (Int, String).`},
	{"Z0122", "spread position", `The spread comes first: { ...base, field: value }.`},
	{"Z0123", "handler clause missing end", `A clause whose body runs onto more lines is closed by end. A clause on one line, like a
match arm, needs none (an end there is also fine):

    handle load() with
        fn Fail.raise(NotFound(id)) "missing {id}"
        fn Fail.raise(e)
            log(e)
            "failed: {e}"
        end
    end`},
	{"Z0124", "do after a function header", `A function or clause body follows its header directly; do only starts a block
argument to a call:

    fn double(x)
        x * 2
    end

    xs.each do |x|
        print(x)
    end`},
	{"Z0125", "malformed migration", `A migration says how live values of a record type change on reload (spec §11.4):

    Reload.migrate(Settings) do |old|
        { theme: old.theme, fontSize: old.size, animations: true }
    end

old has the shape the running program holds; the block returns the new type.
For a variant, name the old constructor; the block takes its fields:

    Reload.migrate(Shape.Square) do |side|
        Rect(side, side)
    end`},
	{"Z0201", "unknown name", `The name is not a local variable, parameter, or top-level function/value.
Check spelling; locals must be assigned before use. Printing is print(x).`},
	{"Z0202", "unknown or misused capitalized name", `Capitalized names are types, constructors, effects and handlers.
Values are built with constructors (Some(1), Circle(2.0)); effects are used
through their operations (Console.print("hi")).`},
	{"Z0203", "unknown effect, operation or handler", `Effects are declared with ` + "`effect`" + ` and used as Effect.op(args).
Handlers are declared with ` + "`handler Name: Effect ... end`" + ` and installed with
handle expr with Name end.`},
	{"Z0204", "shadowing", `Zlang forbids shadowing: a name means one variable in a scope. Inside a
block, ` + "`x = ...`" + ` assigns the existing x; parameters and pattern variables must use
new names.`},
	{"Z0205", "unused variable", `Unused variables are errors because a misspelled assignment would
otherwise silently declare a new variable. Remove it, or name it _x / _ to
discard deliberately.`},
	{"Z0206", "duplicate declaration", `Each top-level name, constructor and operation is declared once.`},
	{"Z0207", "type annotation problem", `Annotations: Int Float Bool String Unit List<T> Option<T>, records
{ name: String }, functions (Int, Int) -> Int ! {Console}, lowercase type
variables (a, b). Effects only appear after ! in function types.`},
	{"Z0208", "no such field or method", `x.f(...) resolves to: a function-valued field f; a method fn Type.f; or a
function f(x, ...). ` + "`zl sig`" + ` lists every method of a type.`},
	{"Z0210", "ambiguous method", `Several types define this method and the receiver's type is not known at this
point. Annotate the parameter or binding: fn total(xs: List<Int>) ... end.`},
	{"Z0209", "method without receiver", `A method's first parameter is the value: fn Point.norm(p) ... end, called p.norm().`},
	{"Z0211", "ambiguous constructor", `Several types declare a constructor with this name, and nothing here says
which one is meant. A constructor belongs to its type, so qualify it:
    fail(NetError.Timeout(ms))
    fn Fail.raise(DbError.Timeout(ms)) "db timed out" end
A bare name is fine when it is unique, when the expected type decides it
(e: DbError = Timeout(5), a pattern against a known scrutinee), or when the
current file declares it.`},
	{"Z0212", "ambiguous type name", `Several imported modules declare a type with this name, and this file declares
none, so the bare name could mean either. A type belongs to its module: qualify it
through the import's alias:
    net = import("lib/net")
    fn retry(e: net.Error) -> Bool ... end
A bare name is fine when only one module declares it, or when this file declares
its own type with that name (the file's own type wins).`},
	{"Z0447", "use of a moved resource", `A resource (a File, or a value holding one) has one owner. Returning it,
storing it, binding it to another name or passing it to a function that keeps it
moves it, and the old name can't be used afterwards:
    f = File.open(path)
    line = f.readLine()     -- lend it first
    archive(f)              -- then move it`},
	{"Z0448", "resource moved from where it is not owned", `Only the owner of a resource may move it. A block passed to a loop may run
many times, so it can't move what it captures; a pattern binder or a lambda
parameter is lent; a field can't be moved out on its own. Use the resource where
it is lent, and move whole values from the scope that owns them. To take a field,
destructure the owner, naming its other resource fields too:
    { file, log } = job     -- not f = job.file`},
	{"Z0449", "resource copied or dropped", `This code would copy a resource or drop it without closing: a generic function
that duplicates or ignores its argument, indexing (which copies), a handler
argument, Ref.get or Ref.set, or a closure that outlives the owner. Keep the
resource with its owner and pass what you read from it:
    lines = readAll(f)      -- not keepForLater(f)
A Ref or a channel owns what is moved into it: take a Ref's resource out with
    old = current.swap(next)   -- not current.get()
and a channel's with receive or each, which hand it to the receiver.
A fiber may borrow it when it is spawned into an Async.scope inside the owner's
scope, because the scope waits for it before the owner closes anything:
    Async.scope do Async.spawn do c.write(data) end end`},
	{"Z0450", "resource never closed", `Nothing owns this resource, so nothing would close it: a value made and not
bound, or a pattern that matches part of a value with _. Bind it to a name, and
its scope closes it on every exit path:
    f = File.open(path)
    print(f.readLine())`},
	{"Z0451", "resource name reassigned", `A name that holds a resource owns it for its whole scope; reassigning would
lose track of what to close. Use a new name:
    first = File.open(a)
    second = File.open(b)`},
	{"Z0452", "forged resource", `Resource values (File) wrap handles that only the runtime creates. Their
constructors can't be used or matched in user code. Use the API instead:
    f = File.open(path)`},
	{"Z0126", "invalid escape", `String escapes: \n \t \r \0 \\ \" \{ \} \$ and \u{1F600} (one to six hex
digits). \{ writes a literal brace, since { starts an interpolation; \$ a dollar
sign before one ("\${price}"). Raw strings
'''...''' take no escapes at all.
    "path: C:\\temp"     "set: \{1, 2\}"     "smile: \u{1F600}"`},
	{"Z0127", "invalid format specification", `A hole may end with :spec, as in Python and Rust (spec §2.8):
[[fill]align][+][0][width][.precision][kind]. align is < > ^; kind is x X b o
(integers), e (floats) or ? (debug: strings quoted). Precision means decimal
places for a Float and maximum length for a String.
    "{price:.2}"   "{name:<12}"   "{id:08x}"   "{ratio:+.3e}"   "{s:?}"`},
	{"Z0128", "use without a body", `use takes the rest of its block as the callback's body (spec §2.4), so it
must be followed by code in the same block:
    fn run(path)
        use f = withFile(path)
        f.readLine()
    end
With nothing after it, call the function directly: withFile(path) do |f| ... end.`},
	{"Z0129", "map literal in braces", `A map literal is written with brackets: ["ann": 3, "bob": 9], and [:] is the
empty map. Braces hold a record, whose field names are unquoted: { name: "Ada", age: 36 }.
A key may be any expression: [user.id: user].`},
	{"Z0130", "foreign type syntax", `Zlang's types have their own names: String, Int, Float, Bool, () for no value,
List<T>, Map<K, V>, Set<T>. A list type is List<Todo>, not Todo[]. A lowercase name
in a type is a type variable (fn first(xs: List<a>) -> a), so string would mean
"any type" there; the fix writes the Zlang name.`},
	{"Z0131", "test without narrowing", `Comparing an Option with None doesn't change its type: after if user != None, user
is still an Option<User>. A match rebinds the name to the value inside (refinement):
    match user with
        Some(user) then print(user.name)
        None then ()
    end`},
	{"Z0132", "class", `Zlang has no classes. The data is a record type, a constructor builds it, and
methods are functions of the type, called on a value:
    type Point = { x: Float, y: Float }
    fn Point.new(x: Float, y: Float) -> Point { x, y } end
    fn Point.norm(self) sqrt(self.x * self.x + self.y * self.y) end
    p = Point.new(3.0, 4.0)
    print(p.norm())
fn T.show(self) is how a value prints (Python's __str__). There is no inheritance:
share behaviour through functions or an ability.`},
	{"Z0133", "method changes self", `Zlang values don't change in place: a method that would assign self.f returns
the new value instead, and the caller keeps it.
    fn Account.deposit(self, amount: Int) -> Account
        { ...self, balance: self.balance + amount }
    end
    acct = acct.deposit(50)
Shared, mutable state that many parts of a program change lives in a Ref.`},
	{"Z0134", "`${...}` interpolation", `Zlang interpolates with braces alone: "total: {n}". A $ before the brace is
Kotlin's, Dart's or the shell's spelling (and JavaScript's, in a template
literal); in Zlang it is an ordinary character and would be printed, so the
source must say which is meant:
    "total: {n}"        -- interpolate n
    "price: \${cents}"  -- a dollar sign, then cents: "price: $5"`},
	{"Z0454", "resource across a multi-shot operation", `A handler clause that resumes its continuation twice runs the rest of the code twice, so a
resource open across the operation would be used, and closed, twice. An owned resource may
not be in scope across an operation (or a call that performs one) of an effect that some
handler resumes more than once, or lets its continuation escape:

    effect Choose
        flip() -> Bool
    end
    f = File.open("log.txt")
    b = Choose.flip()          -- Z0454 when a handler does resume(true) ++ resume(false)

Open the file inside the part that runs per choice, or close it before the operation.`},
	{"Z0455", "resource opened in a handler's initialization", `A handler instance lives exactly as long as the handle that installs it, and
that handle owns the instance's resources: take the resource as a parameter, and
open it where the handler is installed. Passed in place, it closes when the handle
ends, on every exit path:

    handler FileLog(out: File): Log
        fn Log.line(text) writeText(out, "{text}\n")
    end

    handle run() with FileLog(File.create("app.log")) end`},
	{"Z0453", "main returns a value", `main returns Unit, or an Int that becomes the process's exit status (spec
§20.1). It may also raise: an error that reaches the top is printed to stderr
and the exit status is 1.
    fn main()
        report = summarize(Fs.read("data.csv"))
        print(report)
    end`},
	{"Z0216", "invalid regular expression", `Regex.new compiles its pattern at compile time (spec §20.3). Zlang regexes use
RE2 syntax and match in time linear in the input, so backreferences (\1) and
lookaround ((?=...), (?<=...)) are not available. Escape a literal metacharacter
with a backslash; inside a Zlang string the backslash itself is written \\:
    Regex.new("\\d+\\.\\d+")`},
	{"Z0217", "Regex.new without a literal", `Regex.new checks its pattern at compile time, so it takes a string literal.
For a pattern built at run time, use Regex.parse, which raises Fail<RegexError>:
    re = Regex.parse(userPattern)`},
	{"Z0218", "type can't be decoded", `Json.decode and Args.parse build a value of the type the call is expected to
produce (spec §20.3), so that type must be known where the call is and must be
data: records, variants, numbers, strings, booleans, lists, string-keyed maps,
options, tuples and Bytes. Annotate the binding:
    user: User = Json.decode(body)
    opts: Opts = Args.parse()`},
	{"Z0219", "invalid operator method", `An arithmetic operator on a type calls its method (spec §3.8): + is T.add,
- is T.sub, * is T.mul, / is T.div, % is T.rem, prefix - is T.neg. The method
takes the type (two of them, or one for neg), returns it, and performs no
effects:
    fn Vec2.add(a, b: Vec2) -> Vec2
        match a with
            V(x1, y1) then match b with V(x2, y2) then V(x1 + x2, y1 + y2) end
        end
    end`},
	{"Z0230", "no such module member", `The module has no top-level function or value with this name. ` + "`zl sig module.zl`" + ` lists them.`},
	{"Z0231", "not exported", `When a module has export({ ... }), only the listed names are visible as alias.name.
Add the name to the export list, or use what the module exports.`},
	{"Z0232", "invalid export", `List names in a record: export({ area, bounds, pi }).`},
	{"Z0233", "import cycle", `Two modules import each other. Move the declarations both need into a third
module that both import.`},
	{"Z0234", "module not found", `import("path") resolves relative to the importing file and adds .zl:

    geo = import("lib/geometry")      -- loads lib/geometry.zl next to this file
    geo.area(shape)                   -- functions and values via the alias
    Circle(1.0)                       -- types, constructors, effects are global`},
	{"Z0235", "invalid package manifest", `package.zl is one export of a record of literal strings and records (it is
read from its syntax; nothing in it runs):
    export({
        name: "app",
        version: "0.1.0",
        deps: {
            http: { url: "https://example.org/http-0.4.tar.gz", hash: "sha256-..." },
            shared: { path: "../shared" },
        },
    })`},
	{"Z0236", "dependency not fetched", `The import names a url dependency of the package, but its archive is not in the
cache (~/.cache/zl/pkg, or $ZL_CACHE). Run:
    zl fetch
which downloads every dependency in package.zl, transitively, and checks each
one against its pinned hash.`},
	{"Z0237", "dependency hash mismatch", `The archive downloaded for a dependency does not have the SHA-256 that
package.zl pins, so it is not the code that was reviewed. zl refuses it. If the
change is expected (a new release at the same URL), re-add it:
    zl add https://example.org/http-0.5.tar.gz`},
	{"Z0238", "embed takes a literal path", `embed(path) reads the file when the program is compiled, so the path must be a
string literal, relative to the source file:
    logo = embed("assets/logo.png")
To read a file while the program runs, use Fs.readBytes(path) (it needs Fs).`},
	{"Z0239", "embedded file not found", `embed(path) could not read the file. The path is relative to the source file that
calls embed, not to the working directory:
    icon = embed("../assets/icon.png")`},
	{"Z0241", "native library not loaded", `--allow +Native:path names a library zl could not use. A native extension is a
shared library that exports two C functions (include/zlang.h):
    const char *zl_native_effect(void);  // its descriptor: one effect declaration
    zl_value zl_native_op(void *ctx, const char *op, const zl_value *args, int32_t n);
Check the path (relative to the working directory) and that both are exported.`},
	{"Z0301", "type mismatch", `The value's type is not the type required here. Numbers never convert
implicitly (n.toFloat(), x.toInt()); text is built with interpolation
("{n} items"); Option values are unwrapped with match or .unwrapOr(default).`},
	{"Z0303", "wrong number of arguments", `Check the signature with ` + "`zl sig`" + `.`},
	{"Z0304", "record field problem", `Record literals list each field once: { name: "Ada", age: 36 }; update with
{ ...user, age: 37 } or user.age = 37.`},
	{"Z0305", "operator on the wrong type", `+ - * / % work on Int or Float (both sides the same type); ++ concatenates
strings or lists; < <= > >= compare Int, Float or String.`},
	{"Z0306", "if without else used as a value", `An if without else evaluates to (). To produce a value, add else:

    label = if n > 0 then "positive" else "non-positive" end`},
	{"Z0309", "unknown field in a typed record", `Settings({ ... }) builds a Settings; every field must be one the type declares.
zl sig and zl type show a type's fields.`},
	{"Z0310", "missing fields without defaults", `Settings({ ... }) fills in the fields that have defaults (fontSize: Int = 14);
the others must be given:

    type Settings
        theme: String
        fontSize: Int = 14
    end

    s = Settings({ theme: "dark" })     -- fontSize is 14
    s = Settings(theme: "dark")         -- the same, with named arguments`},
	{"Z0307", "non-exhaustive match", `Every possible value must match some arm. Add the missing case reported in
the message, or end with a catch-all ` + "`_ then ...`" + ` arm.`},
	{"Z0312", "update dropped", `Values are immutable: xs.push(x), m.set(k, v) and s.upper() return a new value and leave
the variable as it was. A statement that drops that value changes nothing, so it is an error.
A variable changes by assignment:

    xs = xs.push(4)
    counts[word] = n        -- the same as counts = counts.set(word, n)`},
	{"Z0242", "row combinator needs a block and known fields", `Row.map and Row.fold run their block at each field's own type, so the block is written at
the call and the record's fields must be known there:

    sizes = Row.map({ names: names, ages: ages }, xs => xs.len())   -- { ages: Int, names: Int }
    total = Row.fold(counts, 0, (n, x) => n + x.len())

A function value has a single type, so it can't serve every field.`},
	{"Z0243", "package signature does not verify", `The manifest pins the publisher's key for this dependency, and the archive's
signature (the file at the url plus .sig) is missing or wasn't made with that
key: the archive may not be the publisher's. Publishers sign with
    zl key new release.key          -- prints the public key, ed25519-…
    zl sign app-1.0.tar.gz --key release.key
and a dependency pins the key with zl add <url> --key ed25519-…`},
	{"Z0244", "package content changed since first use", `This url served different content when it was first fetched on this machine
(the cache's first-use log). An archive at a fixed url shouldn't change, so this
is refused unless the change is expected (a re-released version):
    zl add <url> --accept-new`},
	{"Z0313", "binding pattern can fail", `A pattern on the left of ` + "`=`" + ` takes a value apart, so it must match every value of
its type. Tuples and records always do; a constructor of a type with several does not:

    (total, count) = stats(xs)        -- fine: a pair is always a pair
    Some(user) = find(id)             -- Z0313: find may return None

    match find(id) with
        Some(user) then greet(user)
        None then print("unknown")
    end`},
	{"Z0308", "unreachable arm", `An earlier arm already matches everything this arm would.`},
	{"Z0311", "or-pattern alternatives bind different names", `In ` + "`A | B then body`" + `, the body runs after whichever alternative matched, so every
alternative must bind the same names, at the same types:

    match shape with
        Circle(r) | Square(r) then r * 2.0
        Rect(w, _) then w
    end

Replace a name with ` + "`_`" + ` where it isn't needed.`},
	{"Z0401", "unhandled effect", `Effects bubble up to the caller until a handler handles them. ` + "`main`" + ` and tests may
only perform effects the runtime provides (Console). Handle the rest:

    fn main()
        result = handle parse(input) with
            fn Fail.raise(e) default end     -- recover: becomes the handle's value
        end
        print(result)
    end`},
	{"Z0402", "impure top-level binding", `Top-level values are evaluated at build time and must be pure. Do work in fn main().`},
	{"Z0403", "invalid handler clause", `Inline clauses name their effect: fn Fail.raise(e) ... end. A ` + "`value`" + ` clause
(fn value(x) ... end) transforms the handled expression's normal result.`},
	{"Z0404", "effect not allowed here", `The function's annotation (or context) does not allow this effect. Remove the
annotation to let it be inferred, or add the effect to the ! {...} list.`},
	{"Z0405", "incomplete handler", `A handler implements every operation of its effect. The fix inserts stubs
whose bodies are typed holes (?) — fill each in; ` + "`zl check`" + ` reports the type each needs.`},
	{"Z0406", "conflicting handlers", `One handle lists one handler per effect. To layer two handlers for the same
effect, nest handle expressions so the order is explicit.`},
	{"Z0411", "error type unknown where it is raised", `Errors are typed by their declaration. Raise a constructor so the type is
visible, e.g. fail(NotFound(id)), or annotate the variable holding the error.`},
	{"Z0412", "clause handles an error that is never raised", `The handled expression cannot raise this error type, so the clause never runs.
The note lists what it does raise. Remove the clause or handle the right type.`},
	{"Z0413", "invalid Fail clause pattern", `A Fail.raise clause selects errors by type:

    fn Fail.raise(NotFound(id)) ... end     -- one constructor
    fn Fail.raise(e: DbError) ... end       -- any DbError
    fn Fail.raise(e) ... end                -- anything (e: Error when several types are raised)

Handling every constructor of a type removes it from the signature; the rest is forwarded.`},
	{"Z0420", "escaping closure assigns a captured variable", `A function value that is stored, returned or packed into data may outlive the
variables it captures, so it cannot reassign them. Blocks passed to functions that
only call them (each, map, loop, ...) may. For shared mutable state use a Ref:

    count = Ref.new(0)
    onClick = () => count.set(count.get() + 1)`},
	{"Z0421", "stored callback uses a scoped handler", `A callback that is stored (or passed to a function that stores it) runs later,
after the handle expression has finished. Handlers that abort (Fail, Escape, Break)
or resume continuations live on the stack, so the callback cannot use them. Handle
the effect inside the callback:

    ui.button("Save", () => handle save() with fn Fail.raise(e) report(e) end end)

Service handlers (plain fn clauses) and runtime effects such as Console may be
captured freely.`},
	{"Z0422", "captured variable reassigned", `A function value that escapes keeps the value a variable had when the function
was created. Reassigning the variable afterwards would not be seen, so it is an
error. Share changing state through a Ref:

    count = Ref.new(0)
    get = () => count.get()
    count.set(5)          -- get() now returns 5`},
	{"Z0430", "capability not granted", `zl run --allow A,B runs a program only if every root effect main performs is in
the list. The check is static (effects are exact), so nothing executes when it fails.
Grant the effect or remove the code that needs it; zl sig shows which functions use it.`},
	{"Z0431", "fallible fiber without a supervisor", `A fiber whose block may fail needs an Async.scope: when the fiber fails, the scope
cancels the other fibers started in it and re-raises the failure with its precise
type (spec §6.2). The program's root has no one to re-raise to.

    Async.scope do
        a = Async.spawn do fetch(1) end
        b = Async.spawn do fetch(2) end
        a.join() + b.join()
    end

Or handle the failure inside the fiber:
    Async.spawn do handle fetch(1) with fn Fail.raise(e) 0 end end end`},
	{"Z0432", "handler that can't be a value", `Only service handlers are values: every clause returns to the operation (no
'with resume', no aborting operation, no value clause, no patterns). A value may
be stored and outlive the place it was made; control flow can't.

    db = Postgres(url)              -- a service handler: fine
    handle app() with db end
    handle app() with Retry(3) end  -- a control handler: install it where it is used`},
	{"Z0433", "not a handler value", `A lowercase name in 'handle ... with' must hold a handler value made from a
service handler (db = Postgres(url)). List a handler by its capitalized name:
'handle app() with LiveUsers end'.`},
	{"Z0434", "instance with the wrong type", `fn T.show(self) -> String, fn T.compare(a, b) -> Int and fn T.eq(a, b) -> Bool on
a variant type are its Show, Ord and Eq instances: print, interpolation, ==, <,
compare and sorting call them implicitly, so they must have exactly these types and
perform no effects.

    fn Coin.show(c)
        match c with
            Penny then "1c"
            Dime then "10c"
        end
    end`},
	{"Z0435", "instance on a structural record", `Record types are structural: a record value carries no type at run time, so print,
== and < can't know it is a Money and use the derived behaviour. Call the function
explicitly (m.show()), or make the type nominal so the instance applies everywhere:

    type Money
        Money(cents: Int)
    end`},
	{"Z0437", "malformed ability", `An ability is a type whose body is method signatures; each takes self first and
declares the types of its other parameters:

    type Shape
        fn area(self) -> Float
        fn scale(self, by: Float) -> Shape
    end`},
	{"Z0438", "type does not implement an ability", `A value whose type is only known to have an ability (s.area() in a generic
function) was given a type that lacks it. Implement every method on the type:

    fn Circle.area(c) ... end

Only variant and built-in types can implement abilities: a record value carries no
type at run time. Wrap a record in a variant: type Box  Box(...) end.`},
	{"Z0439", "undetermined ability type", `An ability method is called on a value whose type is never fixed, so there is no
way to choose the implementation. Annotate the value where it is introduced.`},
	{"Z0440", "ability used as a type", `Abilities constrain types; they are not types themselves. Write a type variable
and let inference add the requirement: fn report(s: a) ... s.area() ... end gives
report : (a) -> String where a: Shape.`},
	{"Z0441", "attribute not supported", `Attributes request guarantees that the compiler proves (spec §2.1): #tail and
#inline_blocks. They never change meaning, so removing one leaves the program the same.`},
	{"Z0442", "#tail: recursive call not in tail position", `#tail asks for proof that every call of the function to itself is its last action,
so recursion runs in constant stack. Pass the pending work in an accumulator:

    #tail
    fn sum(xs, acc)
        match xs with
            [] then acc
            [x, ...rest] then sum(rest, acc + x)
        end
    end`},
	{"Z0443", "#inline_blocks: loop can't be inlined", `#inline_blocks asks for proof that every loop with a literal block compiles to a
jump loop (spec §8.5). A break() or continue() for the loop inside a nested function
(a lambda or local fn) keeps it an effect. Move it into the loop's own block.`},
	{"Z0444", "unused handler", `A handler in a 'with' list whose effect the handled code never performs (and no
other handler in the list needs) does nothing; remove it. If the code calls a
function parameter, that function's effects belong to whoever created it, unless
the parameter's type declares them latent: body: () -> a ! {Fail<e>}.`},
	{"Z0445", "handlers that need each other", `Two handlers in one 'with' list each perform the other's effect, so their
operations would call each other forever. One of them must get what it needs from
outside: nest the handles so the dependency points outward.`},
	{"Z0446", "parallel block is not Send", `Parallel.map runs its block on other workers, each with its own heap and no
handlers. So the block may not perform effects, and may capture only immutable
values: no Ref, Channel, Fiber or function value. Compute in the block; do effects on
the results afterwards.

    sizes = Parallel.map(files) do |text| text.lines().len() end
    print(sizes.sum())`},
	{"Z0940", "host call refused (embedding)", `zl_call checks arguments against the function's inferred parameter types before
running anything: the host boundary is typed (spec §12.2). Pass the right zl_value tag,
or check the signature with zl sig.`},
	{"Z0607", "dbg left in code", `dbg(e) prints where it is, the expression and its value to standard error,
and returns the value (spec §20.5). It is for a debugging session; the fix
removes the wrapper and keeps the expression:
    total = dbg(price * count)   ->   total = price * count`},
	{"Z0608", "use over a loop", `use x = xs.each() makes the rest of the block a loop body, which flat code hides.
Write the loop as a visible block:
    xs.each do |x|
        ...
    end`},
	{"Z0609", "tuple field by its internal name", `A tuple (a, b) is the record { _0: a, _1: b }; its fields are written by number:
    pair = (1, "one")
    print(pair.0)      -- not pair._0`},
	{"Z0601", "redundant boolean comparison", `Write cond, not cond == true; write not cond, not cond == false.`},
	{"Z0602", "negated comparison", `Write a != b instead of not (a == b).`},
	{"Z0603", "if returning its condition", `if c then true else false end is just c.`},
	{"Z0604", "internal builtin called directly", `list_*, str_* and to_* builtins exist for the prelude. Use the method:
xs.len(), s.split(","), n.toFloat().`},
	{"Z0605", "fold that is a sum", `xs.fold(0, (a, b) => a + b) is xs.sum().`},
	{"Z0606", "match that is unwrapOr", `match o with Some(x) then x None then d end is o.unwrapOr(d).`},
	{"Z0950", "invalid ZBC image", `The bytecode image is malformed or failed verification (every operand of every
instruction is range-checked before anything runs). Rebuild it with zl build.`},
	{"Z0951", "image used a value as the wrong kind", `The image's code used a value as another kind (a number as a record, a list
as a function), or read a field or element past what a value holds. Code the
compiler writes never does: the image was corrupted or forged. The runtime
checks the kind at every access, so nothing was read as the wrong kind, and the
program stopped. Rebuild the image from source with zl build:

    zl build app.zl -o app.zbc`},
	{"Z0952", "this library loads images only", `libzlrt is the runtime without the compiler: it loads programs compiled ahead
of time, not source. Build an image and load that, or link libzl, which compiles:

    zl build app.zl -o app.zbc      -- then zl_load_image(vm, data, n)`},
	{"Z0960", "reload refused: live state", `A reload changed a type in a way that would silently destroy or misread values
the running program still holds (spec §11.4). Nothing was published; the running
version continues. Automatic: fields added with a default or an Option type, and new
constructors. Refused while live values are affected: removed or retyped fields,
removed or changed constructors. Add a default, make the field an Option, or restart:

    type Settings
        theme: String
        fontSize: Int = 14      -- live Settings get fontSize = 14 on reload
    end`},
	{"Z0501", "typed hole", `? (or ?name) is a hole: a placeholder the compiler type-checks around. It
reports the type needed, the effects available, and values in scope that fit.
Programs with holes still compile; reaching a hole at run time is a defect.`},
	{"Z0901", "integer overflow (defect)", `Int arithmetic traps on overflow. Use +% -% *% for wrapping arithmetic.`},
	{"Z0902", "division by zero (defect)", `Check the divisor first, or handle the case explicitly.`},
	{"Z0903", "index out of bounds (defect)", `xs[i] requires 0 <= i < xs.len(). Use xs.get(i), which returns an Option.`},
	{"Z0904", "panic (defect)", `panic(msg) aborts the program: it marks a bug, not an expected error. Use
fail(error) for errors callers should handle.`},
	{"Z0905", "assertion failed (defect)", `assert(cond) or assertEq(actual, expected) failed.`},
	{"Z0906", "reached a hole (defect)", `Execution reached a ? placeholder. Fill it in.`},
	{"Z0907", "effect performed outside its handler", `A control effect (one that aborts or captures the continuation) was performed
after its handle expression finished, e.g. from a stored callback.`},
	{"Z0908", "out of fuel", `The program exceeded the --fuel step budget given to zl run.`},
	{"Z0909", "no match arm", `A value matched no arm. This indicates a value from an older code generation.`},
	{"Z0910", "missing entry point", `zl run calls fn main().`},
	{"Z0912", "stack overflow (defect)", `Recursion went too deep for the register stack. Calls in tail position never
grow the stack; make the recursive call the last thing the function does, or loop
with for/while/each.`},
	{"Z0913", "self-dependent top-level value", `A top-level value refers to itself while being computed. Compute it in a function.`},
	{"Z0914", "joined a cancelled or failed fiber (defect)", `fiber.join() on a cancelled fiber has no result. Check fiber.status() first, or
don't cancel fibers you still need. A fiber that failed handed its failure to its
Async.scope, which re-raises it; joining it from outside that scope is this defect.`},
	{"Z0916", "fiber started in a finished scope (defect)", `Async.spawn inside a scope's block uses that scope's Spawn capability. A closure
that captured it and runs after the scope returned has no supervisor left, so
starting a fiber through it is a defect. Spawn from code that runs inside the scope,
or open a longer-lived scope around both.`},
	{"Z0915", "deadlock (defect)", `Every fiber is waiting (join, receive, or a scope) and nothing can wake any of
them. The report points at one waiting fiber. Typical causes: receiving from a
channel nobody sends to, or two fibers joining each other.`},
	{"Z0917", "no ability implementation (defect)", `An ability method was called on a value whose type has no implementation. The
checker prevents this for well-typed programs; it can happen with a value from an
older code generation after a reload removed the implementation.`},
	{"Z0918", "cleanup or instance waited (defect)", `An ensure cleanup, or a hand-written show/compare/eq, tried to wait (Async.sleep,
join, receive). They run to completion inside whatever is happening (an unwind, a
print), so they can't suspend. Do the waiting before or after.`},
	{"Z0919", "replay diverged (defect)", `zl run --replay trace.jsonl feeds the program the inputs (Fs, Env, host effects)
recorded by zl run --trace. This run asked for a different input than the recording
has at that point: the code or its inputs changed. The message names the first
divergent event; that is where the behaviour changed.`},
	{"Z0920", "memory budget exceeded (defect)", `zl run --max-memory N (or a host's budget) caps the memory that survives a
collection. The program kept more live data than that. Together with --fuel and
--allow, a budget lets untrusted code run safely (spec §12.4).`},
	{"Z0922", "shift amount out of range (defect)", `A shift moves bits by 0 to 63 places. A negative amount, or one of 64 or more,
is a defect rather than an implementation-defined result (C's undefined
behaviour). Mask the amount if it may be large, or rotate:
    x << (k & 63)
    x.rotateLeft(k)`},
	{"Z0924", "invalid format specification (defect)", `value.format(spec) received a spec computed at run time that is not valid for
the value (spec §2.8). Specs written in an interpolation are checked at compile
time (Z0127); prefer them:
    "{price:.2}"   "{n:>8}"   "{id:08x}"`},
	{"Z0923", "exit status out of range (defect)", `main returned an Int outside 0 to 255, which no operating system can report
(spec §20.1). Return 0 for success and a small positive number for failure:
    fn main()
        if ok then 0 else 1 end
    end`},
	{"Z0926", "byte out of range (defect)", `Bytes.fromList takes values 0 to 255. Mask a larger value first:
    Bytes.fromList(xs.map(x => x & 0xff))`},
	{"Z0927", "function in JSON (defect)", `Json.encode works on data: records, lists, maps, variants, strings, numbers,
booleans, options and bytes. A function value has no JSON form. Encode the data
the function would produce instead.`},
	{"Z0928", "invalid regular expression (defect)", `A Regex was built around an invalid pattern without going through Regex.new
(checked at compile time) or Regex.parse (which raises). This is a bug in the
runtime or a host binding; please report it.`},
	{"Z0927", "function in JSON (defect)", `Json.encode works on data: records, lists, maps, variants, strings, numbers,
booleans, options and bytes. A function value has no JSON form. Encode the data
the function would produce instead.`},
	{"Z0925", "send on a closed channel (defect)", `A closed channel accepts no more items (spec §20.2): whoever closes it must be
the last sender. Close it after the producers finish, typically when their
scope ends:
    Async.scope do
        producers.each do |p| Async.spawn(=> p.run(ch)) end
    end
    ch.close()`},
	{"Z0929", "receive on a closed channel (defect)", `receive() waits for an item, and a closed, empty channel will never have one.
Consume with next(), which returns None at the end, or with each:
    ch.each do |item| handle(item) end`},
	{"Z0930", "bounded channel capacity (defect)", `Channel.bounded(n) holds up to n items before send waits, so n can't be
negative. Channel.bounded(0) holds none (each send waits for its receiver, a
rendezvous); Channel.new() is unbounded.`},
	{"Z0921", "file used after close (defect)", `The checker proves that a File is used only while its owner holds it and is
closed exactly once (spec §6.5). This defect is the run-time backstop for what
that proof does not cover yet: a file captured by a first-class closure or a
spawned fiber that runs after the owning scope ended. Keep such work inside the
scope that opened the file:
    f = File.open(path)
    lines = readAll(f)          -- not Async.spawn(() => readAll(f))`},
	{"Z0911", "internal evaluator error", `This is a bug in the T0 evaluator; please report it with the program.`},
}

lookup_code :: proc(code: string) -> (Code_Info, bool) {
	for c in CODES do if c.code == code do return c, true
	return {}, false
}
