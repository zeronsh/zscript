package zvm

import "core:fmt"

// Upgrade (spec §11.5, register 151): when a reload is published with the Upgrade policy, each
// suspended fiber's frozen frames of the program's code are moved into the new code where that
// is sound, instead of draining on the old version. A frame moves when
//
//   1. its function (by slot, with the same interface) or block (by lambda site, with the same
//      capture layout) has new code;
//   2. the call or operation it is waiting on has the same site in the new code: the same
//      callee, the same ordinal among that function's calls to it (`Call_Site`);
//   3. nothing but named locals is live there, in both versions, and every local the new code
//      has at that site existed in the old with the same type and boxing.
//
// Its new frame is then materialized at the new site, locals copied by name, as deoptimization
// builds frames (Hölzle et al.). Frames that don't qualify keep their code and drain; the
// prelude's frames are left as they are. The register windows above a moved frame move with it.

Upgrade_Report :: struct {
	fibers: int, // fibers with at least one frame moved
	frames: int, // frames moved
	kept:   int, // frames of the program's old code that stay on it (drain)
}

upgrade_fibers :: proc(vm: ^VM) -> Upgrade_Report {
	rep: Upgrade_Report
	for fb in vm.sched.live {
		if fb.cont == nil || fb.state == .Running || fb.state == .Done do continue
		nk, moved, kept := upgrade_cont(vm, fb.cont)
		rep.kept += kept
		if nk == nil || moved == 0 do continue
		fb.cont = nk
		rep.fibers += 1
		rep.frames += moved
	}
	return rep
}

upgrade_report_line :: proc(r: Upgrade_Report) -> string {
	return fmt.aprintf("upgraded %d frame(s) in %d suspended fiber(s); %d frame(s) of old code drain", r.frames, r.fibers, r.kept)
}

@(private)
site_at :: proc(pr: ^Proto, pc: int) -> ^Call_Site {
	for &s in pr.call_sites do if s.pc == pc do return &s
	return nil
}

@(private)
site_named :: proc(pr: ^Proto, key: string, ordinal: int) -> ^Call_Site {
	for &s in pr.call_sites do if s.key == key && s.ordinal == ordinal do return &s
	return nil
}

// The new code for a frame's function or block, or nil.
@(private)
newer_code :: proc(vm: ^VM, pr: ^Proto) -> ^Proto {
	if pr.file == 0 || pr.prog == vm.p do return nil
	if pr.site != "" {
		latest, ok := vm.lambda_latest[pr.site]
		if !ok || latest == pr || latest.layout != pr.layout || latest.nparams != pr.nparams do return nil
		return latest
	}
	if pr.slot < 0 || pr.slot >= len(vm.slot_latest) do return nil
	latest := vm.slot_latest[pr.slot]
	if latest == nil || latest == pr || latest.iface != pr.iface do return nil
	return latest
}

// The site and register mapping for moving `old_site` of `old` into `np`, or ok = false.
@(private)
match_site :: proc(old: ^Proto, old_site: ^Call_Site, np: ^Proto) -> (ns: ^Call_Site, ok: bool) {
	if old_site == nil || !old_site.clean do return nil, false
	ns = site_named(np, old_site.key, old_site.ordinal)
	if ns == nil || !ns.clean || ns.op != old_site.op do return nil, false
	for nl in ns.locals {
		found := false
		for ol in old_site.locals {
			if ol.name != nl.name do continue
			if ol.ty == "" || ol.ty != nl.ty || ol.boxed != nl.boxed do return nil, false
			found = true
			break
		}
		if !found do return nil, false
	}
	return ns, true
}

// A copy of `k` with its upgradable frames moved into the current code, the number moved, and
// the number of the program's old frames kept; nil when the frames' layout can't be followed.
@(private)
upgrade_cont :: proc(vm: ^VM, k: ^Cont_O) -> (nk: ^Cont_O, moved: int, kept: int) {
	n := len(k.frames)
	if n == 0 do return nil, 0, 0
	Plan :: struct {
		proto:    ^Proto,     // the frame's code after the upgrade
		old_site: ^Call_Site, // what it waits on, before and after (nil: not moved)
		new_site: ^Call_Site,
		rel:      int,        // how its base follows the frame below: 0 window, 1 stack top
	}
	plans := make([]Plan, n, context.temp_allocator)
	for &fr, i in k.frames {
		pl := &plans[i]
		pl.proto = fr.proto
		if i > 0 {
			below := &k.frames[i - 1]
			bs := site_at(below.proto, below.pc)
			if bs != nil && fr.base == below.base + bs.window {
				pl.rel = 0
			} else if fr.base == below.base + below.proto.nregs {
				pl.rel = 1
			} else {
				return nil, 0, 0 // a layout this pass doesn't know: leave the fiber alone
			}
		}
		np := newer_code(vm, fr.proto)
		if np == nil {
			if fr.proto.file != 0 && fr.proto.prog != vm.p do kept += 1
			continue
		}
		os := site_at(fr.proto, fr.pc)
		ns, ok := match_site(fr.proto, os, np)
		if !ok {
			kept += 1
			continue
		}
		pl.proto, pl.old_site, pl.new_site = np, os, ns
		moved += 1
	}
	if moved == 0 do return nil, 0, kept
	// lay the frames out again, bottom up, and copy what each needs
	frames := gc_frames(n)
	bases := make([]int, n, context.temp_allocator)
	size := 0
	for &fr, i in k.frames {
		pl := plans[i]
		if i > 0 {
			below := plans[i - 1]
			if pl.rel == 0 {
				bs := below.new_site != nil ? below.new_site : site_at(below.proto, k.frames[i - 1].pc)
				bases[i] = bases[i - 1] + bs.window
			} else {
				bases[i] = bases[i - 1] + below.proto.nregs
			}
		}
		size = max(size, bases[i] + pl.proto.nregs)
	}
	regs := gc_vals(size)
	for &r in regs do r = UNIT
	for &fr, i in k.frames {
		pl := plans[i]
		nf := fr
		nf.base = bases[i]
		if pl.new_site != nil {
			nf.proto = pl.proto
			nf.pc = pl.new_site.pc
			for nl in pl.new_site.locals {
				for ol in pl.old_site.locals {
					if ol.name == nl.name {
						if fr.base + ol.reg < len(k.regs) do regs[bases[i] + nl.reg] = k.regs[fr.base + ol.reg]
						break
					}
				}
			}
			if pl.new_site.op == .Perform do nf.wait = pl.new_site.dest
		} else {
			// unchanged code: its whole window moves as it is
			w := fr.proto.nregs
			for r in 0 ..< w do if fr.base + r < len(k.regs) do regs[bases[i] + r] = k.regs[fr.base + r]
		}
		// a frame's result goes where the call (or handle, or operation) below it says, which
		// for a moved frame below is its new code's register
		if i > 0 && plans[i - 1].new_site != nil do nf.dest = plans[i - 1].new_site.dest
		frames[i] = nf
	}
	nk = gc_new(Cont_O, .Cont)
	nk.frames = frames
	nk.regs = regs
	nk.serial = k.serial
	nk.preempted = k.preempted
	return nk, moved, kept
}
