package zvm

import "../check"
import "core:fmt"
import "core:slice"
import "core:strings"

// State migration on reload (spec §11.4). Code holds no state; the live values do. When a
// reload changes a type, the runtime compares the old and new declarations and the *live*
// values (scanned precisely after a full collection):
//
//   field added with a default or an Option type     automatic (defaults of the new code)
//   constructor added                                automatic
//   field removed, field retyped, constructor        refused while live values are affected:
//   removed or changed, record <-> variant            the running version continues
//
// Records are structural, so a live record belongs to a named type by its exact field set.
// Two changed types with the same old fields are ambiguous and refused, never guessed.

Field_Meta :: struct {
	name:        string,
	type_s:      string,
	default_key: string, // `Settings.$fontSize`, or ""
	optional:    bool,   // an Option: migrates to None
}

Type_Meta :: struct {
	name:        string,
	is_record:   bool,
	fields:      []Field_Meta, // records, in declaration order
	key:         string,       // records: the sorted field names, joined (the runtime shape)
	migrate_key: string,       // `Settings.$migrate`, from `Reload.migrate(Settings) do |old| … end`
	needs:       []Field_Meta, // the fields (and types) that migration reads from `old`
	ctor_migs:   []Ctor_Mig,   // variants: `Reload.migrate(T.Ctor) do |fields…| … end`
}

// How live values of one old constructor become values of the new type (register 145).
Ctor_Mig :: struct {
	ctor:   string,   // the old constructor's key, `Shape.Square`
	key:    string,   // the function, `Shape.$migrate$Square`
	params: []string, // the field types the block takes (a lone variable accepts any)
}

// How records of one old shape become the new one.
Rec_Plan :: struct {
	type_name: string,
	old_key:   string,
	shape:     ^Shape,
	from:      []int, // per new field: its index in the old shape, or -1 (filled from `fill`)
	fill:      []Val,
}

@(private)
Pending_Rec :: struct {
	type_name: string,
	old_key:   string,
	new_meta:  Type_Meta,
	explicit:  bool, // run the type's `Reload.migrate` block on each live value
	old_ctor:  ^Ctor_Info, // a variant migration: the live values of this old constructor
	mig_key:   string,     // are rebuilt by this function (`Shape.$migrate$Square`)
}

// Type metadata for a program, from the checker's declarations.
type_metas :: proc(chk: ^check.Checker) -> map[string]Type_Meta {
	out := make(map[string]Type_Meta)
	for name, ti in chk.types {
		if ti.decl == nil || ti.is_alias do continue
		tm := Type_Meta{name = name, is_record = ti.is_record}
		if ti.is_record && ti.record != 0 {
			n: check.Namer
			rn := check.node(&chk.s, ti.record)
			fields := make([dynamic]Field_Meta)
			for f in ti.decl.fields {
				fm := Field_Meta{name = f.name}
				if ft, ok := check.row_find(&chk.s, rn.a, f.name); ok {
					fm.type_s = check.type_string(&chk.s, ft, &n)
					fm.optional = strings.has_prefix(fm.type_s, "Option<")
				}
				if f.default != nil do fm.default_key = check.default_key(name, f.name)
				append(&fields, fm)
			}
			tm.fields = fields[:]
			names := make([dynamic]string, context.temp_allocator)
			for f in tm.fields do append(&names, f.name)
			slice.sort(names[:])
			tm.key = strings.join(names[:], ",")
			mk := fmt.aprintf("%s.$migrate", name)
			if g, ok := chk.globals[mk]; ok && g.kind == .Fn {
				tm.migrate_key = mk
				needs := make([dynamic]Field_Meta)
				if fnode := check.node(&chk.s, g.ty); fnode.kind == .Fun && len(fnode.args) == 1 {
					if pn := check.node(&chk.s, fnode.args[0]); pn.kind == .Record {
						n: check.Namer
						for l in check.row_labels(&chk.s, pn.a) {
							ft, _ := check.row_find(&chk.s, pn.a, l)
							append(&needs, Field_Meta{name = strings.clone(l), type_s = check.type_string(&chk.s, ft, &n)})
						}
					}
				}
				tm.needs = needs[:]
			}
		}
		if !ti.is_record {
			migs := make([dynamic]Ctor_Mig)
			prefix := fmt.tprintf("%s.$migrate$", name)
			for key, g in chk.globals {
				if g.kind != .Fn || !strings.has_prefix(key, prefix) do continue
				m := Ctor_Mig{ctor = fmt.aprintf("%s.%s", name, key[len(prefix):]), key = strings.clone(key)}
				if fnode := check.node(&chk.s, g.ty); fnode.kind == .Fun {
					n: check.Namer
					ps := make([]string, len(fnode.args))
					for a, i in fnode.args do ps[i] = strings.clone(check.type_string(&chk.s, a, &n))
					m.params = ps
				}
				append(&migs, m)
			}
			slice.sort_by(migs[:], proc(a, b: Ctor_Mig) -> bool {return a.ctor < b.ctor})
			tm.ctor_migs = migs[:]
		}
		out[name] = tm
	}
	return out
}

