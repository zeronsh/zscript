package zvm

import "base:runtime"

import "../diag"
import "../syntax"
import "core:fmt"
import "core:strings"

Op :: enum u8 {
	Nop,
	Move,        // R[a] = R[b]
	LoadK,       // R[a] = K[b]
	LoadInt,     // R[a] = i32(b)
	LoadUnit,    // R[a] = ()
	LoadBool,    // R[a] = b != 0
	LoadGFn,     // R[a] = closure of global fn b (captures current capabilities)
	LoadGVal,    // R[a] = top-level value b (evaluated once)
	LoadBuiltin, // R[a] = builtin b as a function value
	LoadCtorFn,  // R[a] = constructor b as a function value
	LoadSelf,    // R[a] = the running closure (local fn recursion)
	LoadCap,     // R[a] = captures[b]
	LoadCapBox,  // R[a] = captures[b].box.v
	StoreCapBox, // captures[a].box.v = R[b]
	Box,         // R[a] = new box(R[a])
	LoadBox,     // R[a] = R[b].box.v
	StoreBox,    // R[a].box.v = R[b]
	Closure,     // R[a] = closure of proto b
	AddI, SubI, MulI, DivI, ModI, AddW, SubW, MulW, NegI,
	BAnd, BOr, BXor, BNot, Shl, Shr, Ushr, // bitwise (§2.1); shifts check their amount
	AddF, SubF, MulF, DivF, ModF, NegF,
	Eq, Ne, LtI, LeI, LtF, LeF, LtS, LeS, LtV, LeV,
	ConcatS, ConcatL,
	Not,
	Jmp,         // pc = b
	JmpF,        // if !R[a] then pc = b
	JmpT,        // if R[a] then pc = b
	NewList,     // R[a] = [R[b] .. R[b+c])
	Index,       // R[a] = R[b][R[c]]  (defect when out of range)
	NewRec,      // R[a] = record of desc c from R[b ..]
	UpdRec,      // R[a] = { ...R[b], fields of desc c from R[b+1 ..] }
	GetField,    // R[a] = R[b].K[c]
	NewCtor,     // R[a] = ctor b(R[c] ..)
	TestCtor,    // if R[a] is not ctor b then pc = c
	GetArg,      // R[a] = R[b].args[c]
	TestLen,     // if len(R[a]) != b then pc = c
	TestLenGe,   // if len(R[a]) < b then pc = c
	ListGet,     // R[a] = R[b].items[c]
	ListRest,    // R[a] = R[b].items[c:]
	Interp,      // R[a] = show(R[b]) ++ … for c values
	Call,        // R[a] = fn b(R[c] ..)
	CallV,       // R[a] = R[b](R[b+1] .. R[b+c])
	CallB,       // R[a] = builtin b(R[c] ..)
	TailCall,    // return fn b(R[c] ..)
	TailCallV,   // return R[b](R[b+1] .. R[b+c])
	Ret,         // return R[a]
	Perform,     // R[a] = op b(R[c] ..)
	Handle,      // R[a] = handle desc b with closures/args at R[c ..]
	Hole,        // defect: reached hole K[b]
	MatchFail,   // defect: no arm matched R[a]
	// immediate forms (c is an i32 constant): one dispatch where a LoadInt + op took two
	AddIK,       // R[a] = R[b] + c
	SubIK,       // R[a] = R[b] - c
	LtIK,        // R[a] = R[b] < c
	LeIK,        // R[a] = R[b] <= c
	GtIK,        // R[a] = R[b] > c
	GeIK,        // R[a] = R[b] >= c
	EqIK,        // R[a] = R[b] == c
	NeIK,        // R[a] = R[b] != c
	CallA,       // R[a] = ability method b on R[c] (R[c] ..): dispatched on R[c]'s type (§3.8)
}

Instr :: struct {
	op:   Op,
	a:    u16,
	b:    u32,
	c:    u32,
}

