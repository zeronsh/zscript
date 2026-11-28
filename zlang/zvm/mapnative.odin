package zvm

// `Map.get` and `Map.set` in Odin (register 159): the same persistent AVL tree the prelude
// builds (`MapNode(l, k, v, r, height)`), walked and path-copied natively with the prelude's
// exact balancing, so both engines and the Zlang functions over maps (`each`, `fold`, `remove`…)
// see identical trees. A key's `compare` may be a program's own instance, which runs Zlang
// code; the collector is held off meanwhile, since the new nodes live only in Odin locals.

@(private)
Map_Infos :: struct {
	node, empty: ^Ctor_Info,
}

// Looked up by name once per program, not per operation.
Map_Cache :: struct {
	done:       bool,
	ok:         bool,
	mi:         Map_Infos,
	some, none: ^Ctor_Info,
}

@(private)
map_infos :: proc(p: ^Program) -> (Map_Infos, bool) {
	if p.map_cache.done do return p.map_cache.mi, p.map_cache.ok
	find :: proc(p: ^Program, name, shadowed: string) -> ^Ctor_Info {
		if id, ok := p.ctor_ids[name]; ok do return p.ctors[id]
		if id, ok := p.ctor_ids[shadowed]; ok do return p.ctors[id]
		return nil
	}
	mi := Map_Infos{node = find(p, "Map.MapNode", "Map@prelude.MapNode"), empty = find(p, "Map.MapEmpty", "Map@prelude.MapEmpty")}
	p.map_cache = Map_Cache{done = true, mi = mi, some = find(p, "Option.Some", "Option@prelude.Some"), none = find(p, "Option.None", "Option@prelude.None")}
	p.map_cache.ok = mi.node != nil && mi.empty != nil && p.map_cache.some != nil && p.map_cache.none != nil
	return mi, p.map_cache.ok
}

@(private)
map_height :: #force_inline proc(mi: Map_Infos, m: Val) -> i64 {
	if m.tag != .Ctor do return 0
	c := as_ctor(m)
	return c.ctor == mi.node ? c.args[4].i : 0
}

@(private)
map_node :: proc(mi: Map_Infos, l, k, v, r: Val) -> Val {
	hl, hr := map_height(mi, l), map_height(mi, r)
	c := gc_new(Ctor_O, .Ctor)
	c.ctor = mi.node
	c.args = gc_vals(5)
	c.args[0], c.args[1], c.args[2], c.args[3] = l, k, v, r
	c.args[4] = vint(1 + max(hl, hr))
	return vptr(.Ctor, c)
}

@(private)
map_parts :: #force_inline proc(mi: Map_Infos, m: Val) -> (l, k, v, r: Val, is_node: bool) {
	if m.tag != .Ctor do return
	c := as_ctor(m)
	if c.ctor != mi.node do return
	return c.args[0], c.args[1], c.args[2], c.args[3], true
}

// The prelude's `mapBalance`, case for case.
@(private)
map_balance :: proc(mi: Map_Infos, l, k, v, r: Val) -> Val {
	hl, hr := map_height(mi, l), map_height(mi, r)
	if hl > hr + 1 {
		ll, lk, lv, lr, ok := map_parts(mi, l)
		if !ok do return map_node(mi, l, k, v, r)
		if map_height(mi, ll) >= map_height(mi, lr) do return map_node(mi, ll, lk, lv, map_node(mi, lr, k, v, r))
		lrl, lrk, lrv, lrr, ok2 := map_parts(mi, lr)
		if !ok2 do return map_node(mi, l, k, v, r)
		return map_node(mi, map_node(mi, ll, lk, lv, lrl), lrk, lrv, map_node(mi, lrr, k, v, r))
	}
	if hr > hl + 1 {
		rl, rk, rv, rr, ok := map_parts(mi, r)
		if !ok do return map_node(mi, l, k, v, r)
		if map_height(mi, rr) >= map_height(mi, rl) do return map_node(mi, map_node(mi, l, k, v, rl), rk, rv, rr)
		rll, rlk, rlv, rlr, ok2 := map_parts(mi, rl)
		if !ok2 do return map_node(mi, l, k, v, r)
		return map_node(mi, map_node(mi, l, k, v, rll), rlk, rlv, map_node(mi, rlr, rk, rv, rr))
	}
	return map_node(mi, l, k, v, r)
}

// The prelude's `Map.set`.
@(private)
map_set_rec :: proc(mi: Map_Infos, m, key, value: Val) -> Val {
	l, k, v, r, is_node := map_parts(mi, m)
	if !is_node do return map_node_h(mi, m, key, value, m, 1) // `m` is the empty map: share it
	c := compare(key, k)
	if c < 0 do return map_balance(mi, map_set_rec(mi, l, key, value), k, v, r)
	if c > 0 do return map_balance(mi, l, k, v, map_set_rec(mi, r, key, value))
	return map_node_h(mi, l, key, value, r, as_ctor(m).args[4].i)
}

@(private)
map_node_h :: proc(mi: Map_Infos, l, k, v, r: Val, h: i64) -> Val {
	c := gc_new(Ctor_O, .Ctor)
	c.ctor = mi.node
	c.args = gc_vals(5)
	c.args[0], c.args[1], c.args[2], c.args[3] = l, k, v, r
	c.args[4] = vint(h)
	return vptr(.Ctor, c)
}

native_map_get :: proc(vm: ^VM, m, key: Val) -> (Val, bool) {
	mi, ok := map_infos(vm.p)
	if !ok do return UNIT, false
	heap.inhibit += 1
	defer heap.inhibit -= 1
	cur := m
	for {
		l, k, v, r, is_node := map_parts(mi, cur)
		if !is_node {
			o := gc_new(Ctor_O, .Ctor)
			o.ctor = vm.p.map_cache.none
			return vptr(.Ctor, o), true
		}
		c := compare(key, k)
		if c == 0 {
			o := gc_new(Ctor_O, .Ctor)
			o.ctor = vm.p.map_cache.some
			o.args = gc_vals(1)
			o.args[0] = v
			return vptr(.Ctor, o), true
		}
		cur = c < 0 ? l : r
	}
}

native_map_set :: proc(vm: ^VM, m, key, value: Val) -> (Val, bool) {
	mi, ok := map_infos(vm.p)
	if !ok do return UNIT, false
	heap.inhibit += 1
	defer heap.inhibit -= 1
	return map_set_rec(mi, m, key, value), true
}