@(private)
shape_key :: proc(sh: ^Shape, cache: ^map[^Shape]string) -> string {
	if k, ok := cache[sh]; ok do return k
	k := strings.join(sh.names, ",")
	cache[sh] = k
	return k
}

@(private)
Census :: struct {
	shapes:      map[string]int,     // live records by field set
	ctors:       map[^Ctor_Info]int, // live variant values by constructor
	active_code: int,                // live frames and blocks of user code: they run *this* version
}

// Counts live records and constructor values. Runs a full collection first, so every
// object left on the heap is reachable.
@(private)
census :: proc(vm: ^VM) -> Census {
	gc_collect(vm)
	c := Census{shapes = make(map[string]int, 16, context.temp_allocator), ctors = make(map[^Ctor_Info]int, 16, context.temp_allocator)}
	cache := make(map[^Shape]string, 16, context.temp_allocator)
	for h := heap.objects; h != nil; h = h.next {
		obj := rawptr(uintptr(h) + size_of(Header))
		#partial switch h.kind {
		case .Rec:
			r := (^Rec_O)(obj)
			if r.shape != nil do c.shapes[shape_key(r.shape, &cache)] += 1
		case .Ctor:
			c.ctors[(^Ctor_Info)((^Ctor_O)(obj).ctor)] += 1
		case .Clo:
			// a block keeps running the code that created it; named functions follow slots
			cl := (^Clo_O)(obj)
			if cl.kind == .Proto && cl.proto != nil && cl.proto.file != 0 do c.active_code += 1
		case .Cont:
			for &f in (^Cont_O)(obj).frames do if f.proto != nil && f.proto.file != 0 do c.active_code += 1
		}
	}
	for &f in vm.frames do if f.proto != nil && f.proto.file != 0 do c.active_code += 1
	return c
}

