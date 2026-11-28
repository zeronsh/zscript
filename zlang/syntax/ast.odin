package syntax

import "../diag"

// Bootstrap AST. The production front end (spec §7.3) uses a flat post-order node array;
// this pointer tree exists to validate semantics end to end through the T0 oracle, and
// is deliberately simple. Fields marked (checker) are filled during inference.

Type_Id :: u32

Expr :: struct {
	span: Span,
	v:    Expr_V,
	ty:   Type_Id, // (checker)
}

Expr_V :: union {
	Ident_E,
	Int_E,
	Float_E,
	Str_E,
	Interp_E,
	Bool_E,
	Unit_E,
	List_E,
	Record_E,
	Field_E,
	Index_E,
	Call_E,
	Lambda_E,
	Binary_E,
	Unary_E,
	If_E,
	Match_E,
	Block_E,
	Handle_E,
	Hole_E,
}

Ident_E :: struct {
	name: string,
	res:  Name_Res, // (checker)
	key:  string,   // (checker) resolved global key (module-qualified) for globals
}

Name_Res :: enum u8 {
	Unresolved,
	Local,
	Global_Fn,  // reference to a top-level fn used as a value (captures capabilities)
	Global_Val, // top-level constant
	Ctor,       // nullary constructor
	Builtin,
}

Int_E :: struct {
	value: i64,
}
Float_E :: struct {
	value: f64,
}
Str_E :: struct {
	value: string,
}
Interp_E :: struct {
	parts: [dynamic]^Expr, // Str_E literals and arbitrary expressions, concatenated via show
}
Bool_E :: struct {
	value: bool,
}
Unit_E :: struct {}

List_E :: struct {
	elems: [dynamic]^Expr,
}

Field_Init :: struct {
	name:  string,
	span:  Span,
	value: ^Expr,
}

Record_E :: struct {
	spread: ^Expr,
	fields: [dynamic]Field_Init,
}

Field_E :: struct {
	object: ^Expr,
	name:   string,
	name_span: Span,
}

Index_E :: struct {
	object, index: ^Expr,
}

Call_Kind :: enum u8 {
	Unresolved,
	Global,  // direct call of a top-level fn: callee receives the caller's capabilities
	Value,   // call of a function value (closure)
	Ctor,
	Op,      // effect operation
	Builtin,
	Resume,  // resume(k) inside a control clause
	Ability, // `x.area()` on a receiver whose type is only known to have the ability (§3.8):
	         // dispatched on the value's type at run time; `target` is the method name
}

Call_E :: struct {
	callee: ^Expr,
	args:   [dynamic]^Expr,
	// (checker)
	kind:   Call_Kind,
	target: string, // global fn / ctor / builtin name
	effect: string, // for .Op
	op:     string,
	injected: bool, // (checker) receiver of `x.f(...)` was inserted as the first argument
	derived:  bool, // (checker) `Json.decode`/`Args.parse`: the hidden schema arguments were added
	inline_loop: bool, // (zvm) a prelude loop with a block argument, compiled to a jump loop
	ctl_value:   bool, // (escape pass) calls a function value whose latent effects include `Break`/`Continue`
}

Param :: struct {
	name: string,
	span: Span,
	ann:  ^Type_Expr,
	ty:   Type_Id,
}

Lambda_E :: struct {
	params:   [dynamic]Param,
	body:     ^Expr,
	is_block: bool,          // written as `do ... end`
	latent:   [dynamic]string, // (checker) effects supplied by the callee, not captured
	captured: [dynamic]string, // (checker) effects captured from the creation site
	first:    bool,            // (escape pass) the value escapes: stored, returned or packed
	once:     bool,            // (checker) inserted to close a resource: runs exactly once, inline
	closer:   bool,            // (checker) the inserted cleanup that closes a resource
	from_use: bool,            // the rest of a block after `use` (spec §2.4)
}

Binary_E :: struct {
	op:       Tok,
	lhs, rhs: ^Expr,
}

Unary_E :: struct {
	op:      Tok,
	operand: ^Expr,
}

If_E :: struct {
	cond:          ^Expr,
	then_b, else_b: ^Expr, // else_b may be nil
}