Cap_Src :: struct {
	from_reg: bool, // capture the parent's register (else the parent's capture)
	idx:      int,
	name:     string,
}

Proto :: struct {
	name:    string,
	nparams: int,
	nregs:   int,
	code:    [dynamic]Instr,
	spans:   [dynamic]diag.Span,
	file:    int,
	consts:  [dynamic]Val,
	caps:    [dynamic]Cap_Src,
	latent:  []string, // effects supplied by the caller (lambdas passed to `for`, …)
	captures_caps: bool, // lambdas capture the creation site's capabilities; fns use the caller's
	prog:    ^Program, // the generation this code belongs to
	slot:    int,      // top-level fns: stable identity across generations (spec §11.2)
	iface:   u64,      // top-level fns: hash of the inferred signature and parameter modes
	body_hash: u64,    // top-level fns: hash of the code (to report what a reload changed)
	// lambdas (spec §11.4): a stable site ID and the layout of what they capture, so a closure
	// created by old code runs the newest code at its site when the layout is the same
	site:      string,
	layout:    u64,
	up:        ^Proto, // resolve_lambda's answer for generation `up_gen`
	up_gen:    int,
	// the program's code (spec §11.5): where its frames can be suspended, for Upgrade
	call_sites: [dynamic]Call_Site,
	field_ic:   []Field_IC, // GetField's inline caches, by instruction (allocated on first use)
}

Field_IC :: struct {
	shape: ^Shape,
	idx:   int,
}

// A call or operation a frame can be waiting on (register 151). Its identity is the callee and
// its ordinal among this function's calls to that callee, which edits elsewhere in the
// function leave alone.
Call_Site :: struct {
	pc:      int,    // the instruction after the call: a suspended frame's pc
	key:     string, // the callee: a function, builtin, method, `Effect.op`, `callv`, `handle`
	ordinal: int,
	op:      Op,
	dest:    int,    // the register the result goes to
	window:  int,    // a callee frame's base, relative to this frame's (Call, CallV, …)
	locals:  []Site_Local,
	clean:   bool,   // nothing but named locals is live in the frame here
}

Site_Local :: struct {
	name:  string,
	reg:   int,
	boxed: bool,
	ty:    string,
}

Clause_Kind :: enum u8 {
	Tail,    // value returns to the perform site
	Abort,   // value becomes the handle's result
	Control, // receives the continuation
	Value,   // tail, implemented by a handler value's closure: it runs with the capabilities
	         // it captured where the value was created (spec §4.4)
}

Clause_Desc :: struct {
	op:    string,
	kind:  Clause_Kind,
	slot:  int,            // inline: closure slot (relative to the Handle base); named: proto index
	src:   ^syntax.Clause, // patterns and type heads, matched by the VM before committing
}

Named_Handler :: struct {
	name:     string,
	effect:   string,
	nparams:  int,
	clauses:  [dynamic]Clause_Desc, // slot = index into protos
	protos:   [dynamic]^Proto,      // clause bodies; capture the handler's parameters
	value:    ^Proto,
}

Inst_Desc :: struct {
	effect:   string,
	named:    ^Named_Handler,
	clauses:  [dynamic]Clause_Desc,
	arg_slot: int, // named: first argument slot
}

Handle_Desc :: struct {
	insts:      [dynamic]Inst_Desc,
	value_slot: int, // inline `value` clause closure slot, or -1
}

Rec_Desc :: struct {
	shape: ^Shape,
	perm:  []int, // perm[i] = source-order index of the field stored at shape slot i
	names: []string, // source-order names (for updates)
}

Op_Desc :: struct {
	effect, op: string,
	nargs:      int,
}

