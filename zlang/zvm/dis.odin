package zvm

import "core:fmt"
import "core:strings"

// `zl dis`: the bytecode of a program's own functions, with every table operand named
// (functions, constructors, fields, operations), so a reader (or an agent) can see exactly
// what runs and what a change costs.
disassemble :: proc(p: ^Program, only_file: int, b: ^strings.Builder) {
	seen := make(map[^Proto]bool, 64, context.temp_allocator)
	for pr in p.fns {
		if only_file >= 0 && pr.file != only_file do continue
		if strings.contains(pr.name, "$") do continue
		dis_proto(p, pr, b, &seen, "")
	}
}

@(private)
dis_proto :: proc(p: ^Program, pr: ^Proto, b: ^strings.Builder, seen: ^map[^Proto]bool, indent: string) {
	if seen[pr] do return
	seen[pr] = true
	fmt.sbprintf(b, "%sfn %s  (params %d, registers %d, %d instructions)\n", indent, pr.name, pr.nparams, pr.nregs, len(pr.code))
	nested := make([dynamic]^Proto, context.temp_allocator)
	for ins, pc in pr.code {
		fmt.sbprintf(b, "%s  %4d  %-10v", indent, pc, ins.op)
		#partial switch ins.op {
		case .Call, .TailCall:
			fmt.sbprintf(b, " r%d = %s(r%d..)", ins.a, p.fns[ins.b].name, ins.c)
		case .LoadGFn:
			fmt.sbprintf(b, " r%d = fn %s", ins.a, p.fns[ins.b].name)
		case .LoadGVal:
			fmt.sbprintf(b, " r%d = %s", ins.a, p.vals[ins.b].name)
		case .NewCtor:
			fmt.sbprintf(b, " r%d = %s(r%d..)", ins.a, p.ctors[ins.b].name, ins.c)
		case .TestCtor:
			fmt.sbprintf(b, " r%d is %s else -> %d", ins.a, p.ctors[ins.b].name, ins.c)
		case .LoadCtorFn:
			fmt.sbprintf(b, " r%d = %s", ins.a, p.ctors[ins.b].name)
		case .CallB:
			fmt.sbprintf(b, " r%d = %s(r%d..)", ins.a, p.builtins[ins.b], ins.c)
		case .LoadBuiltin:
			fmt.sbprintf(b, " r%d = %s", ins.a, p.builtins[ins.b])
		case .Perform:
			fmt.sbprintf(b, " r%d = %s.%s(r%d..)", ins.a, p.ops[ins.b].effect, p.ops[ins.b].op, ins.c)
		case .GetField:
			fmt.sbprintf(b, " r%d = r%d.%s", ins.a, ins.b, as_str(pr.consts[ins.c]))
		case .NewRec, .UpdRec:
			fmt.sbprintf(b, " r%d = {{ %s }} from r%d", ins.a, strings.join(p.recs[ins.c].names, ", ", context.temp_allocator), ins.b)
		case .LoadK:
			fmt.sbprintf(b, " r%d = %s", ins.a, show(pr.consts[ins.b]))
		case .LoadInt:
			fmt.sbprintf(b, " r%d = %d", ins.a, i32(ins.b))
		case .Jmp:
			fmt.sbprintf(b, " -> %d", ins.b)
		case .JmpF, .JmpT:
			fmt.sbprintf(b, " r%d -> %d", ins.a, ins.b)
		case .Closure:
			fmt.sbprintf(b, " r%d = closure %s", ins.a, p.protos[ins.b].name)
			append(&nested, p.protos[ins.b])
		case .Ret:
			fmt.sbprintf(b, " r%d", ins.a)
		case .Handle:
			fmt.sbprintf(b, " r%d = handle #%d (window r%d)", ins.a, ins.b, ins.c)
		case:
			fmt.sbprintf(b, " a=%d b=%d c=%d", ins.a, ins.b, ins.c)
		}
		strings.write_byte(b, '\n')
	}
	for n in nested do dis_proto(p, n, b, seen, fmt.tprintf("%s    ", indent))
}