Arm :: struct {
	pat:   ^Pattern,
	guard: ^Expr, // `Pattern if cond then …`: the arm applies only when `cond` holds
	body:  ^Expr,
}

Match_E :: struct {
	scrutinee: ^Expr,
	arms:      [dynamic]Arm,
	binding:   bool, // a pattern binding, `(a, b) = e` over the rest of its block
}

Let_Kind :: enum u8 {
	Unresolved,
	Declare,
	Assign,
}

Let_S :: struct {
	name:      string,
	name_span: Span,
	value:     ^Expr,
	ann:       ^Type_Expr, // `x: T = e`
	kind:      Let_Kind, // (checker)
	span:      Span,
}

Stmt :: union {
	^Expr,
	^Let_S,
	^Fn_Decl,
}

Block_E :: struct {
	stmts: [dynamic]Stmt,
}

Clause :: struct {
	effect:  string, // "" for the value clause
	op:      string, // "value" for the value clause
	params:  [dynamic]Param,
	pats:    [dynamic]^Pattern, // one per param: clauses are refutable (`fn Fail.raise(NotFound(id))`)
	resume:  string, // name bound by `with resume`, or ""
	body:    ^Expr,
	span:    Span,
	// (checker)
	abortive: bool, // op returns Never and clause does not resume
	heads:    [dynamic]string, // per param: required runtime type head ("" = any), for `e: PgError`
}

Handler_Ref :: struct {
	name: string,
	args: [dynamic]^Expr,
	span: Span,
}

Handle_Item :: union {
	Handler_Ref,
	^Clause,
	Handler_Val,
}

// `handle app() with primary end`: a handler *value* (spec §4.4), a service handler
// created earlier with `primary = Postgres(url)`.
Handler_Val :: struct {
	name:   string,
	span:   Span,
	value:  ^Expr,  // the name as an expression (resolved by the checker)
	effect: string, // (checker) the effect it handles
}

Handle_E :: struct {
	body:  ^Expr,
	items: [dynamic]Handle_Item,
}

Hole_E :: struct {
	name: string,
}

// ---------------------------------------------------------------- patterns

Pattern :: struct {
	span: Span,
	v:    Pattern_V,
	ty:   Type_Id,
}

Pattern_V :: union {
	Wild_P,
	Bind_P,
	Int_P,
	Str_P,
	Bool_P,
	Unit_P,
	Ctor_P,
	Record_P,
	List_P,
	Or_P,
}

Wild_P :: struct {}
// `A | B`: matches when any alternative does; every alternative binds the same names
Or_P :: struct {
	alts: [dynamic]^Pattern,
}
Bind_P :: struct {
	name: string,
}
Int_P :: struct {
	value: i64,
}
Str_P :: struct {
	value: string,
}
Bool_P :: struct {
	value: bool,
}
Unit_P :: struct {}
Ctor_P :: struct {
	name: string,
	args: [dynamic]^Pattern,
}
Field_Pat :: struct {
	name: string,
	pat:  ^Pattern,
}
Record_P :: struct {
	fields: [dynamic]Field_Pat,
	tuple:  bool, // `(a, b)`: exactly these fields, so its arity is checked
}
List_P :: struct {
	elems: [dynamic]^Pattern,
	rest:  ^Pattern, // nil if no `...rest`
}

// ---------------------------------------------------------------- types (syntax)

Type_Expr :: struct {
	span: Span,
	v:    Type_Expr_V,
}

Type_Expr_V :: union {
	Named_T,
	Fun_T,
	Record_T,
	Unit_T,
	Var_T,
}

Named_T :: struct {
	name: string,
	args: [dynamic]^Type_Expr,
	ctors: [dynamic]string, // `UserError[InvalidId | UserNotFound]`: a restricted set (§5.3)
}
Fun_T :: struct {
	params: [dynamic]^Type_Expr,
	ret:    ^Type_Expr,
	eff:    ^Row_T, // nil = unannotated
}
Record_T :: struct {
	fields: [dynamic]Field_T,
}
Field_T :: struct {
	name:    string,
	ty:      ^Type_Expr,
	default: ^Expr, // `fontSize: Int = 14` in a record type: filled in by `Settings({...})`
	doc:     string, // `---` above the field (shown by `Args.parse` help)
	span:    Span,
}
Unit_T :: struct {}
Var_T :: struct {
	name: string,
}

