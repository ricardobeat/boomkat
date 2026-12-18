module boomkat::vm;

import boomkat::types;
import boomkat::bytecode;
import boomkat::heap;
import boomkat::hbigint;
import boomkat::hstring;
import boomkat::hobject;
import boomkat::env;
import boomkat::builtins;
import boomkat::re_bindings;
import std::math;

// ============================================================================
// Unary operations, increment and decrement, and the fused variable forms
// (UNP through DEC_VAR).
// Hot arithmetic / bitwise / comparison / load-store / control-flow opcodes are
// inlined directly in Vm.run (src/vm/vm_execute.c3) to avoid per-instruction
// call overhead; only the loop-bearing unary handlers live out-of-line here.
// ============================================================================

// Computes old ± 1 into *out without writing any binding slot, for the sloppy
// silent-drop of non-writable bindings (a named fnexpr's own name, the
// built-in global immutables). The write is dropped but the expression still
// evaluates to the incremented value (ECMA-262 declarative SetMutableBinding, step 5.2).
// ToNumeric for the operand of ++ and -- (ECMA-262 UpdateExpression step 2),
// which leaves a Number or a BigInt in *old_val: an object is converted before
// the step, so one whose valueOf yields a BigInt steps as a BigInt, and a
// Symbol throws before the binding is written. Returns false with the throw
// pending.
fn bool incdec_to_numeric(Vm* vm, TVal* old_val) @inline {
    if (old_val.is_fastint() || old_val.is_number() || old_val.is_bigint() || env::is_tdz_sentinel(old_val)) return true;
    TVal numeric;
    if (!vm_to_numeric(vm, old_val, &numeric)) return false;
    *old_val = numeric;
    return true;
}

fn TVal? incdec_compute_no_write(Dispatch* ds, TVal old_val, bool is_inc, TVal* out) {
    Vm* vm = ds.vm;
    if (!incdec_to_numeric(vm, &old_val)) {
        if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) {
            return vm_uncaught_error(vm, &vm.throw_value);
        }
        return (TVal){};
    }
    if (old_val.is_fastint()) {
        long v = old_val.get_fastint() + (is_inc ? 1L : -1L);
        if (v >= types::FASTINT_MIN && v <= types::FASTINT_MAX) {
            out.set_fastint(v);
        } else {
            out.set_number((double)v);
        }
    } else if (old_val.is_bigint()) {
        hbigint::HBigInt*? nr = bigint_step(vm.heap, old_val.get_bigint(), is_inc);
        if (catch nr) {
            vm_set_range_error(vm, "BigInt is too large to allocate");
            if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                return vm_uncaught_error(vm, &vm.throw_value);
            }
            return (TVal){};
        }
        if (!vm_set_reg_bigint(vm, out, nr)) {
            if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                return vm_uncaught_error(vm, &vm.throw_value);
            }
            return (TVal){};
        }
    } else {
        double d = vm_to_number(vm, &old_val);
        if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) {
            return vm_uncaught_error(vm, &vm.throw_value);
        }
        out.set_number(d + (is_inc ? 1.0 : -1.0));
    }
    return (TVal){};
}