// Phase 1, before publishing: what the reload would do to live state, and what blocks it.
@(private)
plan_migrations :: proc(vm: ^VM, np: ^Program) -> (pending: [dynamic]Pending_Rec, blockers: [dynamic]string) {
	if len(vm.p.types) == 0 || len(np.types) == 0 do return
	live := census(vm)
	plural :: proc(n: int) -> string {return n == 1 ? "1 live value" : fmt.tprintf("%d live values", n)}
	uses :: proc(n: int) -> string {return n == 1 ? "1 live value still uses" : fmt.tprintf("%d live values still use", n)}
	for name, ot in vm.p.types {
		nt, still := np.types[name]
		if !still do continue // a removed type: its values stay valid, nothing new can name it
		if ot.is_record != nt.is_record {
			n := ot.is_record ? live.shapes[ot.key] : 0
			if !ot.is_record do for ci, k in live.ctors do if ci.type_name == name do n += k
			if n > 0 do append(&blockers, fmt.aprintf("`%s` changed between a record and a variant, and %s of it exist", name, plural(n)))
			continue
		}
		if ot.is_record {
			n := live.shapes[ot.key]
			if n == 0 do continue // nothing live to migrate: any change is safe
			if nt.migrate_key != "" && nt.key != ot.key {
				// an explicit migration: it may read only what the old values have, and it may
				// run only when no code of the running version is active, since that code would
				// read the rebuilt values in their old shape (coherence, §11.3)
				ok := true
				if live.active_code > 0 {
					ok = false
					append(&blockers, fmt.aprintf("`Reload.migrate(%s)` can run only when no code of the running version is active, but %d frame(s) or block(s) of it are live (a running loop, a suspended fiber or a stored callback): restart, or make the change additive (a new field with a default)", name, live.active_code))
				}
				for need in nt.needs {
					found := false
					for of in ot.fields do if of.name == need.name && (of.type_s == need.type_s || is_generic_type_s(need.type_s)) do found = true
					if !found {
						ok = false
						append(&blockers, fmt.aprintf("the migration of `%s` reads `old.%s: %s`, which the %s don't have", name, need.name, need.type_s, plural(n)))
					}
				}
				if ok do append(&pending, Pending_Rec{type_name = name, old_key = ot.key, new_meta = nt, explicit = true})
				continue
			}
			changed := false
			for of in ot.fields {
				found := false
				for nf in nt.fields {
					if nf.name != of.name do continue
					found = true
					if nf.type_s != of.type_s {
						changed = true
						append(&blockers, fmt.aprintf("`%s.%s` changed type from `%s` to `%s`, and %s have it (ambiguous: supply a migration or restart)", name, of.name, of.type_s, nf.type_s, plural(n)))
					}
				}
				if !found {
					changed = true
					append(&blockers, fmt.aprintf("`%s.%s` was removed, and %s it (destructive: supply a migration or restart)", name, of.name, n == 1 ? "1 live value still holds" : fmt.tprintf("%d live values still hold", n)))
				}
			}
			for nf in nt.fields {
				is_new := true
				for of in ot.fields do if of.name == nf.name do is_new = false
				if !is_new do continue
				changed = true
				if nf.default_key == "" && !nf.optional {
					append(&blockers, fmt.aprintf("`%s.%s` was added without a default, and %s need a value for it: give it one (`%s: %s = ...`) or make it an `Option`", name, nf.name, plural(n), nf.name, nf.type_s))
				}
			}
			if changed do append(&pending, Pending_Rec{type_name = name, old_key = ot.key, new_meta = nt})
			continue
		}
		// variants: constructor identity is kept across generations when the arity and type
		// are unchanged (compile_program); a constructor without a counterpart is gone
		for oci in vm.p.ctors {
			if oci.type_name != name do continue
			n := live.ctors[oci]
			if n == 0 do continue
			id, ok := np.ctor_ids[oci.name]
			if ok && ctor_same(np.ctors[id], oci) do continue
			short := oci.name[len(name) + 1:] if strings.has_prefix(oci.name, name) && len(oci.name) > len(name) else oci.name
			mig: ^Ctor_Mig
			for &m in nt.ctor_migs do if m.ctor == oci.name do mig = &m
			if mig == nil {
				if !ok {
					append(&blockers, fmt.aprintf("constructor `%s.%s` was removed, but %s it: supply `Reload.migrate(%s.%s) do |...| ... end` or restart", name, short, uses(n), name, short))
				} else {
					append(&blockers, fmt.aprintf("constructor `%s.%s` changed its fields, but %s it (ambiguous): supply `Reload.migrate(%s.%s) do |...| ... end` or restart", name, short, uses(n), name, short))
				}
				continue
			}
			// the block takes the old constructor's fields, so it must accept what they hold,
			// and it rewrites values that running code may read: coherence, as for records
			good := true
			if len(mig.params) != oci.arity {
				good = false
				append(&blockers, fmt.aprintf("the migration of `%s.%s` takes %d field(s), but the %s have %d", name, short, len(mig.params), plural(n), oci.arity))
			} else {
				for t, i in mig.params {
					if t != oci.fields[i] && !is_generic_type_s(t) {
						good = false
						append(&blockers, fmt.aprintf("the migration of `%s.%s` takes field %d as `%s`, but the %s hold `%s`", name, short, i + 1, t, plural(n), oci.fields[i]))
					}
				}
			}
			if live.active_code > 0 {
				good = false
				append(&blockers, fmt.aprintf("`Reload.migrate(%s.%s)` can run only when no code of the running version is active, but %d frame(s) or block(s) of it are live (a running loop, a suspended fiber or a stored callback): restart, or keep the constructor", name, short, live.active_code))
			}
			if good do append(&pending, Pending_Rec{type_name = name, new_meta = nt, explicit = true, old_ctor = oci, mig_key = mig.key})
		}
	}
	// a live record is attributed to a type by its field set: two changed types sharing one
	// are ambiguous
	for a, i in pending {
		if a.old_ctor != nil do continue
		for b in pending[i + 1:] {
			if b.old_ctor != nil do continue
			if a.old_key == b.old_key && a.new_meta.key != b.new_meta.key {
				append(&blockers, fmt.aprintf("`%s` and `%s` had the same fields and changed differently, so their live values can't be told apart", a.type_name, b.type_name))
			}
		}
	}
	return
}