Program :: struct {
	has_main:     bool,
	grants:       [dynamic]string, // named grants the image was built with (`zl build --exe --allow +Net`)
	has_shadowed: bool, // a program type shadows a prelude type (check/shadow.odin)
	main_effects: [dynamic]string, // what `main` performs: `zl run` checks grants against it
	gen:       int,
	val_cache: []Val,
	val_state: []u8, // 0 = not computed, 1 = computing, 2 = done
	protos:   [dynamic]^Proto,
	fns:      [dynamic]^Proto,
	fn_ids:   map[string]int,
	vals:     [dynamic]^Proto,
	val_ids:  map[string]int,
	ctors:    [dynamic]^Ctor_Info,
	ctor_ids: map[string]int,
	ops:      [dynamic]Op_Desc,
	op_ids:   map[string]int,
	handles:  [dynamic]^Handle_Desc,
	named:    map[string]^Named_Handler,
	recs:     [dynamic]Rec_Desc,
	builtins: [dynamic]string,
	builtin_ids: map[string]int,
	builtin_code: [dynamic]Builtin, // each entry of `builtins` as a code (builtins_gen.odin)
	shapes:   ^Shapes, // the isolate's (isolate_shapes): records made by old code keep their shapes
	strings:  map[string]Val, // interned string constants
	types:    map[string]Type_Meta, // declared types, for state migration on reload (§11.4)
	map_cache: Map_Cache,          // the prelude's map and option constructors (mapnative.odin)
	instances: map[string]Instance_Fns, // hand-written show/compare/eq of variant types (§3.8)
	ability_methods: [dynamic]Ability_Method, // CallA's table
	ability_ids:     map[string]int,
	// what a host may pass each top-level fn (zl_call's typed boundary, spec §12.3): kept in
	// images too, so a host loads a `.zbc` and still gets Z0940 instead of a crash
	boundary: map[string][]Boundary_Param,
	// epoch reclamation (spec §11.7 step 8): the constants this generation allocated, and the
	// collection that last found its code in use (a frame, a closure, a slot)
	perm_objects: ^Header,
	lambda_sites: map[string]^Proto, // site ID → this generation's lambda there
	reach:        u32,
	reclaimed:    bool,
	// a program loaded from an image: everything but its names and constructor descriptions
	// lives here, freed when the generation is reclaimed (register 166)
	arena:        ^runtime.Arena, // blocks from the heap: no system call per load
}

Boundary_Kind :: enum u8 {
	Any,    // a type variable: anything
	Con,    // a named type: `name` (Int, List, Option…)
	Record, // a record: `name` holds its fields, comma-separated and sorted
}

Boundary_Param :: struct {
	kind: Boundary_Kind,
	name: string,
	text: string, // the parameter's type as `zl sig` prints it, for messages
}

Ability_Method :: struct {
	name:  string,
	nargs: int,
	impls: map[string]int, // receiver type name → function id (`Circle` → `Circle.area`)
}

// Fills each ability method's implementations from the program's `T.method` functions.
link_ability_impls :: proc(p: ^Program) {
	for &am in p.ability_methods {
		am.impls = make(map[string]int)
		suffix := fmt.tprintf(".%s", am.name)
		for key, id in p.fn_ids {
			// `T.m` with the method's arity (a static `Csv.write(rows)` is not an implementation)
			if strings.has_suffix(key, suffix) && !strings.contains(key[:len(key) - len(suffix)], ".") && p.fns[id].nparams == am.nargs {
				am.impls[strings.clone(key[:len(key) - len(suffix)])] = id
			}
		}
	}
}

// The type name a value carries at run time ("" for records and functions).
val_type_name :: proc(v: Val) -> string {
	switch v.tag {
	case .Unit:  return "Unit"
	case .Int:   return "Int"
	case .Float: return "Float"
	case .Bool:  return "Bool"
	case .Str:   return "String"
	case .List:  return "List"
	case .Ctor:  return as_ctor(v).ctor.type_name
	case .Ref:   return "Ref"
	case .Fiber: return "Fiber"
	case .Chan:  return "Channel"
	case .Rec, .Clo, .Cont, .Box:
	}
	return ""
}

Instance_Fns :: struct {
	show, compare, eq: int, // function ids, or -1
}