Row_T :: struct {
	labels: [dynamic]^Type_Expr, // Named_T effects
	span:   Span,
}

// ---------------------------------------------------------------- declarations

Fn_Decl :: struct {
	name:      string,
	owner:     string, // `fn List.len(...)` → owner "List" (method on a type)
	span:      Span,
	name_span: Span,
	params:    [dynamic]Param,
	ret_ann:   ^Type_Expr,
	eff_ann:   ^Row_T,
	body:      ^Expr,
	doc:       string,
	attrs:     [dynamic]string,
	scheme:    Type_Id, // (checker)
	is_local:  bool,
	captured:  [dynamic]string, // (checker) local fns: effects captured from the enclosing scope
	first:     bool,            // (escape pass) local fn value escapes
	// a prelude function's body, not parsed yet (register 163): its tokens are `lazy_lo` up to
	// the `end` at `lazy_hi`; `ensure_body` parses it. Parsed bodies keep the range they came
	// from (the generator records it).
	lazy:      ^Lazy_Src,
	lazy_lo:   i32,
	lazy_hi:   i32,
}

// The source a deferred body is parsed from.
Lazy_Src :: struct {
	src:  string,
	toks: [dynamic]Token,
	sink: ^diag.Sink,
}

Ctor_Decl :: struct {
	name:   string,
	span:   Span,
	fields: [dynamic]^Type_Expr,
	names:  [dynamic]string,
}

// A method signature of an ability: `fn area(self) -> Float`.
Ability_Sig :: struct {
	name:   string,
	span:   Span,
	params: [dynamic]Param, // the first is `self`
	ret:    ^Type_Expr,
	eff:    ^Row_T,
}

Type_Decl :: struct {
	name:      string,
	span:      Span,
	params:    [dynamic]string,
	ctors:     [dynamic]Ctor_Decl,
	fields:    [dynamic]Field_T, // record alias
	is_record: bool,
	sigs:      [dynamic]Ability_Sig, // an ability (§3.8): a type whose body is only signatures
	alias:     ^Type_Expr,       // `type X = T`
	is_distinct: bool,           // `type X = distinct T`: one constructor `X(T)`, and `x.value()`
	doc:       string,
}

Export_Decl :: struct {
	names: [dynamic]string,
	spans: [dynamic]Span,
	span:  Span,
}

Op_Decl :: struct {
	name:   string,
	span:   Span,
	params: [dynamic]Param,
	ret:    ^Type_Expr,
}

Effect_Decl :: struct {
	name:   string,
	span:   Span,
	params: [dynamic]string,
	ops:    [dynamic]Op_Decl,
	doc:    string,
}

Handler_Decl :: struct {
	name:    string,
	span:    Span,
	params:  [dynamic]Param,
	effect:  ^Type_Expr, // Named_T
	clauses: [dynamic]^Clause,
	// initialization (spec §4.3): statements before the clauses, run where the handler is
	// installed. `init_expr` is that block ending in a record of `init_names`, the locals the
	// clauses can use.
	init_expr:  ^Expr,
	init_names: [dynamic]string,
	doc:     string,
	scheme:  Type_Id, // (checker)
}

Test_Decl :: struct {
	name: string,
	span: Span,
	body: ^Expr,
}

Item :: union {
	^Fn_Decl,
	^Type_Decl,
	^Effect_Decl,
	^Handler_Decl,
	^Let_S,
	^Test_Decl,
	^Export_Decl,
}

Module :: struct {
	file:  int,
	items: [dynamic]Item,
	// tokens after parsing, and as lexed: they differ only when recovery from a foreign idiom
	// inserted or removed some, which would move deferred bodies' ranges (register 163)
	toks_parsed, toks_lexed: int,
	parsed_items: int, // items from the source; the checker appends synthesized ones after
}

new_expr :: proc(span: Span, v: Expr_V) -> ^Expr {
	e := new(Expr)
	e.span = span
	e.v = v
	return e
}

new_pat :: proc(span: Span, v: Pattern_V) -> ^Pattern {
	p := new(Pattern)
	p.span = span
	p.v = v
	return p
}