fn TVal? dispatch_unary(Dispatch* ds, Opcode op, TVal* ra, TVal* rb, TVal* rc, DecodedInsn insn) @inline {
    Vm* vm = ds.vm;
    switch (op) {
        case Opcode.UNP:
            if (rb.is_bigint()) {
                // ECMA-262 Unary + Operator: unary + on a BigInt throws TypeError.
                if (vm_bigint_unary(vm, Opcode.UNP, ra, rb) == BigIntOpResult.THREW) {
                    if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                }
                return (TVal){};
            }
            if (rb.is_fastint()) {
                // Unary + on FASTINT stays FASTINT
                vm.heap.set_reg_fastint(ra, rb.get_fastint());
            } else {
                double unp_b = vm_to_number(vm,rb);
                if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                vm.heap.set_reg_number(ra, unp_b);
            }
            return (TVal){};

        case Opcode.TONUMERIC:
            // ECMA-262 ToNumeric: BigInt passes through unchanged;
            // everything else behaves like unary plus (ToNumber).
            if (rb.is_bigint()) {
                vm.heap.tval_copy_ref(ra, rb);
                return (TVal){};
            }
            if (rb.is_fastint()) {
                vm.heap.set_reg_fastint(ra, rb.get_fastint());
            } else {
                TVal tn_prim;
                if (!vm_to_numeric(vm, rb, &tn_prim)) {
                    if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                    return (TVal){};
                }
                vm.heap.tval_copy_ref(ra, &tn_prim);
            }
            return (TVal){};

        case Opcode.UNM:
            if (rb.is_bigint()) {
                if (vm_bigint_unary(vm, Opcode.UNM, ra, rb) == BigIntOpResult.THREW) {
                    if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                }
                return (TVal){};
            }
            if (rb.is_fastint()) {
                long unm_val = rb.get_fastint();
                if (unm_val == 0) {
                    // -0 must be NUMBER, not FASTINT (integers have no -0)
                    vm.heap.set_reg_number(ra, -0.0);
                } else {
                    vm.heap.set_reg_fastint(ra, -unm_val);
                }
            } else if (rb.get_tag() == OBJECT) {
                // ECMA-262 Unary - Operator: ToNumeric(operand). ToPrimitive
                // (hint number) FIRST, then pass a BigInt result through to
                // BigInt::unaryMinus instead of ToNumber (which would throw
                // on BigInt). Handles `-Object(1n)` / `-{[Symbol.toPrimitive]:
                // () => 1n}`.
                TVal prim_b = to_primitive_value(vm, rb, 2);
                if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                if (ds.needs_restart) return (TVal){};
                if (prim_b.is_bigint()) {
                    if (vm_bigint_unary(vm, Opcode.UNM, ra, &prim_b) == BigIntOpResult.THREW) {
                        if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                    }
                } else {
                    double unm_b = vm_to_number(vm, &prim_b);
                    if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                    vm.heap.set_reg_number(ra, -unm_b);
                }
            } else {
                double unm_b = vm_to_number(vm,rb);
                if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                vm.heap.set_reg_number(ra, -unm_b);
            }
            return (TVal){};

        case Opcode.BNOT:
            // Bitwise NOT always produces Int32, always fits in FASTINT
        {
            if (rb.is_bigint()) {
                if (vm_bigint_unary(vm, Opcode.BNOT, ra, rb) == BigIntOpResult.THREW) {
                    if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                }
                return (TVal){};
            }
            if (rb.get_tag() == OBJECT) {
                // ECMA-262 Bitwise NOT Operator: ToNumeric(operand). ToPrimitive
                // (hint number) FIRST, then pass a BigInt result through to
                // BigInt::bitwiseNOT instead of ToNumber (which would throw
                // on BigInt). Handles `~Object(1n)` / `~{[Symbol.toPrimitive]:
                // () => 1n}`.
                TVal bnot_prim_b = to_primitive_value(vm, rb, 2);
                if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                if (ds.needs_restart) return (TVal){};
                if (bnot_prim_b.is_bigint()) {
                    if (vm_bigint_unary(vm, Opcode.BNOT, ra, &bnot_prim_b) == BigIntOpResult.THREW) {
                        if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                    }
                    return (TVal){};
                }
                int bnot_obj_b = types::toint32(vm_to_number(vm, &bnot_prim_b));
                if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                vm.heap.set_reg_fastint(ra, (long)(~bnot_obj_b));
                return (TVal){};
            }
            int bnot_b = types::toint32(vm_to_number(vm,rb));
            if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
            vm.heap.set_reg_fastint(ra, (long)(~bnot_b));
            return (TVal){};
        }

        case Opcode.LNOT:
            vm.heap.set_reg_boolean(ra, !is_truthy(rb, vm.heap));
            return (TVal){};

        case Opcode.TYPEOF: {
            HString* ts = typeof_string(vm, rb);
            vm.heap.set_reg_string(ra, ts);
            return (TVal){};
        }

        case Opcode.VOID:
            vm.heap.set_reg_undefined(ra);
            return (TVal){};

        // === IN-PLACE FASTINT ++ / -- ===
        // Fused LDINT 1 + ADD/SUB pair. Hot for loop counters and similar.
        case Opcode.INC_LT:
        case Opcode.INC:
            if (ra.is_fastint()) {
                vm.heap.set_reg_fastint_or_number(ra, ra.get_fastint() + 1L);
            } else if (ra.is_bigint()) {
                if (vm_bigint_incdec(vm, ra, true) == BigIntOpResult.THREW) {
                    if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                }
            } else if (!ra.is_number()) {
                // ToNumeric first: a BigInt result steps as a BigInt, and a
                // throw leaves the register as it was.
                TVal prim;
                if (!vm_to_numeric(vm, ra, &prim)) {
                    if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                    return (TVal){};
                }
                vm.heap.tval_copy_ref(ra, &prim);
                if (prim.is_bigint()) {
                    if (vm_bigint_incdec(vm, ra, true) == BigIntOpResult.THREW) {
                        if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                    }
                } else {
                    vm.heap.set_reg_number(ra, prim.get_number() + 1.0);
                }
            } else {
                // Slow path: convert to number, increment, store back.
                // ra may hold an owned heap reference (e.g. a large
                // non-interned string being ++'d), so release it before the
                // raw numeric overwrite or that reference leaks.
                double d = vm_to_number(vm,ra);
                if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                vm.heap.set_reg_number(ra, d + 1.0);
            }
            return (TVal){};
        case Opcode.DEC:
            if (ra.is_fastint()) {
                vm.heap.set_reg_fastint_or_number(ra, ra.get_fastint() - 1L);
            } else if (ra.is_bigint()) {
                if (vm_bigint_incdec(vm, ra, false) == BigIntOpResult.THREW) {
                    if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                }
            } else if (!ra.is_number()) {
                // ToNumeric first: a BigInt result steps as a BigInt, and a
                // throw leaves the register as it was.
                TVal prim;
                if (!vm_to_numeric(vm, ra, &prim)) {
                    if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                    return (TVal){};
                }
                vm.heap.tval_copy_ref(ra, &prim);
                if (prim.is_bigint()) {
                    if (vm_bigint_incdec(vm, ra, false) == BigIntOpResult.THREW) {
                        if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                    }
                } else {
                    vm.heap.set_reg_number(ra, prim.get_number() - 1.0);
                }
            } else {
                // See INC: release ra's owned heap reference before the
                // raw numeric overwrite.
                double d = vm_to_number(vm,ra);
                if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                vm.heap.set_reg_number(ra, d - 1.0);
            }
            return (TVal){};

        // Write a value into the call-argument area at a runtime-computed slot.
        // ABC format: A=base_reg, B=count_reg, C=src_reg.
        // Effect: regs[A + regs[B]] = regs[C]; regs[B]++.
        // Used for non-spread arguments that follow a spread, where the slot
        // index depends on the runtime spread count. The slot owns its value
        // like a spread element does: the callee's return sweep releases the
        // argument range.
        case Opcode.PUTARG: {
            uint base_reg = insn.a;
            uint count_reg = insn.b;
            uint src_reg = insn.c;
            TVal* count_slot = ds.regs_base + count_reg;
            long idx;
            if (count_slot.is_fastint()) {
                idx = count_slot.get_fastint();
            } else if (count_slot.is_number()) {
                idx = (long)count_slot.get_number();
            } else {
                idx = 0;
            }
            uint dest_idx = base_reg + (uint)idx;
            TVal* dest = ds.regs_base + dest_idx;
            vm.heap.tval_copy_ref(dest, &ds.regs_base[src_reg]);
            track_heap_store(ds.act, dest, dest_idx);
            count_slot.set_fastint(idx + 1);
            return (TVal){};
        }

        // === VARIABLE ARITHMETIC FUSION ===
        // Fused GETVAR + INC/PUTVAR.  Reads a variable by name, increments
        // or decrements it, and writes it back in a single dispatch.
        // Hot for loop counters: `for (i = 0; i < N; i++) { ... }`
        case Opcode.INC_VAR:
        case Opcode.DEC_VAR: {
            uint bc = insn.get_bc();
            if (bc >= vm.current_func.const_count) break;
            TVal name_val = ds.constants[bc];
            if (!name_val.is_string()) break;
            void* key = name_val.get_heapptr();
            bool is_inc = (op == Opcode.INC_VAR);

            // --- Variable IC fast path (read + op + write) ---
            if (ds.var_ic_base != null) {
                uint pc_off = (uint)(ds.curr_pc - 1 - ds.code_base);
                hobject::VarICEntry* vic = ds.var_ic_base + pc_off;
                if (vic.env != null && vic.search_head == (void*)ds.act.lex_env) {
                    HObject* b = (HObject*)vic.bindings;
                    if (b.shape_id == vic.shape_id
                        && vm.heap.shape_recycle_epoch == vic.recycle_epoch) {
                        TVal old_val = vic.slot().get();
                        if (!env::is_tdz_sentinel(&old_val)
                            && vic.prop_flags.writable && vic.store_current(vm.heap)) {
                            // ENV_STRICT: INC_VAR and DEC_VAR read traps are gone. lex_env is the parent
                            // env here, so a hit is a legitimate parent lookup. Own-local leaks throw
                            // 'not defined' and are caught by test/test_register_locals.js.
                            if (!incdec_to_numeric(vm, &old_val)) {
                                if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                                return (TVal){};
                            }
                            if (old_val.is_fastint()) {
                                long v = old_val.get_fastint() + (is_inc ? 1L : -1L);
                                if (v >= types::FASTINT_MIN && v <= types::FASTINT_MAX) {
                                    vic.slot().set_fastint(v);
                                    vm.heap.set_reg_fastint(ra, v);
                                } else {
                                    vic.slot().set_number((double)v);
                                    vm.heap.set_reg_number(ra, (double)v);
                                }
                            } else if (old_val.is_bigint()) {
                                hbigint::HBigInt*? nr = bigint_step(vm.heap, old_val.get_bigint(), is_inc);
                                if (catch nr) {
                                    vm_set_range_error(vm, "BigInt is too large to allocate");
                                    if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                                    return (TVal){};
                                }
                                if (!vm_set_slot_bigint(vm, b, vic.slot(), nr)) {
                                    if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                                    return (TVal){};
                                }
                                vm.heap.copy_slot_to_tval(ra, vic.slot());
                            } else {
                                double d = vm_to_number(vm,&old_val);
                                if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                                double new_d = d + (is_inc ? 1.0 : -1.0);
                                vic.slot().set_number(new_d);
                                vm.heap.set_reg_number(ra, new_d);
                            }
                            return (TVal){};
                        }
                        hobject::var_ic_clear(vic);
                    } else {
                        hobject::var_ic_clear(vic);
                    }
                }
            }

            // --- Slow path: full env walk + op + write ---
            bool found = false;
            EnvRecord* ic_env = null;
            int ic_prop_idx = -1;
            EnvRecord* cur = ds.act.lex_env;
            while (cur != null) {
                if (cur.is_with()) {
                    // @@unscopables gate (ECMA-262 object environment HasBinding, steps 6-9): a true
                    // entry hides the property from this with-scope, so it is not updated. The read
                    // side applied the same check, so the name falls through to the parent env.
                    if (cur.bindings.has_prop_proto(key, ds.vm.heap)
                        && env::with_unscopables_blocks(ds.vm.heap, cur, key)) {
                        cur = cur.parent;
                        continue;
                    }
                    int idx = cur.bindings.find_prop_idx(key, ds.vm.heap);
                    if (idx >= 0 && !cur.bindings.get_prop_flags((uint)idx, ds.vm.heap).is_accessor) {
                        TVal old_val = cur.bindings.prop_values()[idx].get();
                        if (env::is_tdz_sentinel(&old_val)) {
                            HString* name_hstr = (HString*)key;
                            if (!vm_throw_error_fmt_str(vm, vm.heap.ref_err_proto, "%s is not defined", name_hstr, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                return VM_ERROR~;
                            }
                            return (TVal){};
                        }
                        if (!cur.bindings.get_prop_flags((uint)idx, ds.vm.heap).writable) {
                            hobject::PropFlags nfl = cur.bindings.get_prop_flags((uint)idx, ds.vm.heap);
                            bool act_strict = ds.act.func != null
                                && ((CompiledFunction*)ds.act.func).is_strict();
                            // A read-only property of an object record (the global
                            // object) fails like any [[Set]]: sloppy code drops the
                            // write, as env_try_put_lex's -4 does.
                            if ((nfl.immut_nonstrict || !cur.flags.is_declarative) && !act_strict) {
                                if (catch e = incdec_compute_no_write(ds, old_val, is_inc, ra)) {
                                    return e~;
                                }
                                return (TVal){};
                            }
                            HString* name_hstr = (HString*)key;
                            if (!vm_throw_error_fmt_str(vm, vm.heap.type_err_proto, "Assignment to constant variable '%s'", name_hstr, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                return VM_ERROR~;
                            }
                            return (TVal){};
                        }
                        if (!incdec_to_numeric(vm, &old_val)) {
                            if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                            return (TVal){};
                        }
                        TVal new_val = old_val;
                        if (old_val.is_fastint()) {
                            long v = old_val.get_fastint() + (is_inc ? 1L : -1L);
                            if (v >= types::FASTINT_MIN && v <= types::FASTINT_MAX) {
                                new_val.set_fastint(v);
                            } else {
                                new_val.set_number((double)v);
                            }
                        } else if (old_val.is_bigint()) {
                            hbigint::HBigInt*? nr = bigint_step(vm.heap, old_val.get_bigint(), is_inc);
                            if (catch nr) {
                                vm_set_range_error(vm, "BigInt is too large to allocate");
                                if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                                return (TVal){};
                            }
                            if (!vm_set_slot_bigint(vm, cur.bindings, &cur.bindings.prop_values()[idx], nr)) {
                                if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                                return (TVal){};
                            }
                            vm.heap.copy_slot_to_tval(&new_val, &cur.bindings.prop_values()[idx]);
                        } else {
                            double d = vm_to_number(vm,&old_val);
                            if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                            new_val.set_number(d + (is_inc ? 1.0 : -1.0));
                        }
                        vm.heap.store_slot(cur.bindings, &cur.bindings.prop_values()[idx], new_val);
                        *ra = new_val;
                        track_heap_store(ds.act, ra, (uint)insn.a);
                        found = true;
                        ic_env = cur;
                        ic_prop_idx = idx;
                        return (TVal){};
                    }
                    // Not an own data property on the with-env (it may be inherited or an accessor).
                    // Fall through to the var_env step at the end of the slow path. The unscopables
                    // case was already skipped by the gate at the top of this branch.
                    cur = cur.parent;
                    continue;
                }
                int idx = cur.bindings.find_prop_idx(key, ds.vm.heap);
                if (idx >= 0 && cur.bindings.get_prop_flags((uint)idx, ds.vm.heap).is_accessor) {
                    // ECMA-262 Postfix Increment Operator: GetValue(lref), ToNumeric, then
                    // PutValue(lref, n). An accessor must run its getter and setter (or throw per
                    // SetMutableBinding); the in-place data-slot update below would misread the
                    // pair as a non-writable value.
                    TVal old_acc;
                    if (!builtins::js_get(vm, vm.heap, cur.bindings, (HString*)key, &old_acc)) {
                        vm.heap.has_error = false;
                        TVal err_val = vm.heap.error_value;
                        if (!vm_throw_value(vm, err_val, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                            vm.has_error = true;
                            vm.heap.has_error = true;
                            return VM_ERROR~;
                        }
                        return (TVal){};
                    }
                    TVal new_acc;
                    new_acc.set_undefined();
                    if (catch e = incdec_compute_no_write(ds, old_acc, is_inc, &new_acc)) {
                        return e~;
                    }
                    if (ds.needs_restart) { return (TVal){}; }
                    bool act_strict_acc = ds.act.func != null
                        && ((CompiledFunction*)ds.act.func).is_strict();
                    bool still_exists = false;
                    if (!builtins::js_has_property(vm, vm.heap, cur.bindings, (HString*)key, &still_exists)) {
                        vm.heap.has_error = false;
                        TVal err_val = vm.heap.error_value;
                        if (!vm_throw_value(vm, err_val, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                            vm.has_error = true;
                            vm.heap.has_error = true;
                            return VM_ERROR~;
                        }
                        return (TVal){};
                    }
                    // ECMA-262 object environment SetMutableBinding, steps 3-4: a strict Reference
                    // whose binding a deleting getter removed throws ReferenceError; a sloppy one
                    // falls through to [[Set]], which recreates the property.
                    if (!still_exists && act_strict_acc) {
                        HString* name_hstr = (HString*)key;
                        if (!vm_throw_error_fmt_str(vm, vm.heap.ref_err_proto,
                                "%s is not defined", name_hstr,
                                ds.act, &ds.curr_pc, &ds.needs_restart)) {
                            return VM_ERROR~;
                        }
                        return (TVal){};
                    }
                    TVal recv_acc; recv_acc.set_object(cur.bindings);
                    bool sres_acc = false;
                    if (!builtins::js_set_with_receiver(vm, vm.heap, cur.bindings, (HString*)key, new_acc, recv_acc, &sres_acc)) {
                        vm.heap.has_error = false;
                        TVal err_val = vm.heap.error_value;
                        if (!vm_throw_value(vm, err_val, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                            vm.has_error = true;
                            vm.heap.has_error = true;
                            return VM_ERROR~;
                        }
                        return (TVal){};
                    }
                    if (!sres_acc && act_strict_acc) {
                        HString* name_hstr = (HString*)key;
                        if (!vm_throw_error_fmt_str(vm, vm.heap.type_err_proto,
                                "Cannot assign to read only property '%s'",
                                name_hstr, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                            return VM_ERROR~;
                        }
                        return (TVal){};
                    }
                    vm.heap.tval_copy_ref(ra, &new_acc);
                    vm.heap.decref_tval(&new_acc);
                    return (TVal){};
                }
                if (idx >= 0) {
                    // ENV_STRICT: as above. An own-local leak throws "not defined" because its
                    // DECLVAR was elided.


                    TVal old_val = cur.bindings.prop_values()[idx].get();
                    if (env::is_tdz_sentinel(&old_val)) {
                        HString* name_hstr = (HString*)key;
                        if (!vm_throw_error_fmt_str(vm, vm.heap.ref_err_proto, "%s is not defined", name_hstr, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                            return VM_ERROR~;
                        }
                        return (TVal){};
                    }
                    if (!cur.bindings.get_prop_flags((uint)idx, ds.vm.heap).writable) {
                        hobject::PropFlags nfl = cur.bindings.get_prop_flags((uint)idx, ds.vm.heap);
                        bool act_strict = ds.act.func != null
                            && ((CompiledFunction*)ds.act.func).is_strict();
                        // A read-only property of an object record (the global
                        // object) fails like any [[Set]]: sloppy code drops the
                        // write, as env_try_put_lex's -4 does.
                        if ((nfl.immut_nonstrict || !cur.flags.is_declarative) && !act_strict) {
                            if (catch e = incdec_compute_no_write(ds, old_val, is_inc, ra)) {
                                return e~;
                            }
                            return (TVal){};
                        }
                        HString* name_hstr = (HString*)key;
                        if (!vm_throw_error_fmt_str(vm, vm.heap.type_err_proto, "Assignment to constant variable '%s'", name_hstr, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                            return VM_ERROR~;
                        }
                        return (TVal){};
                    }
                    if (!incdec_to_numeric(vm, &old_val)) {
                        if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                        return (TVal){};
                    }
                    if (old_val.is_fastint()) {
                        long v = old_val.get_fastint() + (is_inc ? 1L : -1L);
                        if (v >= types::FASTINT_MIN && v <= types::FASTINT_MAX) {
                            cur.bindings.prop_values()[idx].set_fastint(v);
                            vm.heap.set_reg_fastint(ra, v);
                        } else {
                            cur.bindings.prop_values()[idx].set_number((double)v);
                            vm.heap.set_reg_number(ra, (double)v);
                        }
                    } else if (old_val.is_bigint()) {
                        hbigint::HBigInt*? nr = bigint_step(vm.heap, old_val.get_bigint(), is_inc);
                        if (catch nr) {
                            vm_set_range_error(vm, "BigInt is too large to allocate");
                            if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                            return (TVal){};
                        }
                        if (!vm_set_slot_bigint(vm, cur.bindings, &cur.bindings.prop_values()[idx], nr)) {
                            if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                            return (TVal){};
                        }
                        vm.heap.copy_slot_to_tval(ra, &cur.bindings.prop_values()[idx]);
                    } else {
                        double d = vm_to_number(vm,&old_val);
                        if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                        double new_d = d + (is_inc ? 1.0 : -1.0);
                        cur.bindings.prop_values()[idx].set_number(new_d);
                        vm.heap.set_reg_number(ra, new_d);
                    }
                    vm.heap.slot_stored(cur.bindings, &cur.bindings.prop_values()[idx]);
                    found = true;
                    ic_env = cur;
                    ic_prop_idx = idx;
                    break;
                }
                cur = cur.parent;
            }

            if (!found) {
                // var_env fallback (with-blocks)
                // ENV_STRICT TODO: own-vs-parent check for var_env walk (currently skipped for conservative correctness)
                if (ds.act.lex_env != ds.act.var_env) {
                    TVal? result = env::env_get(ds.act.var_env, key);
                    if (try v2 = result) {
                        TVal new_val;
                        if (v2.is_fastint()) {
                            long v = v2.get_fastint() + (is_inc ? 1L : -1L);
                            if (v >= types::FASTINT_MIN && v <= types::FASTINT_MAX) {
                                new_val.set_fastint(v);
                            } else {
                                new_val.set_number((double)v);
                            }
                        } else {
                            double d = vm_to_number(vm,&v2);
                            if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                            new_val.set_number(d + (is_inc ? 1.0 : -1.0));
                        }
                        env::env_put(ds.act.var_env, key, new_val);
                        vm.heap.tval_copy_ref(ra, &new_val);
                        found = true;
                    }
                }
                if (!found) {
                    // ReferenceError
                    HString* name_hstr = (HString*)key;
                    if (!vm_throw_error_fmt_str(vm, vm.heap.ref_err_proto, "%s is not defined", name_hstr, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                        return VM_ERROR~;
                    }
                }
            }

            // Populate IC for next time
            if (found && ds.var_ic_base != null && ic_env != null) {
                uint pc_off = (uint)(ds.curr_pc - 1 - ds.code_base);
                hobject::var_ic_fill(ds.var_ic_base + pc_off, (void*)ic_env, (void*)ic_env.bindings,
                    ic_env.bindings.shape_id, (uint)ic_prop_idx,
                    (void*)ds.act.lex_env, false, vm.heap);
                var_ic_note_rearm(ds.var_ic_base + pc_off, ds.act.lex_env, ic_env, vm.heap);
            }
            return (TVal){};
        }

        case Opcode.INC_GLOBAL:
        case Opcode.DEC_GLOBAL: {
            // Global-scope fused read+op+write. Slot IC: single shape-id
            // compare + direct indexed access (no env/key/search_head/generation
            // check). Only writable, non-accessor data slots are cached, so the
            // hit assumes a plain slot.
            uint bc = insn.get_bc();
            if (bc >= vm.current_func.const_count) return (TVal){};
            TVal name_val = ds.constants[bc];
            if (!name_val.is_string()) return (TVal){};
            void* key = name_val.get_heapptr();
            bool is_inc = (op == Opcode.INC_GLOBAL);

            // Coercion can collect, so clear the owned result before calling it.
            vm.heap.set_reg_undefined(ra);

            if (ds.var_ic_base != null) {
                uint pc_off = (uint)(ds.curr_pc - 1 - ds.code_base);
                hobject::VarICEntry* gic = ds.var_ic_base + pc_off;
                HObject* gb = (HObject*)gic.bindings;
                // Slot IC fast path: shape-id compare then a direct slot
                // read-modify-write. Gated on varref_store_ok (writable
                // non-configurable data global, whose descriptor cannot change), so no
                // writability re-check is needed.
                if (gb != null
                    && gb.shape_id == gic.shape_id && gic.varref_store_ok && gic.store_current(vm.heap)
                    && vm.heap.shape_recycle_epoch == gic.recycle_epoch) {
                    hobject::PropValue* slot = &gb.prop_values()[gic.prop_idx];
                    TVal old_val = slot.get();
                    if (old_val.is_fastint()) {
                        long v = old_val.get_fastint() + (is_inc ? 1L : -1L);
                        if (v >= types::FASTINT_MIN && v <= types::FASTINT_MAX) {
                            slot.set_fastint(v);
                            vm.heap.set_reg_fastint(ra, v);
                        } else {
                            slot.set_number((double)v);
                            vm.heap.set_reg_number(ra, (double)v);
                        }
                        return (TVal){};
                    } else if (!old_val.is_bigint() && !old_val.is_object() && !env::is_tdz_sentinel(&old_val)) {
                        double d = vm_to_number(vm,&old_val);
                        if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                        double new_d = d + (is_inc ? 1.0 : -1.0);
                        slot.set_number(new_d);
                        vm.heap.set_reg_number(ra, new_d);
                        return (TVal){};
                    }
                    // BigInt / object / TDZ: fall through to slow path.
                }
            }

            // Slow path: resolve against the global objects, apply, populate IC.
            bool found = false;
            EnvRecord* ic_env = null;
            int ic_prop_idx = -1;
            bool ic_store_ok = false;
            EnvRecord* cur = ds.act.lex_env;
            while (cur != null) {
                if (cur.is_with()) {
                    // @@unscopables gate (ECMA-262 object environment HasBinding, steps 6-9): a true
                    // entry on the binding object hides the property from this with-scope, so inc/dec
                    // must not touch it. The read side already treated it as blocked.
                    if (cur.bindings.has_prop_proto(key, ds.vm.heap)
                        && env::with_unscopables_blocks(ds.vm.heap, cur, key)) {
                        cur = cur.parent;
                        continue;
                    }
                }
                int idx = cur.bindings.find_prop_idx(key, ds.vm.heap);
                if (idx >= 0) {
                    TVal old_val = cur.bindings.prop_values()[idx].get();
                    if (env::is_tdz_sentinel(&old_val)) {
                        HString* name_hstr = (HString*)key;
                        if (!vm_throw_error_fmt_str(vm, vm.heap.ref_err_proto, "Cannot access '%s' before initialization", name_hstr, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                            return VM_ERROR~;
                        }
                        return (TVal){};
                    }
                    hobject::PropFlags fl = cur.bindings.get_prop_flags((uint)idx, ds.vm.heap);
                    if (fl.is_accessor) {
                        // An accessor global has no slot to step in place: run its
                        // getter and PutValue the result the way INC_VAR does, which
                        // also throws ReferenceError in strict code when the getter
                        // deleted the binding.
                        op = is_inc ? Opcode.INC_VAR : Opcode.DEC_VAR;
                        nextcase Opcode.INC_VAR;
                    }
                    if (!fl.writable) {
                        bool act_strict = ds.act.func != null
                            && ((CompiledFunction*)ds.act.func).is_strict();
                        // A read-only property of an object record (the global
                        // object) fails like any [[Set]]: sloppy code drops the
                        // write, as env_try_put_lex's -4 does.
                        if ((fl.immut_nonstrict || !cur.flags.is_declarative) && !act_strict) {
                            if (catch e = incdec_compute_no_write(ds, old_val, is_inc, ra)) {
                                return e~;
                            }
                            return (TVal){};
                        }
                        HString* name_hstr = (HString*)key;
                        if (!vm_throw_error_fmt_str(vm, vm.heap.type_err_proto, "Assignment to constant variable '%s'", name_hstr, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                            return VM_ERROR~;
                        }
                        return (TVal){};
                    }
                    if (!incdec_to_numeric(vm, &old_val)) {
                        if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                        return (TVal){};
                    }
                    if (old_val.is_fastint()) {
                        long v = old_val.get_fastint() + (is_inc ? 1L : -1L);
                        if (v >= types::FASTINT_MIN && v <= types::FASTINT_MAX) {
                            cur.bindings.prop_values()[idx].set_fastint(v);
                            vm.heap.set_reg_fastint(ra, v);
                        } else {
                            cur.bindings.prop_values()[idx].set_number((double)v);
                            vm.heap.set_reg_number(ra, (double)v);
                        }
                    } else if (old_val.is_bigint()) {
                        hbigint::HBigInt*? nr = bigint_step(vm.heap, old_val.get_bigint(), is_inc);
                        if (catch nr) {
                            vm_set_range_error(vm, "BigInt is too large to allocate");
                            if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                            return (TVal){};
                        }
                        if (!vm_set_slot_bigint(vm, cur.bindings, &cur.bindings.prop_values()[idx], nr)) {
                            if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                            return (TVal){};
                        }
                        vm.heap.copy_slot_to_tval(ra, &cur.bindings.prop_values()[idx]);
                    } else {
                        double d = vm_to_number(vm,&old_val);
                        if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                        double new_d = d + (is_inc ? 1.0 : -1.0);
                        cur.bindings.prop_values()[idx].set_number(new_d);
                        vm.heap.set_reg_number(ra, new_d);
                    }
                    vm.heap.slot_stored(cur.bindings, &cur.bindings.prop_values()[idx]);
                    found = true;
                    // Cache only plain data slots (fastint/number path). BigInt
                    // slots are fine to cache too (guard re-reads value), but the
                    // fast path handles only fastint/number, so BigInt re-takes
                    // the slow path via the is_bigint fall-through above.
                    ic_env = cur;
                    ic_prop_idx = idx;
                    ic_store_ok = !fl.configurable;
                    break;
                }
                cur = cur.parent;
            }

            if (!found && ds.act.lex_env != ds.act.var_env) {
                int vidx = ds.act.var_env.bindings.find_prop_idx(key, ds.vm.heap);
                if (vidx >= 0) {
                    TVal old_val = ds.act.var_env.bindings.prop_values()[vidx].get();
                    hobject::PropFlags fl = ds.act.var_env.bindings.get_prop_flags((uint)vidx, ds.vm.heap);
                    if (!fl.is_accessor && fl.writable && !env::is_tdz_sentinel(&old_val)) {
                        if (!incdec_to_numeric(vm, &old_val)) {
                            if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                            return (TVal){};
                        }
                        hobject::PropValue* vslot = &ds.act.var_env.bindings.prop_values()[vidx];
                        if (old_val.is_fastint()) {
                            long v = old_val.get_fastint() + (is_inc ? 1L : -1L);
                            if (v >= types::FASTINT_MIN && v <= types::FASTINT_MAX) {
                                vslot.set_fastint(v);
                                vm.heap.set_reg_fastint(ra, v);
                            } else {
                                vslot.set_number((double)v);
                                vm.heap.set_reg_number(ra, (double)v);
                            }
                        } else if (old_val.is_bigint()) {
                            hbigint::HBigInt*? nr = bigint_step(vm.heap, old_val.get_bigint(), is_inc);
                            if (catch nr) {
                                vm_set_range_error(vm, "BigInt is too large to allocate");
                                if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                                return (TVal){};
                            }
                            if (!vm_set_slot_bigint(vm, ds.act.var_env.bindings, vslot, nr)) {
                                if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                                return (TVal){};
                            }
                            vm.heap.copy_slot_to_tval(ra, vslot);
                        } else {
                            double d = vm_to_number(vm,&old_val);
                            if (!vm_check_to_number_throw(vm, ds.act, &ds.curr_pc, &ds.needs_restart)) return vm_uncaught_error(vm, &vm.throw_value);
                            double new_d = d + (is_inc ? 1.0 : -1.0);
                            vslot.set_number(new_d);
                            vm.heap.set_reg_number(ra, new_d);
                        }
                        found = true;
                        ic_env = ds.act.var_env;
                        ic_prop_idx = vidx;
                        ic_store_ok = !fl.configurable;
                    }
                }
            }

            if (!found) {
                HString* name_hstr = (HString*)key;
                if (!vm_throw_error_fmt_str(vm, vm.heap.ref_err_proto, "%s is not defined", name_hstr, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                    return VM_ERROR~;
                }
                return (TVal){};
            }

            if (ds.var_ic_base != null && ic_env != null) {
                uint pc_off = (uint)(ds.curr_pc - 1 - ds.code_base);
                hobject::var_ic_fill(ds.var_ic_base + pc_off, (void*)ic_env, (void*)ic_env.bindings,
                                     ic_env.bindings.shape_id, (uint)ic_prop_idx,
                                     (void*)ds.act.lex_env, ic_store_ok, vm.heap);
            }
            return (TVal){};
        }

        default:
            return (TVal){};
    }
    return (TVal){};
}
