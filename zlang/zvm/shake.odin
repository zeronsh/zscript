package zvm

import "core:strings"

// Tree shaking for images (spec §20.6): `zl build` keeps only the prelude code the program can
// reach. Every function of the program's own files is a root (an embedding host may call any
// of them), and so are the functions found by name at run time: field defaults (`T.$f`, named
// by decoding schemas), migrations, and `show`/`compare`/`==` instances. Reachability follows
// calls, closures, top-level values, handlers and ability dispatch (every implementation of a
// method that is called). An unreachable prelude function keeps its index but its body becomes
// a `Hole` that reports a defect, so nothing can silently run the wrong thing.

shake_program :: proc(p: ^Program) -> (kept, removed: int) {
	seen := make(map[^Proto]bool, 256, context.temp_allocator)
	work := make([dynamic]^Proto, context.temp_allocator)
	visit :: proc(pr: ^Proto, seen: ^map[^Proto]bool, work: ^[dynamic]^Proto) {
		if pr == nil || pr in seen do return
		seen[pr] = true
		append(work, pr)
	}
	for f in p.fns {
		if f.file != 0 || strings.contains(f.name, "$") do visit(f, &seen, &work)
	}
	for f in p.vals do if f.file != 0 do visit(f, &seen, &work)
	for _, inst in p.instances {
		for id in ([3]int{inst.show, inst.compare, inst.eq}) do if id >= 0 && id < len(p.fns) do visit(p.fns[id], &seen, &work)
	}
	for len(work) > 0 {
		pr := pop(&work)
		for ins in pr.code {
			b := int(ins.b)
			#partial switch ins.op {
			case .Call, .TailCall, .LoadGFn:
				if b < len(p.fns) do visit(p.fns[b], &seen, &work)
			case .Closure:
				if b < len(p.protos) do visit(p.protos[b], &seen, &work)
			case .LoadGVal:
				if b < len(p.vals) do visit(p.vals[b], &seen, &work)
			case .Handle:
				if b < len(p.handles) {
					for id in p.handles[b].insts {
						if nh := id.named; nh != nil {
							for x in nh.protos do visit(x, &seen, &work)
							visit(nh.value, &seen, &work)
						}
					}
				}
			case .CallA:
				if b < len(p.ability_methods) {
					for _, fid in p.ability_methods[b].impls do if fid >= 0 && fid < len(p.fns) do visit(p.fns[fid], &seen, &work)
				}
			}
		}
	}
	// named handlers installed only through reachable `handle` sites keep their protos above;
	// the rest of the prelude's functions become holes
	for f in p.fns {
		if f in seen {
			kept += 1
			continue
		}
		removed += 1
		stub_proto(p, f)
	}
	// lambdas and handler clauses only removed code could create
	for f in p.protos do if !(f in seen) do stub_proto(p, f)
	for _, nh in p.named {
		for x in nh.protos do if !(x in seen) do stub_proto(p, x)
		if nh.value != nil && !(nh.value in seen) do stub_proto(p, nh.value)
	}
	return
}

STUB_MESSAGE :: "left out of this image by zl build (unreachable)"

@(private)
stub_proto :: proc(p: ^Program, f: ^Proto) {
	if len(f.code) == 2 && f.code[0].op == .Hole do return
	clear(&f.code)
	clear(&f.consts) // no constant: the VM's `Hole` names the function (vm.odin)
	append(&f.code, Instr{op = .Hole, a = 0, b = 0})
	append(&f.code, Instr{op = .Ret, a = 0})
	resize(&f.spans, 2)
	f.nregs = max(f.nregs, f.nparams + 1, 1)
	f.latent = nil
}