// Phase 2, after publishing: evaluates the new defaults and migrates every live record.
// Returns one line per migrated type.
@(private)
apply_migrations :: proc(vm: ^VM, pending: []Pending_Rec) -> [dynamic]string {
	// defaults computed by Zlang code wait in `plan.fill` (not a root) while later ones run:
	// no collection until every live record has its new fields
	heap.inhibit += 1
	defer heap.inhibit -= 1
	report: [dynamic]string
	np := vm.p
	for pr in pending {
		if pr.old_ctor != nil {
			append(&report, run_ctor_migration(vm, pr))
			continue
		}
		nt := pr.new_meta
		old_names := strings.split(pr.old_key, ",", context.temp_allocator)
		new_names := make([dynamic]string, context.temp_allocator)
		for f in nt.fields do append(&new_names, f.name)
		slice.sort(new_names[:])
		if pr.explicit {
			append(&report, run_migration(vm, pr))
			continue
		}
		plan := Rec_Plan{type_name = pr.type_name, old_key = strings.clone(pr.old_key)}
		heap.perm_mode = true
		plan.shape = intern_shape(&np.shapes, new_names[:])
		plan.from = make([]int, len(new_names))
		plan.fill = make([]Val, len(new_names))
		added := make([dynamic]string, context.temp_allocator)
		for name, i in new_names {
			plan.from[i] = -1
			for o, j in old_names do if o == name do plan.from[i] = j
			if plan.from[i] >= 0 do continue
			for f in nt.fields {
				if f.name != name do continue
				if f.default_key != "" {
					if id, ok := np.fn_ids[f.default_key]; ok {
						heap.perm_mode = false
						v, ok2 := run_proto(vm, np.fns[id], vm.root_caps)
						heap.perm_mode = true
						if ok2 do plan.fill[i] = v
						append(&added, fmt.tprintf("%s = %s", name, show(v)))
					}
				} else {
					plan.fill[i] = none_value(np)
					append(&added, fmt.tprintf("%s = None", name))
				}
			}
		}
		heap.perm_mode = false
		append(&vm.rec_plans, plan)
		n := 0
		cache := make(map[^Shape]string, 16, context.temp_allocator)
		for h := heap.objects; h != nil; h = h.next {
			if h.kind != .Rec do continue
			r := (^Rec_O)(rawptr(uintptr(h) + size_of(Header)))
			if r.shape == nil || shape_key(r.shape, &cache) != plan.old_key do continue
			migrate_record(r, &vm.rec_plans[len(vm.rec_plans) - 1])
			n += 1
		}
		append(&report, fmt.aprintf("migrated %d `%s` value(s): added %s", n, pr.type_name, strings.join(added[:], ", ", context.temp_allocator)))
	}
	return report
}

