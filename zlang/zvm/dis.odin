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
			k := pr.consts[ins.b]
			if k.tag == .Str do fmt.sbprintf(b, " r%d = %q", ins.a, as_str(k))
			else do fmt.sbprintf(b, " r%d = %s", ins.a, show(k))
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
		case .Nop:
		case .Move:
			fmt.sbprintf(b, " r%d = r%d", ins.a, ins.b)
		case .LoadUnit:
			fmt.sbprintf(b, " r%d = ()", ins.a)
		case .LoadBool:
			fmt.sbprintf(b, " r%d = %v", ins.a, ins.b != 0)
		case .LoadSelf:
			fmt.sbprintf(b, " r%d = self", ins.a)
		case .LoadCap:
			fmt.sbprintf(b, " r%d = %s", ins.a, cap_name(pr, int(ins.b)))
		case .LoadCapBox:
			fmt.sbprintf(b, " r%d = %s (boxed)", ins.a, cap_name(pr, int(ins.b)))
		case .StoreCapBox:
			fmt.sbprintf(b, " %s (boxed) = r%d", cap_name(pr, int(ins.a)), ins.b)
		case .Box:
			fmt.sbprintf(b, " r%d = box r%d", ins.a, ins.a)
		case .LoadBox:
			fmt.sbprintf(b, " r%d = r%d.box", ins.a, ins.b)
		case .StoreBox:
			fmt.sbprintf(b, " r%d.box = r%d", ins.a, ins.b)
		case .AddI, .SubI, .MulI, .DivI, .ModI, .AddW, .SubW, .MulW, .BAnd, .BOr, .BXor, .Shl, .Shr, .Ushr,
		     .AddF, .SubF, .MulF, .DivF, .ModF, .Eq, .Ne, .LtI, .LeI, .LtF, .LeF, .LtS, .LeS, .LtV, .LeV,
		     .ConcatS, .ConcatL:
			fmt.sbprintf(b, " r%d = r%d %s r%d", ins.a, ins.b, binop_symbol(ins.op), ins.c)
		case .AddIK, .SubIK, .LtIK, .LeIK, .GtIK, .GeIK, .EqIK, .NeIK:
			fmt.sbprintf(b, " r%d = r%d %s %d", ins.a, ins.b, binop_symbol(ins.op), i32(ins.c))
		case .NegI, .NegF:
			fmt.sbprintf(b, " r%d = -r%d", ins.a, ins.b)
		case .BNot:
			fmt.sbprintf(b, " r%d = ~r%d", ins.a, ins.b)
		case .Not:
			fmt.sbprintf(b, " r%d = not r%d", ins.a, ins.b)
		case .NewList:
			fmt.sbprintf(b, " r%d = [r%d..+%d]", ins.a, ins.b, ins.c)
		case .Index:
			fmt.sbprintf(b, " r%d = r%d[r%d]", ins.a, ins.b, ins.c)
		case .GetArg:
			fmt.sbprintf(b, " r%d = r%d.args[%d]", ins.a, ins.b, ins.c)
		case .TestLen:
			fmt.sbprintf(b, " len(r%d) == %d else -> %d", ins.a, ins.b, ins.c)
		case .TestLenGe:
			fmt.sbprintf(b, " len(r%d) >= %d else -> %d", ins.a, ins.b, ins.c)
		case .ListGet:
			fmt.sbprintf(b, " r%d = r%d[%d]", ins.a, ins.b, ins.c)
		case .ListRest:
			fmt.sbprintf(b, " r%d = r%d[%d..]", ins.a, ins.b, ins.c)
		case .Interp:
			fmt.sbprintf(b, " r%d = interpolate r%d..+%d", ins.a, ins.b, ins.c)
		case .CallV:
			fmt.sbprintf(b, " r%d = r%d(r%d..+%d)", ins.a, ins.b, ins.b + 1, ins.c)
		case .TailCallV:
			fmt.sbprintf(b, " r%d(r%d..+%d)", ins.b, ins.b + 1, ins.c)
		case .CallA:
			name := int(ins.b) < len(p.ability_methods) ? p.ability_methods[ins.b].name : "?"
			fmt.sbprintf(b, " r%d = %s on r%d (r%d..)", ins.a, name, ins.c, ins.c)
		case .Hole:
			fmt.sbprintf(b, " %s", show(pr.consts[ins.b]))
		case .MatchFail:
			fmt.sbprintf(b, " r%d", ins.a)
		}
		strings.write_byte(b, '\n')
	}
	for n in nested do dis_proto(p, n, b, seen, fmt.tprintf("%s    ", indent))
}

@(private)
cap_name :: proc(pr: ^Proto, i: int) -> string {
	if i < len(pr.caps) && pr.caps[i].name != "" do return fmt.tprintf("capture %s", pr.caps[i].name)
	return fmt.tprintf("capture #%d", i)
}

@(private)
binop_symbol :: proc(op: Op) -> string {
	#partial switch op {
	case .AddI, .AddW, .AddF, .AddIK: return "+"
	case .SubI, .SubW, .SubF, .SubIK: return "-"
	case .MulI, .MulW, .MulF:         return "*"
	case .DivI, .DivF:                return "/"
	case .ModI, .ModF:                return "%"
	case .BAnd:                       return "&"
	case .BOr:                        return "|"
	case .BXor:                       return "^"
	case .Shl:                        return "<<"
	case .Shr:                        return ">>"
	case .Ushr:                       return ">>>"
	case .Eq, .EqIK:                  return "=="
	case .Ne, .NeIK:                  return "!="
	case .LtI, .LtF, .LtS, .LtV, .LtIK: return "<"
	case .LeI, .LeF, .LeS, .LeV, .LeIK: return "<="
	case .GtIK:                       return ">"
	case .GeIK:                       return ">="
	case .ConcatS, .ConcatL:          return "++"
	}
	return "?"
}