// Runs `Reload.migrate(T)` on every live value of the old shape; each record is replaced in
// place by the block's result, so every reference sees the new value.
@(private)
run_migration :: proc(vm: ^VM, pr: Pending_Rec) -> string {
	np := vm.p
	id, ok := np.fn_ids[pr.new_meta.migrate_key]
	if !ok do return fmt.aprintf("`%s`: migration missing", pr.type_name)
	fn := np.fns[id]
	targets := make([dynamic]^Rec_O, context.temp_allocator)
	cache := make(map[^Shape]string, 16, context.temp_allocator)
	for h := heap.objects; h != nil; h = h.next {
		if h.kind != .Rec do continue
		r := (^Rec_O)(rawptr(uintptr(h) + size_of(Header)))
		if r.shape != nil && shape_key(r.shape, &cache) == pr.old_key do append(&targets, r)
	}
	n := 0
	for r in targets {
		args := [1]Val{vptr(.Rec, r)}
		v, ok2 := run_proto_args(vm, fn, args[:], vm.root_caps)
		if !ok2 || v.tag != .Rec do continue
		res := as_rec(v)
		r.shape = res.shape
		r.vals = res.vals
		n += 1
	}
	return fmt.aprintf("migrated %d `%s` value(s) with `Reload.migrate`", n, pr.type_name)
}

// Runs `Reload.migrate(T.Ctor)` on every live value of the old constructor, with its fields as
// arguments; each value is replaced in place by the block's result.
@(private)
run_ctor_migration :: proc(vm: ^VM, pr: Pending_Rec) -> string {
	np := vm.p
	id, ok := np.fn_ids[pr.mig_key]
	if !ok do return fmt.aprintf("`%s`: migration missing", pr.old_ctor.name)
	fn := np.fns[id]
	targets := make([dynamic]^Ctor_O, context.temp_allocator)
	for h := heap.objects; h != nil; h = h.next {
		if h.kind != .Ctor do continue
		c := (^Ctor_O)(rawptr(uintptr(h) + size_of(Header)))
		if c.ctor == pr.old_ctor do append(&targets, c)
	}
	n := 0
	for c in targets {
		v, ok2 := run_proto_args(vm, fn, c.args, vm.root_caps)
		if !ok2 || v.tag != .Ctor do continue
		res := as_ctor(v)
		c.ctor = res.ctor
		c.args = res.args
		n += 1
	}
	return fmt.aprintf("migrated %d `%s` value(s) with `Reload.migrate`", n, pr.old_ctor.name)
}

@(private)
is_generic_type_s :: proc(t: string) -> bool {
	return len(t) == 1 && t[0] >= 'a' && t[0] <= 'z'
}

@(private)
migrate_record :: proc(r: ^Rec_O, plan: ^Rec_Plan) {
	vals := gc_vals(len(plan.from))
	for src, i in plan.from do vals[i] = src >= 0 ? r.vals[src] : plan.fill[i]
	r.vals = vals
	r.shape = plan.shape
}

// A record of an older shape reached code that expects the new one (built by code still
// draining on an older generation): migrate it now. True if it changed.
migrate_lazily :: proc(vm: ^VM, r: ^Rec_O) -> bool {
	if len(vm.rec_plans) == 0 || r.shape == nil do return false
	key := strings.join(r.shape.names, ",", context.temp_allocator)
	for &plan in vm.rec_plans {
		if plan.old_key == key {
			migrate_record(r, &plan)
			return true
		}
	}
	return false
}

@(private)
none_value :: proc(p: ^Program) -> Val {
	id, ok := p.ctor_ids["Option.None"]
	if !ok do return UNIT
	c := gc_new(Ctor_O, .Ctor)
	c.ctor = p.ctors[id]
	return vptr(.Ctor, c)
}
