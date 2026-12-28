module boomkat::vm;

import boomkat::types;
import std::io;
import std::thread;
import boomkat::bytecode;
import boomkat::heap;
import boomkat::hobject;
import boomkat::hstring;
import boomkat::env;
import boomkat::builtins;

// ============================================================================
// Direct-threaded dispatch (feature THREADED_DISPATCH, on by default). The hot
// loops are dispatch-bound after op-count consolidation, with many trivial
// slot ops:
//
//   assign60 body: 4x(GETGLOBAL + PUTGLOBAL) + INC_GLOBAL + GETVAR + JMP_LT
//   fib34   body:  LDINT/SUBI/ADD + JMP_NLE compare-branch + CALL_VAR/RET
//   emptyloop:     INC_GLOBAL + GETVAR + JMP_LT
//
// The global-slot ops (GETGLOBAL/PUTGLOBAL/INC_GLOBAL/DEC_GLOBAL) thread their
// perf-all VarRef fast path: one props pointer compare + a direct slot
// load/store, no shape-id load, no env walk. Any IC miss / slow path bails to
// the switch.
//
// Design constraint: the hot fields (pc, handler table, regs base) are
// passed as DIRECT SCALAR ARGUMENTS so LLVM keeps them register-resident. Cold
// state (vm, act, code_base) rides behind one ColdCtx* pointer. Bundling the
// hot fields behind a struct pointer reloads them from memory every handler
// and regresses ~2x.
//
// That ColdCtx is the leading sub-struct of Dispatch, so the burst entry
// passes `&ds.cold` -- a fixed address the switch's own frame-change
// assignments keep current -- rather than materialising a bundle per
// instruction.
//
// Each handler ends in a TAIL CALL through g_threaded_table.fns[...], which at
// -O2 LLVM lowers to an indirect tail JUMP (br xN) -- computed-goto-style
// threading with no goto/musttail (which C3 lacks).
// ============================================================================

alias ThreadedHandlerFn = fn Instruction*(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold);

// The dispatch table travels as a handler argument, which keeps its address in
// a register across the whole burst: a table reached through its global symbol
// costs an address computation on every dispatch.
struct HandlerTable {
    ThreadedHandlerFn[TH_TABLE_SIZE] fns;
}

const usz TH_TABLE_SIZE = Opcode.LAST_OP.ordinal + 1;
HandlerTable g_threaded_table;
OnceFlag g_threaded_handlers_once;

fn void init_threaded_handlers() => g_threaded_handlers_once.call(&fill_threaded_handlers);

fn void fill_threaded_handlers() {
    for (usz i = 0; i < TH_TABLE_SIZE; i++) {
        g_threaded_table.fns[i] = &th_bailout;
    }
    // --- Tight-loop arith ops ---
    g_threaded_table.fns[Opcode.ADDI.ordinal]   = &th_addi;
    g_threaded_table.fns[Opcode.LDREG.ordinal]  = &th_ldreg;
    g_threaded_table.fns[Opcode.WIDE.ordinal]   = &th_wide;
    g_threaded_table.fns[Opcode.LDTHIS.ordinal] = &th_ldthis;

    // --- Recursion (fib) cheap ops ---
    g_threaded_table.fns[Opcode.LDINT.ordinal]  = &th_ldint;
    g_threaded_table.fns[Opcode.SUBI.ordinal]   = &th_subi;
    g_threaded_table.fns[Opcode.ADD.ordinal]    = &th_add;
    g_threaded_table.fns[Opcode.ADD_FUSED.ordinal] = &th_add_fused;
    g_threaded_table.fns[Opcode.EQ.ordinal]     = &th_eq;
    g_threaded_table.fns[Opcode.NEQ.ordinal]    = &th_eq;
    g_threaded_table.fns[Opcode.SEQ.ordinal]    = &th_eq;
    g_threaded_table.fns[Opcode.SNEQ.ordinal]   = &th_eq;
    g_threaded_table.fns[Opcode.LT.ordinal]     = &th_relational;
    g_threaded_table.fns[Opcode.LE.ordinal]     = &th_relational;
    g_threaded_table.fns[Opcode.GT.ordinal]     = &th_relational;
    g_threaded_table.fns[Opcode.GE.ordinal]     = &th_relational;
    g_threaded_table.fns[Opcode.LNOT.ordinal]   = &th_lnot;
    g_threaded_table.fns[Opcode.TYPEOF.ordinal] = &th_typeof;
    g_threaded_table.fns[Opcode.DECLVAR.ordinal] = &th_declvar;
    g_threaded_table.fns[Opcode.DECLVAR_HOIST.ordinal] = &th_declvar;
    g_threaded_table.fns[Opcode.INSTANCEOF.ordinal] = &th_instanceof;
    g_threaded_table.fns[Opcode.UNM.ordinal]    = &th_unm;
    g_threaded_table.fns[Opcode.INC.ordinal]    = &th_incdec;
    g_threaded_table.fns[Opcode.INC_LT.ordinal] = &th_inc_lt;
    g_threaded_table.fns[Opcode.DEC.ordinal]    = &th_incdec;
    for (Opcode op = Opcode.JMP_NLT; op.ordinal <= Opcode.JMP_SNEQ.ordinal; op = (Opcode)(op.ordinal + 1)) {
        g_threaded_table.fns[op.ordinal] = &th_cmp_branch;
    }
    for (Opcode op = Opcode.JMP_NLTI; op.ordinal <= Opcode.JMP_SNEQI.ordinal; op = (Opcode)(op.ordinal + 1)) {
        g_threaded_table.fns[op.ordinal] = &th_cmp_branch_i;
    }
    // The relations loops test most get a handler of their own for the fastint
    // pair; the shared one above takes everything else.
    g_threaded_table.fns[Opcode.JMP_EQ.ordinal]   = &th_jmp_eq;
    g_threaded_table.fns[Opcode.JMP_NEQ.ordinal]  = &th_jmp_eq;
    g_threaded_table.fns[Opcode.JMP_NULL.ordinal]  = &th_jmp_null;
    g_threaded_table.fns[Opcode.JMP_NNULL.ordinal] = &th_jmp_null;
    g_threaded_table.fns[Opcode.JMP_LT.ordinal]   = &th_jmp_lt;
    g_threaded_table.fns[Opcode.JMP_LE.ordinal]   = &th_jmp_le;
    g_threaded_table.fns[Opcode.JMP_GT.ordinal]   = &th_jmp_gt;
    g_threaded_table.fns[Opcode.JMP_GE.ordinal]   = &th_jmp_ge;
    g_threaded_table.fns[Opcode.JMP_NLT.ordinal]  = &th_jmp_nlt;
    g_threaded_table.fns[Opcode.JMP_NLE.ordinal]  = &th_jmp_nle;
    g_threaded_table.fns[Opcode.JMP_NGT.ordinal]  = &th_jmp_ngt;
    g_threaded_table.fns[Opcode.JMP_NGE.ordinal]  = &th_jmp_nge;
    g_threaded_table.fns[Opcode.JMP_LTI.ordinal]  = &th_jmp_lti;
    g_threaded_table.fns[Opcode.JMP_LEI.ordinal]  = &th_jmp_lei;
    g_threaded_table.fns[Opcode.JMP_GTI.ordinal]  = &th_jmp_gti;
    g_threaded_table.fns[Opcode.JMP_GEI.ordinal]  = &th_jmp_gei;
    g_threaded_table.fns[Opcode.JMP_NLTI.ordinal] = &th_jmp_nlti;
    g_threaded_table.fns[Opcode.JMP_NLEI.ordinal] = &th_jmp_nlei;
    g_threaded_table.fns[Opcode.JMP_NGTI.ordinal] = &th_jmp_ngti;
    g_threaded_table.fns[Opcode.JMP_NGEI.ordinal] = &th_jmp_ngei;
    // CALL threads only the guarded intrinsic array-push case. The plain call
    // forms enter lean compiled functions directly, and RET/RETUNDEF handle
    // guarded primitive and receiver-return pops between ordinary compiled
    // functions.
    g_threaded_table.fns[Opcode.RET.ordinal] = &th_ret;
    g_threaded_table.fns[Opcode.RETUNDEF.ordinal] = &th_retundef;
    g_threaded_table.fns[Opcode.CALL.ordinal] = &th_call;
    g_threaded_table.fns[Opcode.CALL_UNDEF_THIS.ordinal] = &th_call_undef_this;
    g_threaded_table.fns[Opcode.CALL_VAR.ordinal] = &th_call_var;
    g_threaded_table.fns[Opcode.APPLY_ARGS.ordinal] = &th_apply_args;
    g_threaded_table.fns[Opcode.CALL_GLOBAL.ordinal] = &th_call_global;
    g_threaded_table.fns[Opcode.TAILCALL_VAR.ordinal] = &th_tailcall_var;
    g_threaded_table.fns[Opcode.TAILCALL_GLOBAL.ordinal] = &th_tailcall_global;
    g_threaded_table.fns[Opcode.TAILCALL_CALL.ordinal] = &th_tailcall_call;
    g_threaded_table.fns[Opcode.TAILCALL_UNDEF_THIS.ordinal] = &th_tailcall_undef_this;

    // --- Assignment (g_assign) hot ops: perf-all global-slot opcodes ---
    g_threaded_table.fns[Opcode.GETGLOBAL.ordinal]  = &th_getglobal;
    g_threaded_table.fns[Opcode.PUTGLOBAL.ordinal]  = &th_putglobal;
    g_threaded_table.fns[Opcode.INC_GLOBAL.ordinal] = &th_inc_global;
    g_threaded_table.fns[Opcode.DEC_GLOBAL.ordinal] = &th_dec_global;

    // --- Variable access (VarIC shape and recycle-epoch path) ---
    g_threaded_table.fns[Opcode.GETVAR.ordinal]        = &th_getvar;
    g_threaded_table.fns[Opcode.GETCAP.ordinal]        = &th_getcap;
    g_threaded_table.fns[Opcode.PUTCAP.ordinal]        = &th_putcap;
    g_threaded_table.fns[Opcode.PUTCAP_SNAP.ordinal]   = &th_putcap;
    g_threaded_table.fns[Opcode.GETCELL.ordinal]       = &th_getcell;
    g_threaded_table.fns[Opcode.SETCELL.ordinal]       = &th_setcell;
    g_threaded_table.fns[Opcode.MOVECELL.ordinal]      = &th_movecell;
    g_threaded_table.fns[Opcode.PUTVAR_ASSIGN.ordinal] = &th_putvar_assign;
    g_threaded_table.fns[Opcode.PUTVAR_SNAP.ordinal]   = &th_putvar_snap;
    g_threaded_table.fns[Opcode.RESOLVEVAR.ordinal]    = &th_resolvevar;
    g_threaded_table.fns[Opcode.THROW_UNRESOLVED.ordinal] = &th_throw_unresolved;
    g_threaded_table.fns[Opcode.INC_VAR.ordinal]       = &th_inc_var;
    g_threaded_table.fns[Opcode.JUMP.ordinal]          = &th_jump;
    g_threaded_table.fns[Opcode.IF_FALSE.ordinal]      = &th_if;
    g_threaded_table.fns[Opcode.IF_TRUE.ordinal]       = &th_if;
    g_threaded_table.fns[Opcode.CLASS_SCALAR_GUARD.ordinal] = &th_class_scalar_guard;
    g_threaded_table.fns[Opcode.SUB.ordinal]           = &th_sub;
    g_threaded_table.fns[Opcode.MUL.ordinal]           = &th_mul;
    g_threaded_table.fns[Opcode.MULI.ordinal]          = &th_muli;
    g_threaded_table.fns[Opcode.DIV.ordinal]           = &th_div;
    g_threaded_table.fns[Opcode.MOD.ordinal]           = &th_mod;
    g_threaded_table.fns[Opcode.BAND.ordinal]          = &th_band;
    g_threaded_table.fns[Opcode.BANDI.ordinal] = &th_bandi;
    g_threaded_table.fns[Opcode.BOR.ordinal]           = &th_bor;
    g_threaded_table.fns[Opcode.BORI.ordinal] = &th_bori;
    g_threaded_table.fns[Opcode.BXOR.ordinal]          = &th_bxor;
    g_threaded_table.fns[Opcode.BXORI.ordinal] = &th_bxori;
    g_threaded_table.fns[Opcode.SHL.ordinal]           = &th_shl;
    g_threaded_table.fns[Opcode.SHLI.ordinal] = &th_shli;
    g_threaded_table.fns[Opcode.SHR.ordinal]           = &th_shr;
    g_threaded_table.fns[Opcode.SHRI.ordinal] = &th_shri;
    g_threaded_table.fns[Opcode.USHR.ordinal]          = &th_ushr;
    g_threaded_table.fns[Opcode.USHRI.ordinal] = &th_ushri;
    g_threaded_table.fns[Opcode.LDCONST.ordinal]       = &th_ldconst;
    g_threaded_table.fns[Opcode.LDUNDEF.ordinal]       = &th_ldundef;
    g_threaded_table.fns[Opcode.LDNULL.ordinal]        = &th_ldnull;
    g_threaded_table.fns[Opcode.LDTRUE.ordinal]        = &th_ldbool;
    g_threaded_table.fns[Opcode.LDFALSE.ordinal]       = &th_ldbool;
    g_threaded_table.fns[Opcode.TRY.ordinal]           = &th_try;
    g_threaded_table.fns[Opcode.ENDTRY.ordinal]        = &th_endtry;
    g_threaded_table.fns[Opcode.ITER_NEXT_FAST.ordinal] = &th_iter_next_intrinsic;
    g_threaded_table.fns[Opcode.ITER_ENTRY_FAST.ordinal] = &th_iter_entry_guard;
    g_threaded_table.fns[Opcode.ARRAY_PATTERN_GUARD.ordinal] = &th_array_pattern_guard;
    g_threaded_table.fns[Opcode.TONUMERIC.ordinal]     = &th_tonumeric;

    // --- Property access: IC hit path (bench_object / bench_property_lookup) ---
    g_threaded_table.fns[Opcode.GETPROP.ordinal]         = &th_getprop_array;
    g_threaded_table.fns[Opcode.GETPROP_CACHE.ordinal]   = &th_getprop_array;
    g_threaded_table.fns[Opcode.GETPROPC.ordinal]        = &th_getpropc;
    g_threaded_table.fns[Opcode.GETPROPC_CACHED.ordinal] = &th_getpropc_cached;
    g_threaded_table.fns[Opcode.PUTPROP.ordinal]         = &th_putprop;
    g_threaded_table.fns[Opcode.PUTPROPC.ordinal]        = &th_putpropc;
    g_threaded_table.fns[Opcode.GETTHISC.ordinal]        = &th_getthisc;
    g_threaded_table.fns[Opcode.GETPROP_SUPER.ordinal]   = &th_getprop_super;
    g_threaded_table.fns[Opcode.GETPROTO.ordinal]        = &th_getproto;
    g_threaded_table.fns[Opcode.PUTTHISC.ordinal]        = &th_putthisc;
    g_threaded_table.fns[Opcode.INITPROP.ordinal]        = &th_initprop_array;
    g_threaded_table.fns[Opcode.INITELEM.ordinal]        = &th_initelem;
    g_threaded_table.fns[Opcode.NEWARR.ordinal]          = &th_newarr;
    g_threaded_table.fns[Opcode.NEWARR_CONST.ordinal]    = &th_newarr_const;
    g_threaded_table.fns[Opcode.NEWARR_FILL.ordinal]     = &th_newarr_fill;
    g_threaded_table.fns[Opcode.NEW_OBJ.ordinal] = &th_new_obj;
    g_threaded_table.fns[Opcode.NEWOBJ.ordinal]          = &th_newobj;
    g_threaded_table.fns[Opcode.NEWOBJ_SHAPE.ordinal]    = &th_newobj;
    g_threaded_table.fns[Opcode.INIT_SLOT.ordinal]        = &th_init_slot;
}

// Bail: return the resume pc WITHOUT consuming *pc -- the switch loop
// re-decodes it.
fn Instruction* th_bailout(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) @noinline {
    return pc;
}

// There is no fall-off-the-end test: the compiler ends every function with an
// explicit RET or RETUNDEF, which the switch loop also relies on. The same
// rule lets a handler read the instruction after its own without a bound
// check, since only a return can be last.
macro Instruction* th_next(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction next = *pc;
    $if $feat(OP_PROFILE):
        opprof_thread_complete();
        opprof_thread_begin(next.op);
        opprof_note_func((CompiledFunction*)cold.act.func);
    $endif
    opprof_th_record(next.op);
    // Tail call -> indirect tail jump at -O2.
    return handlers.fns[next.op.ordinal](pc, handlers, regs, cold);
}

// Charge one backward jump against the GC safepoint budget, reporting whether
// the caller must bail to the switch.
//
// Running the safepoint here instead would put a call in every branch handler,
// which is what makes them non-leaf: LLVM then wraps each one in a four-pair
// stp/ldp frame that every taken back-edge pays, on handlers whose fast path
// is a compare and a pc add. The budget expires once per BWD_GC_INTERVAL
// back-edges, so handing that iteration to the switch (which charges the
// budget itself and runs the safepoint) is far cheaper than framing the
// common case. The budget is left untouched on a bail so the switch's own
// decrement is the one that fires.
//
// The interrupt budget is charged here for the same reason: threaded dispatch
// consumes the vast majority of back-edges, so a poll that only ran at switch
// sites would fire roughly BWD_GC_INTERVAL times too rarely, and a runaway
// loop could run tens of millions of iterations before the host's abort
// landed. Charging here (and bailing on the due flag) holds the poll cadence
// at INTERRUPT_BUDGET_INIT back-edges in both dispatch modes. The flag is only
// ever set for embedded runtimes or an installed poll callback.
macro bool th_bwd_edge_bails(ColdCtx* cold) @private {
    heap::Heap* h = cold.heap;
    if (h.bwd_gc_budget <= 1) return true;
    if (h.capi_interrupt_fn != null || h.capi_runtime != null) {
        vm_charge_interrupt(h);
        if (h.interrupt_due) return true;
    }
    h.bwd_gc_budget--;
    return false;
}

fn Instruction* th_addi(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    TVal* rb = regs + insn.b;
    if (!rb.is_fastint()) return pc;
    TVal* ra = regs + insn.a;
    long sum = rb.get_fastint() + (long)(ichar)insn.c;
    if (!types::fits_fastint(sum)) return pc;
    ra.set_fastint(sum);
    return th_next(pc + 1, handlers, regs, cold);
}

// Inline refcount helpers for property and binding slots, split into a test
// and a mutation.
//
// Registers hold no counts (Heap.in_register_segment), so a register store
// neither retains nor releases. A slot still does: calling Heap.decref from a
// threaded handler makes LLVM frame the whole function -- five stp/ldp pairs
// saving ten callee-saved registers on every instruction -- so the common
// case is done inline, which keeps the handler a leaf.
//
// The split matters: a handler that touches both a retain and a release must
// confirm the release is inlinable before mutating either, or a bail after a
// completed retain leaks the reference it took.

// A pinned string (builtin strings, well-known symbols, the small-int cache,
// interned constants) keeps a fixed refcount, so retaining or releasing one is
// a no-op. Only strings are counted.

macro void th_do_retain(TVal* v) @private {
    if (!v.is_refcounted()) return;
    void* p = v.get_heapptr();
    if (p == null) return;
    types::HeapHeader* h = (types::HeapHeader*)p;
    if (!h.is_pinned()) h.refcount++;
}

// True when the reference `slot` holds can be dropped with a plain decrement:
// the fast half of Heap.decref. A string the decrement would leave at its
// table level (1 interned, else 0) must be queued in the zero-count table,
// which only the switch's Heap.decref does.
macro bool th_can_release_slot(hobject::PropValue* slot) @private {
    TVal value = slot.get();
    if (!value.is_refcounted()) return true;
    void* p = value.get_heapptr();
    if (p == null) return true;
    hstring::HString* s = (hstring::HString*)p;
    types::HeapHeader* h = (types::HeapHeader*)p;
    return h.is_pinned() || h.refcount > (s.flags.is_interned ? 2u : 1u);
}

macro void th_do_release_slot(hobject::PropValue* slot) @private {
    TVal value = slot.get();
    if (!value.is_refcounted()) return;
    void* p = value.get_heapptr();
    if (p == null) return;
    types::HeapHeader* h = (types::HeapHeader*)p;
    if (!h.is_pinned()) h.refcount--;
}

// The switch shades a publication that needs tracing in this collection. Keep the
// threaded path free of calls into the collector after it mutates a register.
macro bool th_can_publish(heap::Heap* h, TVal value) @private {
    if (h.gc_phase != heap::GcPhase.MARK || !value.is_traced()) return true;
    if (value.is_envref()) return false;
    void* ptr = value.get_heapptr();
    return !h.gc_needs_mark((types::HeapHeader*)ptr);
}

// Copy `value` into register `a`. False when the copy needs the switch.
macro bool th_move(TVal* regs, uint a, TVal value, ColdCtx* cold) @private {
    TVal* ra = regs + a;
    // An inert value needs no publication, retain or tracking, and a register
    // that holds anything but a string has no count to release.
    if (value.is_inert() && !ra.is_refcounted()) {
        *ra = value;
        return true;
    }
    if (!th_can_publish(cold.heap, value)) return false;
    *ra = value;
    track_heap_store(cold.act, ra, a);
    return true;
}

fn Instruction* th_ldreg(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    if (!th_move(regs, pc.a, regs[pc.b], cold)) return pc;
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_ldthis(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    TVal value = cold.act.this_binding;
    // Derived-constructor TDZ errors and collector shading use the switch.
    if (env::is_tdz_sentinel(&value) || !th_can_publish(cold.heap, value)) return pc;
    TVal* ra = regs + pc.a;
    *ra = value;
    track_heap_store(cold.act, ra, (uint)pc.a);
    pc++;
    return th_next(pc, handlers, regs, cold);
}

// TRY and ENDTRY mirror dispatch_exceptions: push a catcher on entry and pop a
// finally-less one on normal exit. The catcher never allocates on the hot path
// (see catcher_acquire); an exhausted allocator falls back to the switch.
fn Instruction* th_try(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    uint finally_offset = bytecode::try_finally_offset(pc[1]);
    Vm* vm = cold.vm;
    Catcher* cat = catcher_acquire(vm.heap);
    if (cat == null) return pc;
    Activation* act = cold.act;
    cat.parent = (Catcher*)act.cat;
    cat.flags = insn.a;
    cat.thrown_val.set_undefined();
    cat.return_val.set_undefined();
    cat.pending_pc = null;
    cat.catch_pc = pc + (int)insn.get_bc();
    cat.finally_pc = finally_offset != 0 ? pc + (int)finally_offset : null;
    cat.endfinally_pc = null;
    cat.saved_lex_env = (void*)act.lex_env;
    vm.heap.shade_root_env(cat.saved_lex_env);
    act.cat = (void*)cat;
    return th_next(pc + 2, handlers, regs, cold);
}

fn Instruction* th_endtry(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Activation* act = cold.act;
    Catcher* cat = (Catcher*)act.cat;
    if (cat != null && cat.finally_pc == null) {
        act.cat = (void*)cat.parent;
        catcher_release(cold.heap, cat);
    }
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_array_pattern_guard(Instruction* pc, HandlerTable* handlers,
                                      TVal* regs, ColdCtx* cold) {
    return th_next(pc + (array_pattern_intrinsics(cold.vm) ? 2 : 1), handlers, regs, cold);
}

// Non-map sources keep their existing threaded iteration path.
fn Instruction* th_iter_entry_guard(Instruction* pc, HandlerTable* handlers,
                                    TVal* regs, ColdCtx* cold) {
    TVal iterator = regs[pc.b];
    if (iterator.is_object()
        && ((HObject*)iterator.get_heapptr()).get_class() == hobject::ObjClass.MAP_ITERATOR) return pc;
    return th_next(pc + 1, handlers, regs, cold);
}

// Keep guarded built-in iterator steps in threaded dispatch. Refusals return
// the original PC so the switch runs ITER_NEXT_FAST's full guard and protocol
// fallback. Array completion stays on the switch path because it releases the
// iterator target there; string completion has no owned target to release.
fn Instruction* th_iter_next_intrinsic(Instruction* pc, HandlerTable* handlers,
                                       TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    if (insn.a == insn.b || insn.a == insn.c) return pc;
    TVal* iterator_slot = regs + insn.b;
    TVal* next_slot = regs + insn.c;
    if (!iterator_slot.is_object() || !next_slot.is_object()) return pc;
    HObject* iterator = (HObject*)iterator_slot.get_heapptr();
    HObject* next_fn = (HObject*)next_slot.get_heapptr();
    if (iterator == null || iterator.is_proxy()
        || next_fn == null || !next_fn.is_callable()
        || next_fn.callable_kind() != hobject::CallableKind.BUILTIN_FN) return pc;

    int next_index = (*next_fn.extra_ptr()).func.builtin_fn_index;
    if (iterator.flags.obj_class == hobject::ObjClass.STRING_ITERATOR) {
        if (next_index != (int)builtins::Builtin.STRING_ITERATOR_NEXT.ordinal) return pc;
        hstring::HString* source = (*iterator.extra_ptr()).str_iter.string.borrow();
        if (source == null) return pc;
        uint index = (*iterator.extra_ptr()).str_iter.index;
        if (index >= source.unit_len()) return th_next(pc + 2, handlers, regs, cold);

        uint unit = source.unit_at(index);
        if (unit >= heap::UNIT_STR_CACHE_SIZE) return pc;
        hstring::HString* character = cold.heap.unit_strs[unit];
        if (character == null || !((types::HeapHeader*)character).is_pinned()) return pc;

        TVal* dest = regs + insn.a;
        dest.set_string_borrowed(character);
        track_heap_store(cold.act, dest, (uint)insn.a);
        (*iterator.extra_ptr()).str_iter.index = index + 1;
        return th_next(pc + 3, handlers, regs, cold);
    }

    // The kinds that read an element as is (`values`, and `keys` where it is the
    // element); `entries` allocates a pair and stays on the switch, as does
    // reaching the end, which releases the iterator's target. A step reads a
    // number, which needs no reference.
    HObject* target = (*iterator.extra_ptr()).iter.target;
    uint kind = (*iterator.extra_ptr()).iter.kind;
    uint index = (*iterator.extra_ptr()).iter.index;
    if (target == null || kind == 2) return pc;
    TVal value;
    uint resume;
    switch (iterator.flags.obj_class) {
        case hobject::ObjClass.ARRAY_ITERATOR:
            if (next_index != (int)builtins::Builtin.ARRAY_ITERATOR_NEXT.ordinal || kind != 0
                || target.flags.obj_class != hobject::ObjClass.ARRAY
                || target.is_proxy() || target.flags.has_indexed_named_prop
                || target.array_part() == null
                || index >= *target.array_len_ptr() || index >= target.array_size) return pc;
            value = target.array_part()[index].get();
            resume = index + 1;
        case hobject::ObjClass.SET_ITERATOR:
            if (next_index != (int)builtins::Builtin.SET_ITERATOR_NEXT.ordinal) return pc;
            uint slot = index;
            hobject::PropValue* entries = target.array_part();
            while (entries != null && slot < target.array_used && entries[slot].get().is_deleted()) slot++;
            if (entries == null || slot >= target.array_used) return pc;
            value = entries[slot].get();
            resume = slot + 1;
        case hobject::ObjClass.MAP_ITERATOR:
            if (next_index != (int)builtins::Builtin.MAP_ITERATOR_NEXT.ordinal) return pc;
            uint slot = index * 2;
            hobject::PropValue* entries = target.array_part();
            while (entries != null && slot < target.array_used && entries[slot].get().is_deleted()) slot += 2;
            if (entries == null || slot >= target.array_used) return pc;
            value = entries[kind == 1 ? slot : slot + 1].get();
            resume = slot / 2 + 1;
        default:
            return pc;
    }
    if (!value.is_fastint() && !value.is_number()) return pc;

    TVal* dest = regs + insn.a;
    *dest = value;
    (*iterator.extra_ptr()).iter.index = resume;

    // The third jump after ITER_NEXT_FAST goes to this step's consumer. It
    // handles for-of, destructuring elements, and array-rest collection.
    return th_next(pc + 3, handlers, regs, cold);
}

// A call of a native builtin, run as the switch runs it. A call while GC work
// is due bails, since the switch owns call safepoints. The call cannot be run
// again once it has, so a throw is left on the Vm for vm_dispatch to raise at
// the next instruction, and so is a call the builtin re-dispatches that the
// loop cannot enter (th_call_redispatched).
// The rest of a call a builtin re-dispatched over its own window: the callee,
// receiver and `nargs` arguments it left from `callee_reg` up, holding owned
// references the caller's frame now tracks. A lean callee is entered when
// th_enter_lean cannot bail, which it does only to release a temporary above
// the arguments; anything else is handed to vm_dispatch as a plain CALL, which
// is how the switch finishes a re-dispatched call.
fn Instruction* th_call_redispatched(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold,
                                     uint callee_reg, uint result_reg, uint nargs, bool dotcall = false) @private @noinline {
    Vm* vm = cold.vm;
    Activation* act = cold.act;
    uint window_end = callee_reg + 2 + nargs;
    TVal callee = regs[callee_reg];
    CompiledFunction* target = null;
    if (window_end <= vm.current_func.num_regs) {
        for (uint r = callee_reg; r < window_end; r++) track_heap_store(act, regs + r, r);
        // A function first reached through apply or call has not been through
        // the switch's call entry, which classifies it.
        if (callee.is_object()) {
            HObject* callee_obj = (HObject*)callee.get_heapptr();
            if (callee_obj != null && callee_obj.is_callable()
                && callee_obj.callable_kind() == hobject::CallableKind.COMPILED_FN) {
                CompiledFunction* classified = (*callee_obj.extra_ptr()).func.comp_func;
                if (classified != null) classified.classify_lean_call();
            }
        }
        target = th_lean_target(vm, callee, regs + callee_reg + 2, false);
    }
    TVal receiver = regs[callee_reg + 1];
    TVal this_value = th_undefined();
    bool this_valid = false;
    if (target != null) {
        if (receiver.is_heap_allocated()) {
            if (!receiver.is_object() || receiver.get_heapptr() == null) {
                target = null;
            } else if (!target.call_flags.ignores_this) {
                this_value = receiver;
                this_valid = true;
            }
        } else if (!target.call_flags.ignores_this) {
            target = null;
        }
    }
    // The function Function.prototype.call ran, for the optimizer's inlining (OptBuild.inline_candidate).
    if (target != null && dotcall) hobject::ic_note_dotcall(th_ic_at(cold, pc), target.func_index);
    if (target != null && th_call_gate(cold)) target = null;
    if (target == null) {
        vm.eval_redispatched = builtins::is_intrinsic_eval(callee);
        vm.threaded_call = { .op = Opcode.CALL, .a = result_reg, .b = callee_reg, .c = nargs };
        vm.threaded_handoff = ThreadedHandoff.CALL;
        return pc + 1;
    }
    return th_enter_lean(pc, handlers, regs, cold, target, callee_reg, result_reg, nargs, false, false,
                         this_value, this_valid);
}

// `undef_this` says the instruction passes an undefined receiver without
// storing it in the register above the callee (CALL_UNDEF_THIS).
fn Instruction* th_call_native(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold,
                               uint callee_reg, uint result_reg, uint nargs,
                               bool undef_this = false) @private @noinline {
    Vm* vm = cold.vm;
    TVal callee = regs[callee_reg];
    HObject* function = null;
    uint fn_idx;
    if (callee.is_lightfunc()) {
        fn_idx = (uint)(usz)callee.get_heapptr();
    } else {
        if (!callee.is_object()) { opprof_bail(NATIVE_KIND); return pc; }
        function = (HObject*)callee.get_heapptr();
        if (function == null || !function.is_callable()
            || function.callable_kind() != hobject::CallableKind.BUILTIN_FN
            || (*function.extra_ptr()).func.builtin_fn_index < 0) { opprof_bail(NATIVE_KIND); return pc; }
        fn_idx = (uint)(*function.extra_ptr()).func.builtin_fn_index;
    }
    if (cold.heap.gc_safepoint_due(true)) { opprof_bail(NATIVE_GATE); return pc; }

    // The builtin the site calls, for baseline code compiled before it ran there (Asm.math_site,
    // Asm.leaf_site), as vm::jit_leaf_call records it. Function.prototype.call's site records the
    // function it runs instead (th_call_redispatched), and a getter read's entry is the property's
    // (vm::jit_call_builtin).
$if $feat(SLJIT):
    if (cold.heap.jit_enabled && cold.ic_base != null && fn_idx != builtins::Builtin.FUNCTION_PROTO_CALL.ordinal
        && pc.op != Opcode.GETTHISC && pc.op != Opcode.GETPROPC && pc.op != Opcode.GETPROPC_CACHED) {
        hobject::ic_note_callee(th_ic_at(cold, pc), hobject::IC_BUILTIN_TARGET | fn_idx);
    }
$endif

    // The common case a leaf answers needs no frame and no context.
    builtins::LeafFn leaf = builtins::leaf_of(fn_idx);
    if (leaf != null && leaf(cold.heap, regs[callee_reg + 1], regs + callee_reg + 2, nargs, regs + result_reg)) {
        track_heap_store(cold.act, regs + result_reg, result_reg);
        return th_next(pc + 1, handlers, regs, cold);
    }

    Activation* act = cold.act;
    act.curr_pc = pc + 1;
    TVal* top = act.bottom + vm.current_func.num_regs + FRAME_SCRATCH_SLOTS;
    if (top > vm.valstack_top) vm.valstack_top = top;
    TVal result;
    result.set_undefined();
    TVal undefined_this = th_undefined();
    builtins::BuiltinContext ctx = call_context(cold, callee_reg, nargs, &result,
                                                this_val: undef_this ? &undefined_this : &regs[callee_reg + 1],
                                                callee: function);
    builtins::dispatch_builtin(fn_idx, &ctx);
    // The builtin may have moved the value stack.
    regs = act.bottom;
    *cold.regs_base_ptr = regs;
    if (ctx.should_throw) {
        vm.threaded_throw = ctx.throw_value;
        vm.threaded_handoff = ThreadedHandoff.THROW;
        return pc + 1;
    }
    if (ctx.needs_re_dispatch) {
        return th_call_redispatched(pc, handlers, regs, cold, callee_reg, result_reg, ctx.re_nargs,
                                    fn_idx == builtins::Builtin.FUNCTION_PROTO_CALL.ordinal);
    }
    cold.heap.store_builtin_result(regs + result_reg, &result);
    track_heap_store(act, regs + result_reg, result_reg);
    return th_next(pc + 1, handlers, regs, cold);
}

// The threaded call entry handles a call to a "lean" compiled function (see
// CompiledFunction.lean_call): one whose frame needs no scope object, arguments
// object, rest array, `this` coercion or lexical bridge, so pushing it is plain
// stores. Everything else, and every state that needs the collector's
// attention, bails to the switch, which runs the general entry.
//
// Like th_getvar, the handlers stay leaves: every test happens before the first
// mutation, and the only calls left are the tail jump into the callee.

const uint TH_CALL_BURST = 256;

fn TVal th_undefined() @private @inline {
    TVal v;
    v.set_undefined();
    return v;
}

// Whether a call must take the switch path: a collection is due, or one is
// marking and the frame's roots would need shading as they are published, or
// an interrupt poll is due (vm_call_poll_due), or the burst has entered
// TH_CALL_BURST calls without returning to the switch. With the JIT on every
// call takes the switch path, so the callee's frame is entered through Vm.run,
// which runs its native code.
macro bool th_call_gate(ColdCtx* cold) @private {
    Vm* vm = cold.vm;
    $if $feat(SLJIT):
        if (vm.heap.jit_enabled) return true;
    $endif
    if (vm.heap.gc_safepoint_due(true)) { opprof_bail(GATE_GC); return true; }
    if (vm_call_poll_due(vm.heap)) { opprof_bail(GATE_INTERRUPT); return true; }
    if (++cold.call_burst < TH_CALL_BURST) return false;
    cold.call_burst = 0;
    opprof_bail(GATE_BURST);
    return true;
}

// The lean compiled function `callee` names, or null when the call must take
// the general entry: not a compiled function, not (yet) classified lean, a
// `with` scope to splice, no activation slot or value-stack room for the frame.
// `bottom` is the callee's register window; `plain` says the receiver is
// undefined, which only a strict or this-ignoring callee can take as is.
// With `env`, a function that needs only its function scope created (env_call_ok) qualifies too.
fn CompiledFunction* th_lean_target(Vm* vm, TVal callee, TVal* bottom, bool plain, bool env = false) @private @inline {
    if (!callee.is_object()) { opprof_bail(NOT_COMPILED); return null; }
    HObject* function = (HObject*)callee.get_heapptr();
    if (function == null || !function.is_callable()
        || function.callable_kind() != hobject::CallableKind.COMPILED_FN) { opprof_bail(NOT_COMPILED); return null; }
    HObjectFunction* fd = &(*function.extra_ptr()).func;
    CompiledFunction* target = fd.comp_func;
    if (target == null || (!(plain ? target.call_flags.lean_plain : target.call_flags.lean_call)
                           && !(env && target.env_call_ok(plain)))) {
        opprof_bail(plain && target != null && target.call_flags.lean_call ? PLAIN_THIS : NOT_LEAN_FN);
        return null;
    }
    // A function's first run goes through the switch, which creates its caches.
    if (target.realm != vm.heap.realm || target.ic_entries == null) { opprof_bail(FIRST_RUN); return null; }
    EnvRecord* cap = fd.lex_env;
    if (fd.var_env == null || (cap != null && cap.is_with())
        || vm.activation_count >= vm.activation_capacity
        || (uint)(bottom - vm.valstack) + target.num_regs
            > (uint)(vm.valstack_end - vm.valstack)) { opprof_bail(FRAME); return null; }
    return target;
}

// Record `target` as a callee of the call instruction at `pc`.
macro void @note_callee(Instruction* pc, ColdCtx* cold, CompiledFunction* target) @private {
    hobject::ic_note_callee(th_ic_at(cold, pc), target.func_index);
}

// The function a forwarding call of the running frame `act` reaches, recorded on the call that
// entered the frame (hobject::ic_note_forward), whose caller frame's curr_pc follows it.
macro void @note_forward(Activation* act, CompiledFunction* target) @private {
    Activation* caller = act.parent;
    if (caller != null && caller.curr_pc != null) {
        CompiledFunction* cf = (CompiledFunction*)caller.func;
        if (cf.ic_entries != null && caller.curr_pc > cf.code && caller.curr_pc <= cf.code + cf.code_count) {
            usz at = (usz)(caller.curr_pc - cf.code) - 1;
            switch (cf.code[at].op) {
                case CALL: case CALL_UNDEF_THIS: case CALL_VAR: case CALL_GLOBAL: case NEW_OBJ: case CALL_S:
                    hobject::ic_note_forward(&((hobject::ICEntry*)cf.ic_entries)[at], target.func_index);
                default:
                    break;
            }
        }
    }
}

// Push the frame of a lean call and continue in its body. The caller has
// checked th_lean_target and th_call_gate, and has stored the callee in
// register `callee_reg`; `borrowed` says the register holds a binding's value
// without a reference of its own (see ACT_FLAG_BORROWED_CALLEE). A receiver
// object stays in the caller's tracked register and the frame borrows it
// (`this_valid`), so a method call has nothing to retain or release.
fn Instruction* th_enter_lean(Instruction* pc, HandlerTable* handlers, TVal* regs,
                              ColdCtx* cold, CompiledFunction* target,
                              uint callee_reg, uint result_reg, uint nargs,
                              bool borrowed, bool clear_this,
                              TVal this_value, bool this_valid,
                              HObject* new_target = null) @private @inline {
    TVal* bottom = regs + callee_reg + 2;
    if (@unlikely(th_publish_lean(pc, regs, cold, target, callee_reg, result_reg, nargs, borrowed, clear_this,
                                  this_value, this_valid, new_target))) {
        return th_enter_with_arguments(handlers, cold, cold.act, target,
                                       (HObject*)regs[callee_reg].get_heapptr(), bottom, nargs);
    }
    return th_next(target.code, handlers, bottom, cold);
}

// The frame publication of th_enter_lean, shared with the baseline tier's
// native calls. Returns whether the callee still needs its register
// `arguments` object built (th_enter_with_arguments).
fn bool th_publish_lean(Instruction* pc, TVal* regs, ColdCtx* cold, CompiledFunction* target,
                        uint callee_reg, uint result_reg, uint nargs,
                        bool borrowed, bool clear_this, TVal this_value, bool this_valid,
                        HObject* new_target, EnvRecord* own_env = null) @inline {
    Vm* vm = cold.vm;
    Activation* caller = cold.act;
    HObject* function = (HObject*)regs[callee_reg].get_heapptr();
    HObjectFunction* fd = &(*function.extra_ptr()).func;
    EnvRecord* env = fd.var_env;
    EnvRecord* cap = fd.lex_env;
    EnvRecord* lex = (cap == null || cap == env || !cap.flags.is_declarative) ? env : cap;
    // A function scope created for the call (@lean_publish) heads the chain as
    // try_fast_compiled_call places it.
    if (own_env != null) {
        lex = lex == env && !target.is_namebinding() ? own_env : resolve_call_lex_env(vm, function, target, own_env);
        env = own_env;
    }
    uint nregs = target.num_regs;
    TVal* bottom = regs + callee_reg + 2;

    // The frame takes over the caller's `this` slot and the window above the
    // arguments. Registers hold no counts, so a dead temporary there needs no
    // release; the frame's own stores overwrite it.
    if (clear_this) regs[callee_reg + 1].set_undefined();
    Activation* la = &vm.activations[vm.activation_count];
    la.parent = caller;
    la.func = target;
    la.var_env = env;
    la.lex_env = lex;
    la.cat = null;
    la.forin = null;
    la.async_gen_state = null;
    la.async_promise = null;
    la.new_target = new_target;
    la.curr_pc = target.code;
    la.bottom = bottom;
    la.retval = regs + result_reg;
    la.flags = 0;
    la.tv_func.set_object_borrowed(function);
    if (borrowed) {
        // A function calling itself keeps its own closure alive through the
        // caller's frame; any other callee needs the frame to root it.
        la.flags = ACT_FLAG_BORROWED_CALLEE;
        if (!caller.tv_func.is_object() || caller.tv_func.get_heapptr() != function) {
            la.flags |= ACT_FLAG_CALLEE_OWNED;
        }
    }
    la.heap_reg_count = 0;
    la.serial = ++vm.activation_serial;
    la.native_ret = null;
    la.caller_valstack_top = vm.valstack_top;
    la.this_binding = this_value;
    if (this_valid) la.flags |= ACT_FLAG_THIS_VALID;
    if (new_target != null) la.flags |= ACT_FLAG_CONSTRUCT;
    vm.activation_count++;
    if (own_env != null) {
        vm.heap.shade_root_env(env);
        vm.heap.shade_root_env(lex);
    }

    // Missing formals and every local start undefined; surplus arguments stay.
    // Two slots per iteration halves the loop's branches on every entry.
    TVal* fill = bottom + nargs;
    TVal* fill_end = bottom + nregs;
    for (; fill + 1 < fill_end; fill += 2) {
        fill[0].set_undefined();
        fill[1].set_undefined();
    }
    if (fill < fill_end) fill.set_undefined();

    if (target.call_flags.rest_length_only) {
        uint fixed = target.num_formals;
        bottom[fixed].set_fastint((long)(nargs > fixed ? nargs - fixed : 0));
    }

    caller.curr_pc = pc + 1;
    publish_frame_top(vm, bottom, nregs, nargs);
    vm.valstack_bottom = bottom;
    cold.act = la;
    cold.capture_refs = null;
    *cold.regs_base_ptr = bottom;
    if (target != vm.current_func) {
        // The switch's code and cache view follows vm.current_func when the
        // burst returns (Dispatch.sync_code).
        vm.current_func = target;
        th_bind_ic_bias(cold, target.code, target.ic_entries, target.var_ic_entries);
    }
    // The object is built once the frame is published, since building it can
    // run a collection step that scans the frame.
    return target.arguments_in_reg();
}

// Enter the body of a frame whose `arguments` object lives in a register. The
// call is out of line so the entry handlers stay leaves.
fn Instruction* th_enter_with_arguments(HandlerTable* handlers, ColdCtx* cold, Activation* la,
                                        CompiledFunction* target, HObject* function,
                                        TVal* bottom, uint nargs) @private @noinline {
    bind_register_arguments(cold.vm, la, target, function, bottom, nargs);
    return th_next(target.code, handlers, bottom, cold);
}

// The numeric case cannot invoke user conversion; other inputs retain their
// activation so ToPrimitive observes the ordinary call and exception context.
fn bool th_trivial_call(TVal* regs, ColdCtx* cold, CompiledFunction* target,
                       uint callee_reg, uint result_reg, uint nargs) @private @inline {
    TVal* args = regs + callee_reg + 2;
    TVal value;
    switch (target.call_flags.trivial_call) {
        case 1:
            value.set_undefined();
        case 2:
            uint index = target.code[0].a;
            if (index < nargs) { value = args[index]; }
            else { value.set_undefined(); }
        case 3:
            Instruction add = target.code[0];
            if (add.b >= nargs || add.c >= nargs) return false;
            TVal left = args[add.b];
            TVal right = args[add.c];
            if (left.is_fastint() && right.is_fastint()) {
                long sum = left.get_fastint() + right.get_fastint();
                if (types::fits_fastint(sum)) { value.set_fastint(sum); }
                else { value.set_number((double)sum); }
            } else if (left.is_numeric() && right.is_numeric()) {
                double l = left.is_fastint() ? (double)left.get_fastint() : left.get_number();
                double r = right.is_fastint() ? (double)right.get_fastint() : right.get_number();
                value.set_number(l + r);
            } else { return false; }
        default:
            return false;
    }
    TVal* dest = regs + result_reg;
    if (!th_can_publish(cold.heap, value)) return false;
    *dest = value;
    track_heap_store(cold.act, dest, result_reg);
    return true;
}

// A method call (`CALL`) on an object receiver the caller's frame tracks, or on
// a receiver that is not a heap value and a callee that never reads its `this`.
// The receiver stays in the caller's register, which roots it for the whole
// call, so the frame borrows it as its this_binding.
// How a lean call shape resolved: declined (left to the switch), a builtin
// for th_call_native, an IC to rearm, completed without a frame (a trivial
// callee), or the callee's frame published (ENTERED_ARGS: its register
// `arguments` object is still to be built). NO_CODE is the baseline tier's:
// the callee has no native code.
enum LeanCall : char { DECLINE, NATIVE, REARM, DONE, ENTERED, ENTERED_ARGS, NO_CODE }

// th_call_gate for the threaded handlers; the baseline tier's native calls
// test only the collector, since their nesting is bounded by their own depth
// cap instead of TH_CALL_BURST.
macro bool @lean_gate(ColdCtx* cold, bool $jit) @private {
    $if $jit:
        if (cold.heap.gc_safepoint_due(true)) { opprof_bail(GATE_GC); return true; }
        return false;
    $else
        return th_call_gate(cold);
    $endif
}

// Publish the frame once every test passed. The baseline tier enters only a
// callee with native code.
macro LeanCall @lean_publish(Instruction* pc, TVal* regs, ColdCtx* cold, CompiledFunction* target,
                             uint callee_reg, uint result_reg, uint nargs, bool borrowed, bool clear_this,
                             TVal this_value, bool this_valid, bool $jit) @private {
    $if $jit:
        if (target.jit_code == null) return NO_CODE;
        // A function that needs its function scope gets it here, before anything is published;
        // the allocation does not collect (the gate tested the collector).
        EnvRecord* own_env = null;
        if (target.flags.needs_env) {
            HObject* function = (HObject*)regs[callee_reg].get_heapptr();
            HObjectFunction* fd = &(*function.extra_ptr()).func;
            own_env = env::env_create_function_scope(cold.heap, fd.var_env, target.scope_capacity()) ?? null;
            if (own_env == null) return DECLINE;
        }
        return th_publish_lean(pc, regs, cold, target, callee_reg, result_reg, nargs, borrowed, clear_this,
                               this_value, this_valid, null, own_env) ? ENTERED_ARGS : ENTERED;
    $else
        return th_publish_lean(pc, regs, cold, target, callee_reg, result_reg, nargs, borrowed, clear_this,
                               this_value, this_valid, null) ? ENTERED_ARGS : ENTERED;
    $endif
}

// Continue a threaded handler after its call shape resolved.
macro Instruction* @lean_continue(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold,
                                  LeanCall outcome, uint callee_reg, uint result_reg, uint nargs) @private {
    switch (outcome) {
        case NATIVE: return th_call_native(pc, handlers, regs, cold, callee_reg, result_reg, nargs);
        case REARM: return th_var_rearm(pc, handlers, regs, cold);
        case DONE: return th_next(pc + 1, handlers, regs, cold);
        case ENTERED: return th_next(cold.vm.current_func.code, handlers, regs + callee_reg + 2, cold);
        case ENTERED_ARGS:
            return th_enter_with_arguments(handlers, cold, cold.act, cold.vm.current_func,
                                           (HObject*)regs[callee_reg].get_heapptr(), regs + callee_reg + 2, nargs);
        default: return pc;
    }
}

macro LeanCall @lean_call_method(Instruction* pc, TVal* regs, ColdCtx* cold, bool $jit) @private {
    Instruction insn = *pc;
    Vm* vm = cold.vm;
    CompiledFunction* target = th_lean_target(vm, regs[insn.b], regs + insn.b + 2, false, $jit);
    if (target == null) return NATIVE;
    @note_callee(pc, cold, target);
    TVal receiver = regs[insn.b + 1];
    bool this_valid = false;
    TVal this_value = th_undefined();
    if (receiver.is_heap_allocated()) {
        if (!receiver.is_object() || receiver.get_heapptr() == null
            || insn.b + 1 >= vm.current_func.num_regs
            || cold.act.heap_reg_count <= insn.b + 1) { opprof_bail(RECEIVER); return DECLINE; }
        if (!target.call_flags.ignores_this) {
            this_value = receiver;
            this_valid = true;
        }
    } else if (!target.call_flags.ignores_this) {
        opprof_bail(PLAIN_THIS);
        return DECLINE;
    }
    if (@lean_gate(cold, $jit)) return DECLINE;
    if (th_trivial_call(regs, cold, target, insn.b, insn.a, insn.c)) return DONE;
    return @lean_publish(pc, regs, cold, target, insn.b, insn.a, insn.c, false, false, this_value, this_valid, $jit);
}

fn Instruction* th_call(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    return @lean_continue(pc, handlers, regs, cold, @lean_call_method(pc, regs, cold, false), insn.b, insn.a, insn.c);
}

// `f.apply(x, arguments)` in a function whose arguments stay in its first registers, with the
// intrinsic apply and a lean compiled `f`: the frame's incoming arguments move straight into the
// callee window and the CALL_S that follows is entered here. Every check precedes the first
// write, so a bail leaves the registers for the switch; a bail after the rewrite resumes at the
// CALL_S, which finds the call already laid out.
fn Instruction* th_apply_args(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    return @apply_args(pc, handlers, regs, cold, false);
}

// th_apply_args, and with `$jit` the baseline tier's native call, which
// tests only the collector at the gate (@lean_gate).
macro Instruction* @apply_args(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold, bool $jit) @private {
    Instruction insn = *pc;
    Instruction call = pc[1];
    uint callee = insn.a;
    Activation* act = cold.act;
    TVal args_slot = regs[((CompiledFunction*)act.func).arguments_reg];
    if (call.op != Opcode.CALL_S || call.b != callee || !args_slot.is_fastint()
        || !builtins::is_intrinsic_apply(regs[callee])) return pc;
    CompiledFunction* target = th_lean_target(cold.vm, regs[callee + 1], regs + callee + 2, false);
    uint nargs = (uint)args_slot.get_fastint();
    if (target == null || nargs > target.num_regs) return pc;
    // The forwarded callee, for the optimizer's inlining (OptBuild.forward_candidate).
    @note_callee(pc, cold, target);
    @note_forward(act, target);
    TVal this_arg = regs[callee + 2];
    bool this_valid = false;
    if (this_arg.is_heap_allocated()) {
        if (!this_arg.is_object() || this_arg.get_heapptr() == null) return pc;
        this_valid = !target.call_flags.ignores_this;
    } else if (!target.call_flags.ignores_this) {
        return pc;
    }
    TVal* window = regs + callee + 2;
    if (!th_can_publish(cold.heap, regs[callee + 1]) || !th_can_publish(cold.heap, this_arg)) return pc;
    for (uint i = 0; i < nargs; i++) {
        if (!th_can_publish(cold.heap, regs[i])) return pc;
    }
    if (@lean_gate(cold, $jit)) return pc;

    regs[callee] = regs[callee + 1];
    regs[callee + 1] = this_arg;
    track_heap_store(act, regs + callee, callee);
    track_heap_store(act, regs + callee + 1, callee + 1);
    if (nargs == 0) window[0].set_undefined();
    for (uint i = 0; i < nargs; i++) {
        TVal value = regs[i];
        window[i] = value;
        track_heap_store(act, &window[i], callee + 2 + i);
    }
    regs[insn.c].set_fastint((long)nargs);
    return th_enter_lean(pc + 1, handlers, regs, cold, target, callee, call.a, nargs, false, !this_valid,
                         this_valid ? this_arg : th_undefined(), this_valid);
}

macro LeanCall @lean_call_undef_this(Instruction* pc, TVal* regs, ColdCtx* cold, bool $jit) @private {
    Instruction insn = *pc;
    if (@lean_gate(cold, $jit)) return DECLINE;
    CompiledFunction* target = th_lean_target(cold.vm, regs[insn.b], regs + insn.b + 2, true, $jit);
    if (target == null) return NATIVE;
    @note_callee(pc, cold, target);
    if (th_trivial_call(regs, cold, target, insn.b, insn.a, insn.c)) return DONE;
    return @lean_publish(pc, regs, cold, target, insn.b, insn.a, insn.c, false, true, th_undefined(), false, $jit);
}

fn Instruction* th_call_undef_this(Instruction* pc, HandlerTable* handlers,
                                   TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    LeanCall outcome = @lean_call_undef_this(pc, regs, cold, false);
    if (outcome == LeanCall.NATIVE) return th_call_native(pc, handlers, regs, cold, insn.b, insn.a, insn.c, true);
    return @lean_continue(pc, handlers, regs, cold, outcome, insn.b, insn.a, insn.c);
}

// The variable IC entry for the instruction at `pc` when it still describes the
// binding it was filled for: no layout move of an object with a cached slot
// pointer since the fill (see HObject.layout_moved). The handler has checked
// the lex_env chain head with th_var_ic_moved.
// The epoch is read from the heap because a handler can move a bound object's
// storage and then fall through to the next one. Null sends the handler to the
// switch.
macro hobject::VarICEntry* th_var_ic_hit(Instruction* pc, ColdCtx* cold) @private {
    return th_ic_epoch_hit(th_ic_entry(pc, cold), cold);
}

// Whether the entry was filled under another environment chain, which the
// handler hands to th_var_rearm before th_var_ic_hit. The rearm makes calls,
// so keeping it out of the handlers leaves variable reads without a frame.
macro bool th_var_ic_moved(Instruction* pc, ColdCtx* cold) @private {
    return th_ic_entry(pc, cold).search_head != (void*)cold.act.lex_env;
}

// Rearm the entry for the current chain and run the instruction again, or
// leave it to the switch when the cached binding no longer applies.
fn Instruction* th_var_rearm(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) @private @noinline {
    if (!var_ic_rearm(th_ic_entry(pc, cold), cold.act.lex_env, cold.heap)) return pc;
    return handlers.fns[pc.op.ordinal](pc, handlers, regs, cold);
}

// The same for a GETGLOBAL-family instruction. Global-scope code is compiled
// for one run and executes in a single activation, so its lex_env never
// differs from the one the entry was filled under and needs no compare.
macro hobject::VarICEntry* th_global_ic_hit(Instruction* pc, ColdCtx* cold) @private {
    return th_ic_epoch_hit(th_ic_entry(pc, cold), cold);
}

macro hobject::VarICEntry* th_ic_epoch_hit(hobject::VarICEntry* vic, ColdCtx* cold) @private {
    return (vic.recycle_epoch == cold.heap.shape_recycle_epoch && vic.slot_ptr != null) ? vic : null;
}

// Each instruction has one entry in each IC array, so an entry's address is a
// fixed multiple of the instruction's address plus a per-function bias.
const usz TH_VAR_IC_SCALE = hobject::VarICEntry::size / Instruction::size;
const usz TH_IC_SCALE = hobject::ICEntry::size / Instruction::size;

// Point the IC biases at the arrays of the function whose code starts at
// `code`. The caller has checked that both arrays exist.
macro void th_bind_ic_bias(ColdCtx* cold, Instruction* code, void* ic, void* var_ic) @private {
    cold.ic_bias = (usz)ic - (usz)code * TH_IC_SCALE;
    cold.var_ic_bias = (usz)var_ic - (usz)code * TH_VAR_IC_SCALE;
}

macro hobject::VarICEntry* th_ic_entry(Instruction* pc, ColdCtx* cold) @private {
    return (hobject::VarICEntry*)(cold.var_ic_bias + (usz)pc * TH_VAR_IC_SCALE);
}

// The flags a frame may carry and still be entered, replaced and returned
// from by the lean threaded handlers.
const uint TH_LEAN_FRAME_FLAGS = ACT_FLAG_BORROWED_CALLEE | ACT_FLAG_CALLEE_OWNED
    | ACT_FLAG_THIS_VALID | ACT_FLAG_TAIL_CALLED | ACT_FLAG_JIT_CALLED;

// The baseline tier rearms in place, then runs the same tests the threaded
// handler runs again after its rearm.
macro LeanCall @lean_call_var(Instruction* pc, TVal* regs, ColdCtx* cold, bool $jit) @private {
    Instruction insn = *pc;
    Vm* vm = cold.vm;
    Activation* act = cold.act;
    if (@lean_gate(cold, $jit)) return DECLINE;
    if (th_var_ic_moved(pc, cold)) {
        $if $jit:
            if (!var_ic_rearm(th_ic_entry(pc, cold), act.lex_env, cold.heap)) return DECLINE;
        $else
            return REARM;
        $endif
    }
    hobject::VarICEntry* vic = th_var_ic_hit(pc, cold);
    if (vic == null || vic.prop_flags.is_accessor) return DECLINE;
    TVal callee = vic.slot_ptr.get();
    if (env::is_tdz_sentinel(&callee)) return DECLINE;
    TVal* ra = regs + insn.a;
    CompiledFunction* target = th_lean_target(vm, callee, regs + insn.a + 2, true, $jit);
    if (target == null) return DECLINE;
    @note_callee(pc, cold, target);
    if (th_trivial_call(regs, cold, target, insn.a, insn.a, insn.b)) return DONE;
    $if $jit:
        if (target.jit_code == null) return NO_CODE;
    $endif
    // An object callee is not counted, so storing it needs no retain; a
    // binding that is not permanent can be reassigned during the call, so the
    // register is tracked and the frame roots its own reference.
    bool borrowed = is_permanent_env(vm, (EnvRecord*)vic.env);
    *ra = callee;
    if (!borrowed) track_heap_store(act, ra, insn.a);
    return @lean_publish(pc, regs, cold, target, insn.a, insn.a, insn.b, borrowed, true, th_undefined(), false, $jit);
}

fn Instruction* th_call_var(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    return @lean_continue(pc, handlers, regs, cold, @lean_call_var(pc, regs, cold, false), insn.a, insn.a, insn.b);
}

macro LeanCall @lean_call_global(Instruction* pc, TVal* regs, ColdCtx* cold, bool $jit) @private {
    Instruction insn = *pc;
    if (@lean_gate(cold, $jit)) return DECLINE;
    hobject::VarICEntry* gic = th_global_ic_hit(pc, cold);
    if (gic == null) return DECLINE;
    hobject::PropValue* pv = gic.slot_ptr;
    if (slot_is_tdz(pv)) return DECLINE;
    TVal callee = pv.get();
    CompiledFunction* target = th_lean_target(cold.vm, callee, regs + insn.a + 2, true, $jit);
    if (target == null) return DECLINE;
    @note_callee(pc, cold, target);
    if (th_trivial_call(regs, cold, target, insn.a, insn.a, insn.b)) return DONE;
    $if $jit:
        if (target.jit_code == null) return NO_CODE;
    $endif
    regs[insn.a] = callee;
    return @lean_publish(pc, regs, cold, target, insn.a, insn.a, insn.b, true, true, th_undefined(), false, $jit);
}

fn Instruction* th_call_global(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    return @lean_continue(pc, handlers, regs, cold, @lean_call_global(pc, regs, cold, false), insn.a, insn.a, insn.b);
}

// A frame that holds nothing a plain store cannot drop: no owned register, no
// owned `this`, no handler, no for-in state, and a caller to return to. Both a
// return and a tail call replace such a frame without a sweep.
macro bool th_frame_is_plain(Vm* vm, Activation* fa) @private {
    return fa.heap_reg_count == 0 && th_frame_is_replaceable(vm, fa);
}

// A frame a tail call can take over once it has released its tracked
// registers: plain apart from those.
macro bool th_frame_is_replaceable(Vm* vm, Activation* fa) @private {
    return vm.activation_count >= 2 && fa.retval != null
        && (fa.flags & ~TH_LEAN_FRAME_FLAGS) == 0
        && fa.cat == null && fa.forin == null
        && fa.func == vm.current_func
        && !((CompiledFunction*)fa.func).maps_formals();
}

// The register half of a tail call from a frame that tracks heap registers:
// every tracked register below the callee window is cleared, as the switch's
// takeover does. Registers hold no counts, so nothing is retained or
// released. The callee register is skipped.
fn void th_tail_release_regs(Vm* vm, Activation* fa, TVal* regs, uint callee_reg, uint nargs) @private @noinline {
    uint limit = callee_reg + 2;
    if (limit > fa.heap_reg_count) limit = fa.heap_reg_count;
    for (uint i = 0; i < limit; i++) {
        if (i == callee_reg) continue;
        regs[i].set_undefined();
    }
}

// A tail call to the lean function `callee` from a plain frame: the frame is
// reused instead of pushing one, so a chain of tail calls runs in constant
// stack (ECMA-262 proper tail calls). The arguments slide down to the frame's base and the
// callee returns straight to this frame's caller. The callee must be a
// permanent binding's value (see ACT_FLAG_BORROWED_CALLEE): its register is
// overwritten by the slide, so the frame roots it itself. Every test happens
// before the first mutation; anything that fails returns `pc` for the switch.
fn Instruction* th_enter_lean_tail(Instruction* pc, HandlerTable* handlers, TVal* regs,
                                   ColdCtx* cold, CompiledFunction* target,
                                   TVal callee, uint callee_reg, uint nargs,
                                   TVal this_value, bool this_valid) @private @inline {
    Vm* vm = cold.vm;
    // The general entry builds the rest value before retaining arguments for
    // frame replacement; this entry retains its complete argument window.
    if (target.call_flags.rest_length_only || target.arguments_in_reg()) return pc;
    Activation* fa = cold.act;
    if (!th_frame_is_replaceable(vm, fa) || ((CompiledFunction*)fa.func).is_eval_fn()) return pc;
    bool tracked = fa.heap_reg_count != 0;
    HObject* function = (HObject*)callee.get_heapptr();
    HObjectFunction* fd = &(*function.extra_ptr()).func;
    EnvRecord* env = fd.var_env;
    EnvRecord* cap = fd.lex_env;
    uint nregs = target.num_regs;
    TVal* args = regs + callee_reg + 2;

    if (tracked) th_tail_release_regs(vm, fa, regs, callee_reg, nargs);
    for (uint i = 0; i < nargs; i++) regs[i] = args[i];
    // Keep the replaced caller for stack traces, paused just past this call.
    vm.note_tail_caller(fa, fa.func, pc + 1, target);
    fa.func = target;
    fa.var_env = env;
    fa.lex_env = (cap == null || cap == env || !cap.flags.is_declarative) ? env : cap;
    fa.async_gen_state = null;
    fa.async_promise = null;
    fa.new_target = null;
    fa.curr_pc = target.code;
    fa.flags = ACT_FLAG_BORROWED_CALLEE | ACT_FLAG_CALLEE_OWNED | ACT_FLAG_TAIL_CALLED;
    if (this_valid) fa.flags |= ACT_FLAG_THIS_VALID;
    fa.tv_func.set_object_borrowed(function);
    fa.this_binding = this_value;
    fa.heap_reg_count = tracked ? nargs : 0;
    fa.serial = ++vm.activation_serial;
    fa.native_ret = null;

    TVal* fill = regs + nargs;
    TVal* fill_end = regs + nregs;
    for (; fill + 1 < fill_end; fill += 2) {
        fill[0].set_undefined();
        fill[1].set_undefined();
    }
    if (fill < fill_end) fill.set_undefined();

    publish_frame_top(vm, regs, nregs, nargs);
    cold.capture_refs = null;
    if (target != vm.current_func) {
        vm.current_func = target;
        th_bind_ic_bias(cold, target.code, target.ic_entries, target.var_ic_entries);
    }
    return th_next(target.code, handlers, regs, cold);
}

fn Instruction* th_tailcall_var(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    Vm* vm = cold.vm;
    if (th_call_gate(cold)) return pc;
    if (th_var_ic_moved(pc, cold)) return th_var_rearm(pc, handlers, regs, cold);
    hobject::VarICEntry* vic = th_var_ic_hit(pc, cold);
    if (vic == null || vic.prop_flags.is_accessor) return pc;
    TVal callee = vic.slot_ptr.get();
    if (env::is_tdz_sentinel(&callee) || !is_permanent_env(vm, (EnvRecord*)vic.env)) return pc;
    CompiledFunction* target = th_lean_target(vm, callee, regs, true);
    if (target == null) return pc;
    return th_enter_lean_tail(pc, handlers, regs, cold, target, callee, insn.a, insn.b, th_undefined(), false);
}

fn Instruction* th_tailcall_global(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    Vm* vm = cold.vm;
    if (th_call_gate(cold)) return pc;
    hobject::VarICEntry* gic = th_global_ic_hit(pc, cold);
    if (gic == null) return pc;
    hobject::PropValue* pv = gic.slot_ptr;
    if (slot_is_tdz(pv)) return pc;
    TVal callee = pv.get();
    CompiledFunction* target = th_lean_target(vm, callee, regs, true);
    if (target == null) return pc;
    return th_enter_lean_tail(pc, handlers, regs, cold, target, callee, insn.a, insn.b, th_undefined(), false);
}

fn Instruction* th_tailcall_undef_this(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    Vm* vm = cold.vm;
    if (th_call_gate(cold)) return pc;
    TVal callee = regs[insn.b];
    CompiledFunction* target = th_lean_target(vm, callee, regs, true);
    if (target == null) return pc;
    return th_enter_lean_tail(pc, handlers, regs, cold, target, callee, insn.b, insn.c, th_undefined(), false);
}

// A tail method call on an object receiver, which the new frame holds as its
// borrowed `this`: the caller's register that held it goes with the frame.
fn Instruction* th_tailcall_call(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    Vm* vm = cold.vm;
    TVal callee = regs[insn.b];
    CompiledFunction* target = th_lean_target(vm, callee, regs, false);
    // A builtin callee takes no frame to reuse: the switch makes it an
    // ordinary call whose result the return that follows hands back.
    if (target == null) return th_call_native(pc, handlers, regs, cold, insn.b, insn.a, insn.c);
    TVal receiver = regs[insn.b + 1];
    TVal this_value = th_undefined();
    bool this_valid = false;
    if (receiver.is_heap_allocated()) {
        if (!receiver.is_object() || receiver.get_heapptr() == null) return pc;
        if (!target.call_flags.ignores_this) {
            this_value = receiver;
            this_valid = true;
        }
    } else if (!target.call_flags.ignores_this) {
        return pc;
    }
    if (th_call_gate(cold)) return pc;
    return th_enter_lean_tail(pc, handlers, regs, cold, target, callee, insn.b, insn.c, this_value, this_valid);
}

fn Instruction* th_ldint(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    TVal* ra = regs + insn.a;
    ra.set_fastint((long)insn.get_sbc());
    pc++;
    {
        Instruction next = *pc;
        if ((next.op == Opcode.GETPROP || next.op == Opcode.GETPROP_CACHE)
            && next.c == insn.a && next.a != insn.a && next.b != insn.a) {
            // GETPROP_CACHE's key write-back is a no-op for a fastint key, so
            // both opcodes share this path.
            // Reuse the decoded immediate for the common numeric dense-array
            // hit. Heap values and every semantic edge keep GETPROP's handler.
            TVal* base = regs + next.b;
            if (base.is_object()) {
                HObject* array = (HObject*)base.get_heapptr();
                long index = (long)insn.get_sbc();
                if (array != null && !array.is_proxy()
                    && array.get_class() == hobject::ObjClass.ARRAY
                    && index >= 0 && index < (long)array.array_size
                    && index < (long)*array.array_len_ptr()) {
                    hobject::PropValue* elements = array.array_part();
                    if (elements != null) {
                        TVal value = elements[index].get();
                        if (value.is_fastint() || value.is_number()) {
                            TVal* destination = regs + next.a;
                            *destination = value;
                            return th_next(pc + 1, handlers, regs, cold);
                        }
                    }
                }
            }
        }
    }
    return th_next(pc, handlers, regs, cold);
}

fn Instruction* th_subi(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    TVal* rb = regs + insn.b;
    if (!rb.is_fastint()) return pc; // bigint / coercion / throw -> switch
    TVal* ra = regs + insn.a;
    long diff = rb.get_fastint() - (long)(ichar)insn.c;
    if (!types::fits_fastint(diff)) return pc;
    ra.set_fastint(diff);
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_incdec(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    TVal* value = regs + pc.a;
    if (!value.is_fastint()) return pc;
    long next = value.get_fastint() + (pc.op == Opcode.DEC ? -1L : 1L);
    if (!types::fits_fastint(next)) return pc;
    value.set_fastint(next);
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_inc_lt(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    TVal* value = regs + pc.a;
    Instruction* branch = pc + 1;
    TVal* bound = regs + branch.c;
    if (!types::both_fastint(value, bound)) return th_inc_lt_number(pc, handlers, regs, cold);
    long next = value.get_fastint() + 1;
    if (!types::fits_fastint(next)) return pc;
    value.set_fastint(next);
    // A safepoint resumes at the ordinary comparison, after the increment.
    $if $feat(OP_PROFILE):
        opprof_thread_complete();
        opprof_thread_begin(branch.op, true);
    $endif
    return th_branch_if(next < bound.get_fastint(), branch, handlers, regs, cold);
}

fn Instruction* th_inc_lt_number(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) @private @inline {
    TVal* value = regs + pc.a;
    Instruction* branch = pc + 1;
    TVal* bound = regs + branch.c;
    double limit, next;
    if (!th_numeric_operand(bound, &limit)) return th_incdec(pc, handlers, regs, cold);
    if (value.is_fastint()) {
        long integer = value.get_fastint() + 1;
        if (!types::fits_fastint(integer)) return pc;
        value.set_fastint(integer);
        next = (double)integer;
    } else if (value.is_number()) {
        next = value.get_number() + 1.0;
        value.set_number(next);
    } else {
        return th_incdec(pc, handlers, regs, cold);
    }
    $if $feat(OP_PROFILE):
        opprof_thread_complete();
        opprof_thread_begin(branch.op, true);
    $endif
    return th_branch_if(next < limit, branch, handlers, regs, cold);
}

// Numeric binary operators on plain numbers. Operands that need ToPrimitive,
// BigInt handling or string coercion return to the switch, which owns every
// path that can call user code or throw. Each handler releases the destination
// only after the operand checks pass, so a refusal leaves the registers intact.
// A boolean converts to 0 or 1 without calling anything, and wasm2js adds one
// for every 64-bit carry (`hi + (lo >>> 0 < x >>> 0)`).
macro bool th_numeric_operand(TVal* v, double* out) {
    if (v.is_fastint()) { *out = (double)v.get_fastint(); return true; }
    if (v.is_number()) { *out = v.get_number(); return true; }
    if (v.is_boolean()) { *out = v.get_boolean() ? 1.0 : 0.0; return true; }
    return false;
}

// The end of the running function's code, for the callers that scan ahead.
macro Instruction* th_code_end(ColdCtx* cold) @private {
    CompiledFunction* f = cold.vm.current_func;
    return f.code + f.code_count;
}

// The concatenations that need no coercion. Any other operand pair, and a
// result past the string length cap, leave the registers alone and go to the
// switch, which coerces or raises the RangeError.
fn Instruction* th_add_concat(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    HString* left = plain_string_of(regs + pc.b);
    HString* right = plain_string_of(regs + pc.c);
    if (left != null && right != null) {
        HString* cached = cold.heap.cached_concat_string(left, right);
        if (cached != null) {
            TVal value;
            value.set_string_borrowed(cached);
            return th_publish_read(pc, handlers, regs, cold, value);
        }
    }
    return th_add_concat_slow(pc, handlers, regs, cold);
}

// Allocation, accumulation and coercion refusals keep their call frame here.
fn Instruction* th_add_concat_slow(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) @private @noinline {
    Instruction insn = *pc;
    ConcatStatus status = vm_concat_add(cold.vm, cold.act, regs + insn.a, regs + insn.b, regs + insn.c,
                                        (uint)insn.a, pc + 1, th_code_end(cold));
    if (status != ConcatStatus.DONE) return pc;
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_add_fused(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction first = pc[0];
    Instruction second = pc[1];
    TVal* left = regs + first.b;
    TVal* right = regs + first.c;
    if (!types::both_fastint(left, right)) return th_add_numeric(pc, handlers, regs, cold, true);
    long sum = left.get_fastint() + right.get_fastint();
    if (!types::fits_fastint(sum)) return pc;
    TVal* intermediate = regs + first.a;
    intermediate.set_fastint(sum);
    uint other = second.b == first.a ? second.c : second.b;
    if (regs[other].is_fastint()) {
        long total = sum + regs[other].get_fastint();
        TVal* result = regs + second.a;
        if (types::fits_fastint(total)) {
            result.set_fastint(total);
            $if $feat(OP_PROFILE):
                opprof_thread_complete();
                opprof_record(second.op, true, true);
            $endif
            return th_next(pc + 2, handlers, regs, cold);
        }
    }
    return th_finish_add_numeric(pc, handlers, regs, cold, (double)sum);
}

// The first result is published. The second destination can hold the last
// reference to a string, so a release requiring destruction resumes there.
fn Instruction* th_finish_add_numeric(Instruction* pc, HandlerTable* handlers,
    TVal* regs, ColdCtx* cold, double sum) @private @inline {
    Instruction first = pc[0];
    Instruction second = pc[1];
    $if $feat(OP_PROFILE): opprof_thread_complete(); $endif
    uint other = second.b == first.a ? second.c : second.b;
    double value = sum;
    if (other != first.a && !th_numeric_operand(regs + other, &value)) {
        return th_next(pc + 1, handlers, regs, cold);
    }
    TVal* result = regs + second.a;
    double total = second.b == first.a ? sum + value : value + sum;
    result.set_number(total);
    $if $feat(OP_PROFILE): opprof_record(second.op, true, true); $endif
    return th_next(pc + 2, handlers, regs, cold);
}

fn Instruction* th_add(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    TVal* rb = regs + insn.b;
    TVal* rc = regs + insn.c;
    TVal* ra = regs + insn.a;
    if (types::both_fastint(rb, rc)) {
        long sum = rb.get_fastint() + rc.get_fastint();
        if (!types::fits_fastint(sum)) return pc;
        ra.set_fastint(sum);
        return th_next(pc + 1, handlers, regs, cold);
    }
    return th_add_numeric(pc, handlers, regs, cold, false);
}

fn Instruction* th_add_numeric(Instruction* pc, HandlerTable* handlers,
    TVal* regs, ColdCtx* cold, bool fused) @private @inline {
    Instruction insn = *pc;
    TVal* rb = regs + insn.b;
    TVal* rc = regs + insn.c;
    TVal* ra = regs + insn.a;
    // Object ToPrimitive and BigInt use the switch. A double operand is
    // handled here too: adding two numbers cannot call user code or throw, so
    // there is nothing for the switch's coercion machinery to guard.
    double x; double y;
    if (!th_numeric_operand(rb, &x) || !th_numeric_operand(rc, &y)) {
        return th_add_concat(pc, handlers, regs, cold);
    }
    ra.set_number(x + y);
    if (fused) return th_finish_add_numeric(pc, handlers, regs, cold, ra.get_number());
    return th_next(pc + 1, handlers, regs, cold);
}

// EQ, NEQ, SEQ and SNEQ agree on the operands decided here, so one handler
// serves all four: two fastints compare by value, any other pair of equal
// non-number bit patterns is the same value, and two distinct interned strings
// differ. Everything else, including numbers (NaN) and the coercing cases of
// the loose forms, goes to the switch.
// Strict equality where it needs no string or BigInt contents: ORDER_EQ,
// ORDER_UN for unequal, or TH_EQ_UNKNOWN. Numbers compare by value; any other
// pair of values of different types, or of the same identity-compared type
// (object, symbol, boolean, null, undefined), compares by bits. Distinct
// interned strings differ.
const uint TH_EQ_UNKNOWN = 4;

fn uint th_strict_order(TVal* b, TVal* c) @private {
    if (types::both_fastint(b, c)) return b.get_fastint() == c.get_fastint() ? ORDER_EQ : ORDER_UN;
    bool b_num = b.is_fastint() || b.is_number();
    bool c_num = c.is_fastint() || c.is_number();
    if (b_num || c_num) {
        if (b_num != c_num) return ORDER_UN;
        return tval_numeric_to_double(b) == tval_numeric_to_double(c) ? ORDER_EQ : ORDER_UN;
    }
    $if !types::USE_NANBOX:
        // A boolean occupies one byte; the rest of its union payload is unused.
        if (b.is_boolean() && c.is_boolean()) {
            return b.get_boolean() == c.get_boolean() ? ORDER_EQ : ORDER_UN;
        }
    $endif
    if (b.same_bits(c)) return ORDER_EQ;
    if (b.is_string() && c.is_string()) {
        return ((HString*)b.get_heapptr()).flags.is_interned && ((HString*)c.get_heapptr()).flags.is_interned
            ? ORDER_UN : TH_EQ_UNKNOWN;
    }
    if (b.is_bigint() && c.is_bigint()) return TH_EQ_UNKNOWN;
    return ORDER_UN;
}

// Loose equality agrees with strict equality on operands of one type, and
// null and undefined equal each other and nothing else, except the realm's
// [[IsHTMLDDA]] object (ES2024 B.3.6). Other mixed pairs coerce and go to the
// switch.
fn uint th_loose_order(TVal* b, TVal* c, heap::Heap* heap) @private {
    if (b.is_nullish() || c.is_nullish()) {
        if (b.is_nullish() && c.is_nullish()) return ORDER_EQ;
        TVal* other = b.is_nullish() ? c : b;
        return other.is_object() && other.get_heapptr() == (void*)heap.htmldda_obj ? ORDER_EQ : ORDER_UN;
    }
    if (b.get_tag() != c.get_tag() && !((b.is_fastint() || b.is_number()) && (c.is_fastint() || c.is_number()))) {
        return TH_EQ_UNKNOWN;
    }
    return th_strict_order(b, c);
}

fn Instruction* th_eq(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    TVal* rb = regs + insn.b;
    TVal* rc = regs + insn.c;
    TVal* ra = regs + insn.a;
    bool strict = insn.op == Opcode.SEQ || insn.op == Opcode.SNEQ;
    uint order = strict ? th_strict_order(rb, rc) : th_loose_order(rb, rc, cold.heap);
    if (order == TH_EQ_UNKNOWN) return pc;
    ra.set_boolean((order == ORDER_EQ) != (insn.op == Opcode.NEQ || insn.op == Opcode.SNEQ));
    return th_next(pc + 1, handlers, regs, cold);
}

// LT, LE, GT and GE on two numbers. Anything else may coerce through user
// code, and goes to the switch.
fn Instruction* th_relational(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    TVal* rb = regs + insn.b;
    TVal* rc = regs + insn.c;
    TVal* ra = regs + insn.a;
    uint order;
    if (types::both_fastint(rb, rc)) {
        order = th_order_int(rb.get_fastint(), rc.get_fastint());
    } else {
        double x; double y;
        if (!th_numeric_operand(rb, &x) || !th_numeric_operand(rc, &y)) return pc;
        order = th_order_num(x, y);
    }
    // LT..GE take the same rows as JMP_LT..JMP_GE.
    ra.set_boolean(((CMP_BRANCH_ON[insn.op.ordinal - Opcode.LT.ordinal + 4] >> order) & 1) != 0);
    return th_next(pc + 1, handlers, regs, cold);
}

// `v instanceof F` for an ordinary function F that inherits the intrinsic
// @@hasInstance: OrdinaryHasInstance, with both lookups answered by the
// megamorphic cache. Anything else, or a cache miss, takes the switch.
// `v instanceof F` for a plain function F. A primitive `v` is answered without
// reading F.prototype (OrdinaryHasInstance step 3).
fn Instruction* th_instanceof(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    TVal* rb = regs + pc.b;
    TVal* rc = regs + pc.c;
    if (!rc.is_object()) return pc;
    heap::Heap* h = cold.heap;
    HObject* rfunc = (HObject*)rc.get_heapptr();
    if (!hobject::uses_default_has_instance(h, rfunc)) return pc;
    // A lightfunc is an object that the switch promotes before the walk.
    if (rb.is_lightfunc()) return pc;
    if (!rb.is_object()) {
        TVal* ra = regs + pc.a;
        ra.set_boolean(false);
        return th_next(pc + 1, handlers, regs, cold);
    }
    hobject::MegamorphicEntry* me;
    hobject::PropValue* slot = hobject::mega_cache_lookup(h, rfunc, (void*)h.strs[heap::BuiltinStr.PROTOTYPE], &me);
    if (slot == null || me.is_accessor) return pc;
    TVal proto = slot.get();
    if (!proto.is_object()) return pc;
    HObject* probe = (HObject*)proto.get_heapptr();
    bool found = false;
    HObject* cur = (HObject*)rb.get_heapptr();
    for (uint depth = 0; depth < hobject::MAX_PROTO_DEPTH; depth++) {
        if (cur.is_proxy()) return pc;
        cur = cur.prototype;
        if (cur == null) break;
        if (cur == probe) { found = true; break; }
    }
    TVal* ra = regs + pc.a;
    ra.set_boolean(found);
    return th_next(pc + 1, handlers, regs, cold);
}

// DECLVAR and DECLVAR_HOIST into a fresh function scope, which every call
// declares on the same shapes: the site's cache names the shape the scope is
// on before the key is added and the one the append moves it to.
fn Instruction* th_declvar(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Vm* vm = cold.vm;
    CompiledFunction* f = vm.current_func;
    EnvRecord* env = cold.act.var_env;
    if (f.ic_entries == null || env == null || !env.flags.is_function_scope || env.flags.is_with
        || f.is_eval_fn()) return pc;
    uint bc = pc.get_bc();
    if (bc >= f.const_count || !f.constants[bc].is_string()) return pc;
    void* key = f.constants[bc].get_heapptr();
    HObject* b = env.bindings;
    hobject::ICEntry* ic = th_ic_at(cold, pc);
    if (ic.prop_idx != hobject::IC_PROP_ABSENT || ic.prop_flags != hobject::PROP_FLAGS_WE
        || ic.key.borrow() != key || ic.shape_id != b.shape_id
        || ic.shape_gen != cold.heap.shape_recycle_epoch || b.prop_hash != null) return pc;
    TVal* value = regs + pc.a;
    // A var binding is not configurable, which get_prop_flags reads from the
    // shape only once the object is marked as holding such a property.
    if (value.is_heap_allocated()) {
        if (!b.append_cached_prop(ic, *value, cold.heap)) return pc;
        b.flags.has_nondefault_flags = true;
        return th_next(pc + 1, handlers, regs, cold);
    }
    if (b.prop_count >= b.prop_capacity) return pc;
    if (b.gc.prototype_observed) cold.heap.bump_prototype_epoch(b);
    b.flags.has_nondefault_flags = true;
    hobject::PropValue* slot = &b.prop_values()[b.prop_count];
    *slot = (hobject::PropValue)*value;
    b.prop_count++;
    b.shape_id = ic.absent_next_shape;
    return th_next(pc + 1, handlers, regs, cold);
}

// The typeof names are builtin strings, stored as th_ldconst stores a string
// constant.
fn Instruction* th_typeof(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    TVal value;
    value.set_string_borrowed(typeof_string(cold.vm, regs + pc.b));
    TVal* ra = regs + pc.a;
    if (!th_can_publish(cold.heap, value)) return pc;
    *ra = value;
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_lnot(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    TVal* ra = regs + pc.a;
    bool value = !is_truthy(regs + pc.b, cold.heap);
    ra.set_boolean(value);
    return th_next(pc + 1, handlers, regs, cold);
}

// Negation of a number. A fastint zero negates to -0, which is not a fastint.
fn Instruction* th_unm(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    TVal* rb = regs + pc.b;
    TVal* ra = regs + pc.a;
    double x;
    if (!th_numeric_operand(rb, &x)) return pc;
    long n = rb.is_fastint() ? rb.get_fastint() : 0;
    if (n != 0 && types::fits_fastint(-n)) {
        ra.set_fastint(-n);
    } else {
        ra.set_number(-x);
    }
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_sub(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    TVal* rb = regs + insn.b;
    TVal* rc = regs + insn.c;
    TVal* ra = regs + insn.a;
    if (types::both_fastint(rb, rc)) {
        long diff = rb.get_fastint() - rc.get_fastint();
        if (!types::fits_fastint(diff)) return pc;
        ra.set_fastint(diff);
        return th_next(pc + 1, handlers, regs, cold);
    }
    double x; double y;
    if (!th_numeric_operand(rb, &x) || !th_numeric_operand(rc, &y)) return pc;
    ra.set_number(x - y);
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_mul(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    TVal* rb = regs + insn.b;
    TVal* rc = regs + insn.c;
    TVal* ra = regs + insn.a;
    if (types::both_fastint(rb, rc)) {
        long x = rb.get_fastint();
        long y = rc.get_fastint();
        // Operands within 31 bits keep the product inside a signed 64-bit long.
        if (x < -0x40000000L || x > 0x3FFFFFFFL || y < -0x40000000L || y > 0x3FFFFFFFL) return pc;
        long product = x * y;
        // A zero product of opposite-signed operands is -0, which no fastint holds.
        if ((product == 0 && (x ^ y) < 0) || !types::fits_fastint(product)) return pc;
        ra.set_fastint(product);
        return th_next(pc + 1, handlers, regs, cold);
    }
    double x; double y;
    if (!th_numeric_operand(rb, &x) || !th_numeric_operand(rc, &y)) return pc;
    ra.set_number(x * y);
    return th_next(pc + 1, handlers, regs, cold);
}

// The quotient is always a double, matching the switch, so there is no
// fastint path to take.
fn Instruction* th_div(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    TVal* ra = regs + insn.a;
    long quotient;
    if (types::exact_fastint_quotient(regs + insn.b, regs + insn.c, &quotient)) {
        ra.set_fastint(quotient);
        return th_next(pc + 1, handlers, regs, cold);
    }
    double x; double y;
    if (!th_numeric_operand(regs + insn.b, &x) || !th_numeric_operand(regs + insn.c, &y)) return pc;
    ra.set_number(x / y);
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_muli(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    TVal* rb = regs + insn.b;
    TVal* ra = regs + insn.a;
    if (!rb.is_fastint()) return pc;
    long x = rb.get_fastint();
    long y = (long)(ichar)insn.c;
    // Operands within 31 bits keep the product inside a signed 64-bit long.
    if (x < -0x40000000L || x > 0x3FFFFFFFL) return pc;
    long product = x * y;
    // A zero product of opposite-signed operands is -0, which no fastint holds.
    if ((product == 0 && (x ^ y) < 0) || !types::fits_fastint(product)) return pc;
    ra.set_fastint(product);
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_mod(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    TVal* rb = regs + insn.b;
    TVal* rc = regs + insn.c;
    TVal* ra = regs + insn.a;
    if (!types::both_fastint(rb, rc)) return pc;
    long x = rb.get_fastint();
    long y = rc.get_fastint();
    // A negative dividend can yield -0 and a zero divisor yields NaN.
    if (x < 0 || y <= 0) return pc;
    ra.set_fastint(x % y);
    return th_next(pc + 1, handlers, regs, cold);
}

// Bitwise operators on fastint operands. ToInt32 of an integer is its low 32
// bits, which the (int) cast takes directly.
macro Instruction* th_bitop($op, $imm, Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) @private {
    Instruction insn = *pc;
    TVal* rb = regs + insn.b;
    TVal* ra = regs + insn.a;
    int y;
    $if $imm:
        if (!rb.is_fastint()) return pc;
        y = (int)(insn.c & 0xFF);
    $else
        TVal* rc = regs + insn.c;
        if (!types::both_fastint(rb, rc)) return pc;
        y = (int)rc.get_fastint();
    $endif
    ra.set_fastint(th_int32_op($op, (int)rb.get_fastint(), y));
    return th_next(pc + 1, handlers, regs, cold);
}

macro long th_int32_op(Opcode op, int x, int y) @private {
    switch (op) {
        case Opcode.BAND: return (long)(x & y);
        case Opcode.BOR:  return (long)(x | y);
        case Opcode.BXOR: return (long)(x ^ y);
        case Opcode.SHL:  return (long)(x << (y & 0x1F));
        case Opcode.SHR:  return (long)(x >> (y & 0x1F));
        default:          return (long)((uint)x >> (y & 0x1F));
    }
}

// A WIDE-prefixed register move, capture read, integer load, or fastint
// arithmetic or bitwise operation; th_wide_test takes truth tests and
// comparisons. Anything else, and any operand these cannot take, runs in the
// switch from the prefix word.
fn Instruction* th_wide(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction ext = pc[0];
    Instruction insn = pc[1];
    uint a = ((uint)ext.a << 8) | insn.a;
    TVal* rb = regs + (((uint)ext.b << 8) | insn.b);
    TVal* rc = regs + (((uint)ext.c << 8) | insn.c);
    TVal* ra = regs + a;
    long result;
    switch (insn.op) {
        case Opcode.LDREG:
            if (!th_move(regs, a, *rb, cold)) return pc;
            return th_next(pc + 2, handlers, regs, cold);
        case Opcode.GETCAP:
            if (!th_read_capture(regs, a, th_wide_bc(ext, insn), cold)) return pc;
            return th_next(pc + 2, handlers, regs, cold);
        case Opcode.LDINT:
            result = th_wide_sbc(ext, insn);
        case Opcode.ADD:
        case Opcode.SUB:
            if (!types::both_fastint(rb, rc)) return pc;
            result = insn.op == Opcode.ADD ? rb.get_fastint() + rc.get_fastint()
                                           : rb.get_fastint() - rc.get_fastint();
            if (!types::fits_fastint(result)) return pc;
        case Opcode.BAND:
        case Opcode.BOR:
        case Opcode.BXOR:
        case Opcode.SHL:
        case Opcode.SHR:
        case Opcode.USHR:
            if (!types::both_fastint(rb, rc)) return pc;
            result = th_int32_op(insn.op, (int)rb.get_fastint(), (int)rc.get_fastint());
        default:
            return th_wide_test(pc, handlers, regs, cold);
    }
    ra.set_fastint(result);
    return th_next(pc + 2, handlers, regs, cold);
}

// The BC operand of an A-BC payload, whose prefix carries BC bits 16-31.
macro uint th_wide_bc(Instruction ext, Instruction insn) @private {
    return insn.get_bc() | ((uint)ext.b << 16) | ((uint)ext.c << 24);
}

macro int th_wide_sbc(Instruction ext, Instruction insn) @private {
    return (int)th_wide_bc(ext, insn) - (int)bytecode::BC_BIAS;
}

fn Instruction* th_wide_test(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) @noinline @private {
    Instruction ext = pc[0];
    Instruction insn = pc[1];
    TVal* ra = regs + (((uint)ext.a << 8) | insn.a);
    TVal* rb = regs + (((uint)ext.b << 8) | insn.b);
    TVal* rc = regs + (((uint)ext.c << 8) | insn.c);
    bool result;
    switch (insn.op) {
        case Opcode.IF_TRUE:
        case Opcode.IF_FALSE:
            int off = is_truthy(ra, cold.heap) == (insn.op == Opcode.IF_TRUE) ? th_wide_sbc(ext, insn) : 0;
            if (off < 0 && th_bwd_edge_bails(cold)) return pc;
            return th_next(pc + 2 + off, handlers, regs, cold);
        case Opcode.LT:
        case Opcode.LE:
        case Opcode.GT:
        case Opcode.GE:
            if (!types::both_fastint(rb, rc)) return pc;
            uint order = th_order_int(rb.get_fastint(), rc.get_fastint());
            result = ((CMP_BRANCH_ON[insn.op.ordinal - Opcode.LT.ordinal + 4] >> order) & 1) != 0;
        case Opcode.EQ:
        case Opcode.NEQ:
        case Opcode.SEQ:
        case Opcode.SNEQ:
            bool strict = insn.op == Opcode.SEQ || insn.op == Opcode.SNEQ;
            uint order = strict ? th_strict_order(rb, rc) : th_loose_order(rb, rc, cold.heap);
            if (order == TH_EQ_UNKNOWN) return pc;
            result = (order == ORDER_EQ) != (insn.op == Opcode.NEQ || insn.op == Opcode.SNEQ);
        default:
            return pc;
    }
    ra.set_boolean(result);
    return th_next(pc + 2, handlers, regs, cold);
}

fn Instruction* th_band(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    return th_bitop(Opcode.BAND, false, pc, handlers, regs, cold);
}
fn Instruction* th_bandi(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    return th_bitop(Opcode.BAND, true, pc, handlers, regs, cold);
}
fn Instruction* th_bor(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    return th_bitop(Opcode.BOR, false, pc, handlers, regs, cold);
}
fn Instruction* th_bori(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    return th_bitop(Opcode.BOR, true, pc, handlers, regs, cold);
}
fn Instruction* th_bxor(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    return th_bitop(Opcode.BXOR, false, pc, handlers, regs, cold);
}
fn Instruction* th_bxori(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    return th_bitop(Opcode.BXOR, true, pc, handlers, regs, cold);
}
fn Instruction* th_shl(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    return th_bitop(Opcode.SHL, false, pc, handlers, regs, cold);
}
fn Instruction* th_shli(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    return th_bitop(Opcode.SHL, true, pc, handlers, regs, cold);
}
fn Instruction* th_shr(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    return th_bitop(Opcode.SHR, false, pc, handlers, regs, cold);
}
fn Instruction* th_shri(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    return th_bitop(Opcode.SHR, true, pc, handlers, regs, cold);
}
fn Instruction* th_ushr(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    return th_bitop(Opcode.USHR, false, pc, handlers, regs, cold);
}
fn Instruction* th_ushri(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    return th_bitop(Opcode.USHR, true, pc, handlers, regs, cold);
}

// A constant copies like the switch's counted copy.
fn Instruction* th_ldconst(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    CompiledFunction* f = cold.vm.current_func;
    uint bc = insn.get_bc();
    // The compiler only emits operands inside the constant table, and the safe
    // builds keep this check.
    assert(bc < f.const_count);
    TVal value = f.constants[bc];
    if (!th_can_publish(cold.heap, value)) return pc;
    TVal* ra = regs + insn.a;
    *ra = value;
    if (value.is_heap_allocated()) track_heap_store(cold.act, ra, (uint)insn.a);
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_ldundef(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    TVal* ra = regs + pc.a;
    ra.set_undefined();
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_ldnull(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    TVal* ra = regs + pc.a;
    ra.set_null();
    return th_next(pc + 1, handlers, regs, cold);
}

// LDTRUE and LDFALSE share a handler: the opcode is the value.
fn Instruction* th_ldbool(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    TVal* ra = regs + pc.a;
    ra.set_boolean(pc.op == Opcode.LDTRUE);
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_class_scalar_guard(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    TVal* result = regs + pc.a + 1;
    hobject::ICEntry* ic = cold.vm.current_func.ic_entries != null ? th_ic_at(cold, pc) : null;
    bool matches = scalar_class_matches(cold.vm, regs + pc.a, pc.b, pc.c, ic);
    result.set_boolean(matches);
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_if(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    if (is_truthy(regs + pc.a, cold.heap) == (pc.op == Opcode.IF_TRUE)) {
        int off = pc.get_sbc();
        if (off < 0 && th_bwd_edge_bails(cold)) return pc;
        return th_next(pc + 1 + off, handlers, regs, cold);
    }
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_jump(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    // Unconditional relative jump (sABC). No try-finally interception (that is
    // BREAK/CONTINUE, not JUMP). Backward jumps charge the GC safepoint budget.
    int off = insn.get_sabc();
    if (off < 0) {
        if (th_bwd_edge_bails(cold)) return pc;
    }
    pc += (sz)(1 + off);
    return th_next(pc, handlers, regs, cold);
}

// Take or skip a fused compare-and-branch. A backward branch charges the GC
// safepoint budget and bails when it is due.
macro Instruction* th_branch_if(bool take, Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) @private {
    if (take) {
        if ((ichar)pc.a < 0) {
            if (th_bwd_edge_bails(cold)) return pc;
        }
        pc += (sz)(1 + (int)(ichar)pc.a);
    } else {
        pc++;
    }
    return th_next(pc, handlers, regs, cold);
}

// How a fused compare-and-branch reads its comparison: the operands order as
// less, equal, greater or unordered (a NaN operand), and each opcode, indexed
// from JMP_NLT or JMP_NLTI, branches on a set of those outcomes. The negated
// forms (JMP_N*) branch when the relation does not hold, so unordered takes
// the branch for them and never for the others. Strict equality uses the
// same ordering on numbers: -0 equals +0 and NaN equals nothing.
const uint ORDER_LT = 0;
const uint ORDER_EQ = 1;
const uint ORDER_GT = 2;
const uint ORDER_UN = 3;
const char[10] CMP_BRANCH_ON = {
    [0] = 0b1110,   // JMP_NLT
    [1] = 0b1100,   // JMP_NLE
    [2] = 0b1011,   // JMP_NGT
    [3] = 0b1001,   // JMP_NGE
    [4] = 0b0001,   // JMP_LT
    [5] = 0b0011,   // JMP_LE
    [6] = 0b0100,   // JMP_GT
    [7] = 0b0110,   // JMP_GE
    [8] = 0b0010,   // JMP_SEQ
    [9] = 0b1101,   // JMP_SNEQ
};

// Integers order without a branch: a switch's case values vary, so a branchy
// ordering would mispredict on them.
macro uint th_order_int(long x, long y) @private => ORDER_EQ + (uint)(x > y) - (uint)(x < y);
macro uint th_order_num(double x, double y) @private => x < y ? ORDER_LT : (x == y ? ORDER_EQ : (x > y ? ORDER_GT : ORDER_UN));

// The fused compare-and-branch family, register and immediate forms. Threads
// the fastint / number fast path only; anything requiring ToPrimitive /
// relational coercion (may call user code or throw) or comparing non-numbers
// bails to the switch. A backward branch charges the GC safepoint budget and
// bails when it is due.
macro Instruction* th_cmp_branch_impl($imm, Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) @private {
    Instruction insn = *pc;
    TVal* rb = regs + insn.b;
    uint order;
    $if $imm:
        long lc = (long)(ichar)insn.c;
        if (rb.is_fastint()) {
            order = th_order_int(rb.get_fastint(), lc);
        } else if (rb.is_number()) {
            order = th_order_num(tval_numeric_to_double(rb), (double)lc);
        } else {
            return pc;
        }
        uint first = Opcode.JMP_NLTI.ordinal;
    $else
        TVal* rc = regs + insn.c;
        if (types::both_fastint(rb, rc)) {
            order = th_order_int(rb.get_fastint(), rc.get_fastint());
        } else if ((rb.is_fastint() || rb.is_number()) && (rc.is_fastint() || rc.is_number())) {
            order = th_order_num(tval_numeric_to_double(rb), tval_numeric_to_double(rc));
        } else if (insn.op != Opcode.JMP_SEQ && insn.op != Opcode.JMP_SNEQ) {
            return pc;
        } else {
            // Strict equality has no order, so unequal values report
            // unordered, which only JMP_SNEQ branches on.
            order = th_strict_order(rb, rc);
            if (order == TH_EQ_UNKNOWN) return pc;
        }
        uint first = Opcode.JMP_NLT.ordinal;
    $endif
    if (((CMP_BRANCH_ON[insn.op.ordinal - first] >> order) & 1) != 0) {
        if ((ichar)insn.a < 0) {
            if (th_bwd_edge_bails(cold)) return pc;
        }
        pc += (sz)(1 + (int)(ichar)insn.a);
    } else {
        pc++;
    }
    return th_next(pc, handlers, regs, cold);
}

fn Instruction* th_cmp_branch(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    return th_cmp_branch_impl(false, pc, handlers, regs, cold);
}
fn Instruction* th_cmp_branch_i(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    return th_cmp_branch_impl(true, pc, handlers, regs, cold);
}

// Negating the complementary ordered relation handles NaN without computing
// an order code. The same expression folds to one comparison for integers.
macro bool th_cmp_take($on, x, y) @private {
    const uint ORDERED = ($on & 0b1000) != 0 ? $on ^ 0b1111 : $on;
    bool take = ((ORDERED & 0b0001) != 0 && x < y)
             || ((ORDERED & 0b0010) != 0 && x == y)
             || ((ORDERED & 0b0100) != 0 && x > y);
    return ($on & 0b1000) != 0 ? !take : take;
}

// Each handler knows its relation. Numeric operands therefore branch directly
// instead of computing an order and looking up the opcode's outcome mask.
macro Instruction* th_cmp_fast($imm, $on, Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) @private {
    Instruction insn = *pc;
    TVal* rb = regs + insn.b;
    $if !$imm:
        TVal* rc = regs + insn.c;
    $endif
    if (rb.is_fastint()) {
        long x = rb.get_fastint();
        $if $imm:
            long y = (long)(ichar)insn.c;
            return th_branch_if(th_cmp_take($on, x, y), pc, handlers, regs, cold);
        $else
            if (rc.is_fastint()) {
                long y = rc.get_fastint();
                return th_branch_if(th_cmp_take($on, x, y), pc, handlers, regs, cold);
            }
        $endif
    }
    $if $imm:
        if (rb.is_number()) {
            return th_branch_if(th_cmp_take($on, rb.get_number(), (double)(ichar)insn.c), pc, handlers, regs, cold);
        }
    $else
        if (rb.is_number() && rc.is_number()) {
            return th_branch_if(th_cmp_take($on, rb.get_number(), rc.get_number()), pc, handlers, regs, cold);
        }
    $endif
    if (!rb.is_numeric()) return pc;
    double x = tval_numeric_to_double(rb);
    $if $imm:
        double y = (double)(ichar)insn.c;
    $else
        if (!rc.is_numeric()) return pc;
        double y = tval_numeric_to_double(rc);
    $endif
    return th_branch_if(th_cmp_take($on, x, y), pc, handlers, regs, cold);
}

fn Instruction* th_jmp_lt(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) => th_cmp_fast(false, 0b0001, pc, handlers, regs, cold);
fn Instruction* th_jmp_le(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) => th_cmp_fast(false, 0b0011, pc, handlers, regs, cold);
fn Instruction* th_jmp_gt(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) => th_cmp_fast(false, 0b0100, pc, handlers, regs, cold);
fn Instruction* th_jmp_ge(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) => th_cmp_fast(false, 0b0110, pc, handlers, regs, cold);
fn Instruction* th_jmp_nlt(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) => th_cmp_fast(false, 0b1110, pc, handlers, regs, cold);
fn Instruction* th_jmp_nle(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) => th_cmp_fast(false, 0b1100, pc, handlers, regs, cold);
fn Instruction* th_jmp_ngt(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) => th_cmp_fast(false, 0b1011, pc, handlers, regs, cold);
fn Instruction* th_jmp_nge(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) => th_cmp_fast(false, 0b1001, pc, handlers, regs, cold);
fn Instruction* th_jmp_lti(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) => th_cmp_fast(true, 0b0001, pc, handlers, regs, cold);
fn Instruction* th_jmp_lei(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) => th_cmp_fast(true, 0b0011, pc, handlers, regs, cold);
fn Instruction* th_jmp_gti(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) => th_cmp_fast(true, 0b0100, pc, handlers, regs, cold);
fn Instruction* th_jmp_gei(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) => th_cmp_fast(true, 0b0110, pc, handlers, regs, cold);
fn Instruction* th_jmp_nlti(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) => th_cmp_fast(true, 0b1110, pc, handlers, regs, cold);
fn Instruction* th_jmp_nlei(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) => th_cmp_fast(true, 0b1100, pc, handlers, regs, cold);
fn Instruction* th_jmp_ngti(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) => th_cmp_fast(true, 0b1011, pc, handlers, regs, cold);
fn Instruction* th_jmp_ngei(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) => th_cmp_fast(true, 0b1001, pc, handlers, regs, cold);

// Loose-equality branches decide the operand pairs EQ's handler decides and
// leave the coercing ones to the switch.
fn Instruction* th_jmp_eq(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    uint order = th_loose_order(regs + pc.b, regs + pc.c, cold.heap);
    if (order == TH_EQ_UNKNOWN) return pc;
    return th_branch_if((order == ORDER_EQ) == (pc.op == Opcode.JMP_EQ), pc, handlers, regs, cold);
}

// Comparison with null or undefined: C repeats B.
fn Instruction* th_jmp_null(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    TVal* rb = regs + pc.b;
    bool nullish = rb.is_nullish() || (rb.is_object() && rb.get_heapptr() == (void*)cold.heap.htmldda_obj);
    return th_branch_if(nullish == (pc.op == Opcode.JMP_NULL), pc, handlers, regs, cold);
}

// --- Global-slot access (perf-all VarRef fast path). ---
//
// pc points at the current instruction, so the IC slot is pc - code_base.
// A hit validates the binding object and shape before reading its slot.

fn Instruction* th_getglobal(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    hobject::VarICEntry* gic = th_global_ic_hit(pc, cold);
    if (gic == null) return pc;
    TVal* ra = regs + insn.a;
    TVal value = gic.slot_ptr.get();
    // A number is never the TDZ marker, so the common case skips that test. An
    // inert value needs neither a mark publication nor a string retain, and a
    // register that holds anything but a string has no count to release.
    if (value.is_numeric() && !ra.is_refcounted()) {
        *ra = value;
        return th_next(pc + 1, handlers, regs, cold);
    }
    if (env::is_tdz_sentinel(&value)) return pc; // TDZ -> switch throws
    if (value.is_inert() && !ra.is_refcounted()) {
        *ra = value;
        return th_next(pc + 1, handlers, regs, cold);
    }
    if (!th_can_publish(cold.heap, value)) return pc;
    // Traced objects have no refcount; only the register's heap-root span changes.
    if (value.is_object() && !ra.is_refcounted()) {
        *ra = value;
        track_heap_store(cold.act, ra, (uint)insn.a);
        return th_next(pc + 1, handlers, regs, cold);
    }
    if (!value.is_heap_allocated() && !ra.is_heap_allocated()) {
        // An ENVREF is traced but has no refcount or heap-register bit.
        *ra = value;
    } else {
        // Retain and release inline so an object-valued global keeps this
        // handler on the same path as primitive globals.
        *ra = value;
        track_heap_store(cold.act, ra, (uint)insn.a);
    }
    pc++;
    return th_next(pc, handlers, regs, cold);
}

fn Instruction* th_putglobal(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    hobject::VarICEntry* gic = th_global_ic_hit(pc, cold);
    // Only writable non-configurable data globals (varref_store_ok) may take
    // the re-check-free store path -- exactly the switch's fast-path gate.
    if (gic == null || !gic.varref_store_ok || !gic.store_current(cold.heap)) return pc;
    TVal* ra = regs + insn.a;
    hobject::PropValue* slot = gic.slot_ptr;
    // Only a traced source needs a barrier, and a string on either side
    // needs a count taken or released.
    if (ra.is_traced() || ra.is_refcounted() || slot.get().is_refcounted()) {
        return th_putglobal_move(pc, handlers, regs, cold, (HObject*)gic.bindings, slot);
    }
    *slot = (hobject::PropValue)*ra;
    ra.set_undefined();
    return th_next(pc + 1, handlers, regs, cold);
}

// The barrier and release path of a global store, out of line so the
// handler's hit path stays a leaf with no frame.
fn Instruction* th_putglobal_move(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold,
                                  HObject* owner, hobject::PropValue* slot) @noinline {
    cold.heap.tval_move_slot_fast(owner, slot, regs + pc.a);
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_inc_global_impl(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold, bool is_inc) {
    Instruction insn = *pc;
    Vm* vm = cold.vm;
    hobject::VarICEntry* gic = th_global_ic_hit(pc, cold);
    if (gic == null || !gic.varref_store_ok || !gic.store_current(cold.heap)) return pc;
    hobject::PropValue* slot = gic.slot_ptr;
    TVal old_val = slot.get();
    // Threaded fast path: fastint only. number/bigint/TDZ -> switch.
    if (!old_val.is_fastint()) return pc;
    long v = old_val.get_fastint() + (is_inc ? 1L : -1L);
    // Leaving the fastint range makes a double, which the switch stores.
    if (v < types::FASTINT_MIN || v > types::FASTINT_MAX) return pc;
    TVal* ra = regs + insn.a;
    slot.set_fastint(v);
    ra.set_fastint(v);
    pc++;
    // A counted loop's condition reloads the counter this instruction just
    // left in `ra`: `for (...; i++) ` ends in INC_GLOBAL then GETGLOBAL of the
    // same name into the same register. The reload is redundant on this path;
    // the loop's entry jump lands on the GETGLOBAL itself and still runs it.
    if (pc.op == Opcode.GETGLOBAL && pc.a == insn.a && pc.get_bc() == insn.get_bc()) {
        $if $feat(OP_PROFILE):
            opprof_thread_complete();
            opprof_record(pc.op, true, true);
        $endif
        pc++;
    }
    return th_next(pc, handlers, regs, cold);
}

fn Instruction* th_inc_global(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    return th_inc_global_impl(pc, handlers, regs, cold, true);
}

fn Instruction* th_dec_global(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    return th_inc_global_impl(pc, handlers, regs, cold, false);
}

// --- Variable access: VarIC (shape and recycle-epoch) hit path only. ---

// Read capture `index` of the running closure into register `a`. False when
// the read needs the switch.
macro bool th_read_capture(TVal* regs, uint a, uint index, ColdCtx* cold) @private {
    if (cold.capture_refs == null) {
        cold.capture_refs = capture_refs_of(cold.act, &cold.capture_count);
        if (cold.capture_refs == null) return false;
    }
    if (index >= cold.capture_count) return false;
    hobject::PropValue* slot = capture_read_slot(&cold.capture_refs[index]);
    return slot != null && th_move(regs, a, slot.get(), cold);
}

fn Instruction* th_getcap(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    if (!th_read_capture(regs, pc.a, pc.get_bc(), cold)) return pc;
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_putcap(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    uint capture_index = pc.op == Opcode.PUTCAP_SNAP ? pc.c : pc.get_bc();
    HObject* owner;
    hobject::PropValue* slot = capture_value_slot(cold.act, capture_index, cold.heap, true, &owner);
    if (slot == null || !th_can_release_slot(slot)) return pc;
    TVal* src = regs + pc.a;
    th_do_retain(src);
    th_do_release_slot(slot);
    cold.heap.store_slot(owner, slot, *src);
    src.set_undefined();
    return th_next(pc + 1, handlers, regs, cold);
}

// The value slot a cell instruction names, and in `owner` the cells object
// that holds it, which a store needs for the write barrier.
fn hobject::PropValue* th_cell_slot(Instruction* pc, TVal* regs, HObject** owner) @private @inline {
    TVal* owner_val = regs + pc.b;
    if (!owner_val.is_object()) return null;
    HObject* cells = (HObject*)owner_val.get_heapptr();
    uint slot_idx = (uint)pc.c;
    if (cells == null || cells.get_class() != hobject::ObjClass.OBJECT
        || slot_idx >= cells.prop_count) return null;
    *owner = cells;
    return &cells.prop_values()[slot_idx];
}

fn Instruction* th_getcell(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    HObject* owner;
    hobject::PropValue* slot = th_cell_slot(pc, regs, &owner);
    if (slot == null) return pc;
    TVal value = slot.get();
    TVal* dst = regs + pc.a;
    if (!th_can_publish(cold.heap, value)) return pc;
    *dst = value;
    track_heap_store(cold.act, dst, (uint)pc.a);
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_setcell(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    HObject* owner;
    hobject::PropValue* slot = th_cell_slot(pc, regs, &owner);
    TVal* src = regs + pc.a;
    if (slot == null || !th_can_release_slot(slot)) return pc;
    th_do_retain(src);
    th_do_release_slot(slot);
    cold.heap.store_slot(owner, slot, *src);
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_movecell(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    HObject* owner;
    hobject::PropValue* slot = th_cell_slot(pc, regs, &owner);
    TVal* src = regs + pc.a;
    if (slot == null || !th_can_release_slot(slot)) return pc;
    th_do_retain(src);
    th_do_release_slot(slot);
    cold.heap.store_slot(owner, slot, *src);
    src.set_undefined();
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_getvar(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    Vm* vm = cold.vm;
    Activation* act = cold.act;
    if (th_var_ic_moved(pc, cold)) return th_var_rearm(pc, handlers, regs, cold);
    hobject::VarICEntry* vic = th_var_ic_hit(pc, cold);
    if (vic == null || vic.prop_flags.is_accessor) return pc; // getter -> switch
    TVal v = vic.slot_ptr.get();
    if (env::is_tdz_sentinel(&v)) return pc; // TDZ error -> switch
    TVal* ra = regs + insn.a;
    // Keep this handler a LEAF. Calling out to Heap.decref makes LLVM frame the
    // whole function: five stp/ldp pairs saving ten callee-saved registers,
    // paid on EVERY variable read.
    //
    // The refcount work is done inline instead of bailing, so heap-valued
    // captures keep the fast path too: an incref is an increment, and a decref
    // is an increment plus a zero test whose free path (the only part needing
    // the call) is rare. Anything that would reach that path, or a pinned or
    // mid-sweep header where decref has extra rules, hands off to the switch.
    // Both sides are tested before either is mutated: bailing out after a
    // completed retain would leak the reference it took.
    if (!th_can_publish(cold.heap, v)
       ) return pc;
    *ra = v;
    track_heap_store(act, ra, (uint)insn.a);
    pc++;
    return th_next(pc, handlers, regs, cold);
}

fn Instruction* th_putvar_assign(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    Vm* vm = cold.vm;
    Activation* act = cold.act;
    if (th_var_ic_moved(pc, cold)) return th_var_rearm(pc, handlers, regs, cold);
    hobject::VarICEntry* vic = th_var_ic_hit(pc, cold);
    if (vic == null) return pc;
    hobject::PropValue* pv = vic.slot_ptr;
    hobject::PropFlags fl = vic.prop_flags;
    if (slot_is_tdz(pv) || !fl.writable || fl.is_accessor || !vic.store_current(cold.heap)) return pc;
    TVal* ra = regs + insn.a;
    // Inline release, as in th_getvar: keeps the handler leaf without pushing
    // heap-valued bindings onto the switch.
    if (!th_can_release_slot(pv)) return pc;
    th_do_retain(ra);
    th_do_release_slot(pv);
    vm.heap.store_slot((HObject*)vic.bindings, pv, *ra);
    ra.set_undefined();
    pc++;
    return th_next(pc, handlers, regs, cold);
}

// The store half of a plain assignment, into the binding RESOLVEVAR found
// before the right-hand side ran. The switch caches a writable data binding
// of that owner at this site; the value moves from the register into it.
fn Instruction* th_putvar_snap(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    TVal* value = regs + insn.a;
    TVal* probe = regs + insn.b;
    if (!probe.is_envref()) return pc;
    env::EnvRecord* owner = (env::EnvRecord*)probe.get_heapptr();
    if (owner == null || owner.is_with()) return pc;
    hobject::VarICEntry* vic = th_ic_entry(pc, cold);
    // The captured owner, rather than the current scope head, identifies the
    // binding even when evaluation of the RHS changes name resolution.
    if (vic.env != (void*)owner || vic.bindings != (void*)owner.bindings) return pc;
    HObject* bindings = owner.bindings;
    if (bindings.shape_id != vic.shape_id
        || cold.heap.shape_recycle_epoch != vic.recycle_epoch) return pc;
    hobject::PropFlags flags = vic.prop_flags;
    if (!flags.writable || flags.is_accessor || !vic.store_current(cold.heap)) return pc;
    hobject::PropValue* slot = &bindings.prop_values()[vic.prop_idx];
    if (slot_is_tdz(slot) || !th_can_release_slot(slot)) return pc;
    th_do_retain(value);
    th_do_release_slot(slot);
    cold.heap.store_slot(bindings, slot, *value);
    value.set_undefined();
    return th_next(pc + 1, handlers, regs, cold);
}

// Resolve an assignment target through the site's cache, which holds the
// owning record while the scope head and its shape are unchanged.
fn Instruction* th_resolvevar(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    hobject::VarICEntry* vic = th_ic_entry(pc, cold);
    if (vic.env == null || vic.search_head != (void*)cold.act.lex_env
        || ((HObject*)vic.bindings).shape_id != vic.shape_id
        || cold.heap.shape_recycle_epoch != vic.recycle_epoch) return pc;
    TVal ref;
    ref.set_envref(vic.env);
    TVal* ra = regs + pc.a;
    if (!th_can_publish(cold.heap, ref)) return pc;
    *ra = ref;
    track_heap_store(cold.act, ra, (uint)pc.a);
    return th_next(pc + 1, handlers, regs, cold);
}

// A resolved reference needs nothing; an unresolvable one is the switch's.
fn Instruction* th_throw_unresolved(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    TVal* ra = regs + pc.a;
    if (!ra.is_envref() || ra.get_heapptr() == null) return pc;
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_inc_var(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    Vm* vm = cold.vm;
    Activation* act = cold.act;
    if (th_var_ic_moved(pc, cold)) return th_var_rearm(pc, handlers, regs, cold);
    hobject::VarICEntry* vic = th_var_ic_hit(pc, cold);
    if (vic == null) return pc;
    hobject::PropValue* slot = vic.slot_ptr;
    TVal old_val = slot.get();
    if (!old_val.is_fastint() || !vic.prop_flags.writable || !vic.store_current(cold.heap)) return pc;
    long next = old_val.get_fastint() + 1L;
    TVal* ra = regs + insn.a;
    if (!types::fits_fastint(next)) return pc;
    slot.set_fastint(next);
    ra.set_fastint(next);
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_tonumeric(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    TVal* rb = regs + insn.b;
    if (!rb.is_fastint()) return pc;
    TVal* ra = regs + insn.a;
    ra.set_fastint(rb.get_fastint());
    pc++;
    return th_next(pc, handlers, regs, cold);
}

// --- Property access: monomorphic inline-cache hit path only. ---
//
// A property op is a call into dispatch_property, whose prologue and sub-switch
// cost more than the cached load or store itself. These handlers serve only the
// IC hit, so the exotic receivers, accessors, prototype walks and shape
// transitions all stay behind one bail to the switch, which re-decodes the
// instruction and runs the full handler.

// The ICEntry for the instruction at `pc`, or null when the function carries
// no IC array.
macro hobject::ICEntry* th_ic_at(ColdCtx* cold, Instruction* pc) {
    return (hobject::ICEntry*)(cold.ic_bias + (usz)pc * TH_IC_SCALE);
}

// A read under a computed string key from a plain object whose only prototype
// is Object.prototype, the shape of `counts[word]` and `seen[key]`. A site that
// has not cached a key yet, or whose cached key meets a changed shape, bails so
// the switch can refill the cache for a monomorphic key; any other key reads by
// lookup, which the cache would only churn. Accessors, a longer chain and a key
// Object.prototype holds bail to the switch.
fn Instruction* th_get_computed(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold,
                                HObject* hobj, HString* key) @private @noinline {
    heap::Heap* h = cold.heap;
    if (hobj.get_class() != hobject::ObjClass.OBJECT || hobj.is_proxy()
        || hobj.flags.exotic_deferred_ns || hobj.flags.exotic_module_ns) return pc;
    hobject::ICEntry* ic = th_ic_at(cold, pc);
    if (ic.key.borrow() == null && key.flags.is_interned) return pc;
    HString* interned = key;
    if (!key.flags.is_interned) {
        interned = h.str_table_lookup(key.units(), h.content_hash(key));
        if (interned == null) return pc;
    }
    TVal value;
    if (ic.key.borrow() == (void*)interned) {
        if (ic.shape_id != hobj.shape_id) return pc;
        hobject::PropValue* cached = hobject::ic_resolve_value(ic, hobj);
        if (cached == null) return pc;
        value = cached.get();
    } else {
        int idx = hobj.find_prop_idx((void*)interned, h);
        if (idx >= 0) {
            if (hobj.get_prop_flags((uint)idx, h).is_accessor) return pc;
            value = hobj.prop_values()[idx].get();
        } else {
            HObject* proto = hobj.prototype;
            if (proto != null && (proto != h.object_proto || proto.prototype != null
                || proto.find_prop_idx((void*)interned, h) >= 0)) return pc;
            value.set_undefined();
        }
    }
    TVal* ra = regs + pc.a;
    if (!th_can_publish(h, value)) return pc;
    *ra = value;
    if (value.is_heap_allocated()) track_heap_store(cold.act, ra, (uint)pc.a);
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_getprop_array(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    TVal* rb = regs + insn.b;
    TVal* rc = regs + insn.c;
    if (!rb.is_object()) return pc;
    if (rc.is_string()) return th_get_computed(pc, handlers, regs, cold, (HObject*)rb.get_heapptr(), (HString*)rc.get_heapptr());
    if (!rc.is_fastint()) return pc;
    HObject* obj = (HObject*)rb.get_heapptr();
    long idx = rc.get_fastint();
    hobject::ObjClass cls = obj.get_class();
    hobject::PropValue* elements;
    uint count;
    if (cls == hobject::ObjClass.ARGUMENTS) {
        // A parameter-mapped index reads the owning frame's register.
        if (idx < 0 || args_is_mapped(obj, (uint)idx)) return pc;
        // A sloppy call's object keeps its arguments as the first named slots
        // of a shared shape until a property is added or removed. Any other
        // keeps them in the dense part, where promoting an index to a named
        // property empties its slot.
        uint nargs = *obj.array_len_ptr();
        if (nargs < cold.heap.args_shapes.len && obj.shape_id == cold.heap.args_shapes[nargs]) {
            elements = obj.prop_values();
            count = nargs;
        } else {
            elements = obj.array_part();
            count = obj.array_size;
        }
    } else if (cls == hobject::ObjClass.ARRAY) {
        if (obj.is_proxy()) return pc;
        elements = obj.array_part();
        count = obj.array_size;
    } else {
        if (builtins::is_typed_array_class(cls) && !obj.is_proxy()) return th_get_typed_element(pc, handlers, regs, cold, obj);
        return pc;
    }
    if (elements == null || idx < 0 || idx >= (long)count) return pc;
    TVal value = elements[idx].get();
    // An undefined dense slot is an element of a packed array, or else needs
    // named-property and prototype lookup. An array that keeps an index in its
    // named table answers from there when it holds a data property; anything
    // else continues to the prototype chain.
    if (value.is_undefined() && (cls != hobject::ObjClass.ARRAY || !obj.packed_elem((uint)idx))) {
        if (cls != hobject::ObjClass.ARRAY || !obj.flags.has_indexed_named_prop) return pc;
        HString* key = cold.heap.find_int_hstring(idx);
        if (key == null) return pc;
        int slot = obj.find_prop_idx((void*)key, cold.heap);
        if (slot < 0 || obj.get_prop_flags((uint)slot, cold.heap).is_accessor) return pc;
        value = obj.prop_values()[slot].get();
    }
    TVal* ra = regs + insn.a;
    if (!th_can_publish(cold.heap, value)) return pc;
    if (value.is_heap_allocated()) {
        *ra = value;
        track_heap_store(cold.act, ra, (uint)insn.a);
    } else {
        *ra = value;
    }
    pc++;
    return th_next(pc, handlers, regs, cold);
}

// The backing bytes of typed array `obj` and its element count, when `obj` is
// attached and its buffer is not resizable (a resizable one recomputes its
// length, which the switch does). Null otherwise.
fn char* th_typed_array_base(HObject* obj, uint* count) @private {
    HObject* buf = (*obj.extra_ptr()).view.buffer;
    if (buf == null || (*buf.extra_ptr()).ab.data == null || (*buf.extra_ptr()).ab.resizable) return null;
    *count = (*obj.extra_ptr()).view.byte_length >> builtins::ta_elem_shift(obj.get_class());
    return (*buf.extra_ptr()).ab.data + (*obj.extra_ptr()).view.byte_offset;
}

// `ta[i]` for a fastint index into a fixed-length typed array. An element
// reads as a number, which needs no publication or tracking. An index out of
// bounds reads undefined, and the switch handles it.
fn Instruction* th_get_typed_element(Instruction* pc, HandlerTable* handlers, TVal* regs,
                                     ColdCtx* cold, HObject* obj) @private @noinline {
    Instruction insn = *pc;
    long idx = regs[insn.c].get_fastint();
    uint count;
    char* base = th_typed_array_base(obj, &count);
    TVal* ra = regs + insn.a;
    if (base == null || idx < 0 || idx >= (long)count) return pc;
    hobject::ObjClass cls = obj.get_class();
    char* ep = base + ((uint)idx << builtins::ta_elem_shift(cls));
    // Elements are aligned to their size. Integer kinds that fit a fastint
    // load here; the rest convert out of line.
    TVal value;
    switch (cls) {
        case hobject::ObjClass.INT8ARRAY:  value.set_fastint(*(ichar*)ep);
        case hobject::ObjClass.UINT8ARRAY:
        case hobject::ObjClass.UINT8CLAMPEDARRAY: value.set_fastint(*(char*)ep);
        case hobject::ObjClass.INT16ARRAY: value.set_fastint(*(short*)ep);
        case hobject::ObjClass.UINT16ARRAY: value.set_fastint(*(ushort*)ep);
        case hobject::ObjClass.INT32ARRAY: value.set_fastint(*(int*)ep);
        case hobject::ObjClass.BIGINT64ARRAY:
        case hobject::ObjClass.BIGUINT64ARRAY: return pc;
        default: value = builtins::ta_load_number(ep, cls);
    }
    *ra = value;
    return th_next(pc + 1, handlers, regs, cold);
}

// `ta[i] = v` for a fastint index into a fixed-length, mutable typed array and
// a number `v`, whose conversion cannot run user code or throw.
fn Instruction* th_put_typed_element(Instruction* pc, HandlerTable* handlers, TVal* regs,
                                     ColdCtx* cold, HObject* obj) @private @noinline {
    Instruction insn = *pc;
    long idx = regs[insn.b].get_fastint();
    TVal* value = regs + insn.c;
    if (!value.is_fastint() && !value.is_number()) return pc;
    uint count;
    char* base = th_typed_array_base(obj, &count);
    hobject::ObjClass cls = obj.get_class();
    // An immutable buffer drops every store; the switch does that.
    if (base == null || idx < 0 || idx >= (long)count
        || (*(*obj.extra_ptr()).view.buffer.extra_ptr()).ab.immutable
        || builtins::is_bigint_typed_array_class(cls)) return pc;
    char* ep = base + ((uint)idx << builtins::ta_elem_shift(cls));
    if (!value.is_fastint()) return th_put_typed_double(pc, handlers, regs, cold, ep, cls, value.get_number());
    builtins::ta_store_int(ep, cls, value.get_fastint());
    return th_next(pc + 1, handlers, regs, cold);
}

// The store of a double, whose conversions make calls; out of line so the
// integer store above needs no frame.
fn Instruction* th_put_typed_double(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold,
                                    char* ep, hobject::ObjClass cls, double num) @private @noinline {
    builtins::TAScalar scalar = { .num = num };
    builtins::ta_store_scalar(ep, cls, &scalar);
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_getpropc(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    Vm* vm = cold.vm;
    TVal* rb = regs + insn.b;
    void* key = vm.current_func.constants[(uint)insn.c].get_heapptr();
    HObject* hobj;
    if (rb.is_object()) {
        hobj = (HObject*)rb.get_heapptr();
        // Proxy [[Get]] can run a trap, so it never reaches the cache.
        if (hobj.is_proxy()) return pc;
    } else {
        // A string primitive reads through String.prototype, whose entry the
        // switch filled. Its own `length` is read here; indexed keys are its
        // own properties too and stay in the switch.
        HString* str = (HString*)rb.get_heapptr();
        if (!rb.is_string() || str.is_symbol() || ((HString*)key).is_arridx()) return pc;
        if (key == (void*)vm.heap.strs[heap::BuiltinStr.LENGTH]) {
            TVal* destination = regs + insn.a;
            long length = (long)str.unit_len();
            destination.set_fastint(length);
            return th_next(pc + 1, handlers, regs, cold);
        }
        hobj = vm.heap.string_proto;
    }
    // Array length lives outside the ordinary property cache and can change
    // without a shape transition, so read its current value on every visit.
    if (hobj.get_class() == hobject::ObjClass.ARRAY
        && key == (void*)vm.heap.strs[heap::BuiltinStr.LENGTH]) {
        TVal* destination = regs + insn.a;
        destination.set_fastint((long)*hobj.array_len_ptr());
        pc++;
        return th_next(pc, handlers, regs, cold);
    }
    hobject::ICEntry* ic = th_ic_at(cold, pc);
    if (ic.key.borrow() != key || ic.shape_id != hobj.shape_id) {
        return th_get_other_shape(pc, handlers, regs, cold, hobj, key);
    }
    hobject::PropValue* ic_value = hobject::ic_resolve_value(ic, hobj);
    if (ic_value == null) {
        if (ic.prop_idx == hobject::IC_PROP_MISSING) return th_get_missing(pc, handlers, regs, cold, hobj, key);
        if (ic.prop_flags.is_accessor) return pc;
        return th_get_shared(pc, handlers, regs, cold, hobj, key);
    }
    return th_publish_read(pc, handlers, regs, cold, ic_value.get());
}

// A cached getter read: calls the lean getter the entry names with `receiver`
// as `this`, the result landing in the instruction's register. The callee goes
// in that register and the frame starts two above it, the window the switch's
// invoke_getter uses. A receiver read from a register has to sit below the
// window, in a tracked register that roots it for the whole call; the frame's
// own `this` (GETTHISC) is rooted by the frame. Anything else (a data entry
// that went stale, a getter that is not lean, a window that would hold the
// receiver) bails to the switch.
fn Instruction* th_call_getter(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold,
                               HObject* hobj, hobject::ICEntry* ic, bool this_receiver) @private @noinline {
    Instruction insn = *pc;
    Vm* vm = cold.vm;
    if (!ic.prop_flags.is_accessor) return pc;
    if (!this_receiver && (insn.b >= insn.a || cold.act.heap_reg_count <= insn.b)) return pc;
    hobject::PropValue* slot = hobject::ic_resolve_slot(ic, hobj);
    if (slot == null) return pc;
    TVal getter = hobject::hobject_access_getter(slot.get());
    TVal receiver = this_receiver ? cold.act.this_binding : regs[insn.b];
    TVal* ra = regs + insn.a;
    CompiledFunction* target = th_lean_target(vm, getter, ra + 2, false);
    if (target == null) return pc;
    if (!receiver.is_object() && !target.is_strict() && !target.ignores_this()) return pc;
    if (th_call_gate(cold)) return pc;
    *ra = getter;
    track_heap_store(cold.act, ra, insn.a);
    return th_enter_lean(pc, handlers, regs, cold, target, insn.a, insn.a, 0, false, true,
                         receiver, true);
}

// GETPROPC_CACHED, the warm form GETPROPC rewrites itself into. The key is
// implied by the site, so only the shape and resolved value slot are checked;
// a miss bails so the switch performs the downgrade back to GETPROPC.
fn Instruction* th_getpropc_cached(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    TVal* rb = regs + pc.b;
    if (!rb.is_object()) return pc;
    return th_get_cached(pc, handlers, regs, cold, (HObject*)rb.get_heapptr(), false);
}

// GETTHISC: the read of a property of the frame's `this`. The switch fills the
// entry and never rewrites the instruction, so an entry with no key is empty.
fn Instruction* th_getthisc(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    TVal* receiver = &cold.act.this_binding;
    if (!receiver.is_object() || th_ic_at(cold, pc).key.borrow() == null) return pc;
    return th_get_cached(pc, handlers, regs, cold, (HObject*)receiver.get_heapptr(), true);
}

fn Instruction* th_getproto(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    TVal base = regs[pc.b];
    if (!base.is_object()) return pc;
    HObject* obj = (HObject*)base.get_heapptr();
    if (obj == null || obj.is_proxy()) return pc;
    TVal value;
    if (obj.prototype != null) {
        value.set_object(obj.prototype);
    } else {
        value.set_null();
    }
    TVal* ra = regs + pc.a;
    if (!th_can_publish(cold.heap, value)) return pc;
    *ra = value;
    if (value.is_object()) track_heap_store(cold.act, ra, (uint)pc.a);
    return th_next(pc + 1, handlers, regs, cold);
}

// Lookup starts at the super base; a getter receives the frame's own `this`.
fn Instruction* th_getprop_super(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    TVal base = regs[pc.b];
    TVal key = regs[pc.c];
    if (!base.is_object() || !key.is_string()
        || th_ic_at(cold, pc).key.borrow() != key.get_heapptr()) return pc;
    HObject* obj = (HObject*)base.get_heapptr();
    if (!hobject::plain_property_object(obj)) return pc;
    return th_get_cached(pc, handlers, regs, cold, obj, true);
}

// The cached read shared by GETPROPC_CACHED and GETTHISC, on the object `hobj`
// the receiver names.
fn Instruction* th_get_cached(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold,
                              HObject* hobj, bool this_receiver) @private @inline {
    Instruction insn = *pc;
    Vm* vm = cold.vm;
    hobject::ICEntry* ic = th_ic_at(cold, pc);
    if (ic.shape_id != hobj.shape_id) {
        return th_get_other_shape(pc, handlers, regs, cold, hobj, ic.key.borrow());
    }
    hobject::PropValue* ic_value = hobject::ic_resolve_value(ic, hobj);
    if (ic_value == null) {
        if (ic.prop_idx == hobject::IC_PROP_MISSING) return th_get_missing(pc, handlers, regs, cold, hobj, ic.key.borrow());
        // A data entry whose prototype chain no longer validates: receivers of
        // one shape with different prototypes alternate at the site.
        if (!ic.prop_flags.is_accessor) return th_get_shared(pc, handlers, regs, cold, hobj, ic.key.borrow());
        return th_call_getter(pc, handlers, regs, cold, hobj, ic, this_receiver);
    }
    return th_publish_read(pc, handlers, regs, cold, ic_value.get());
}

// Keep complete-chain validation off the ordinary own-data hit path.
fn Instruction* th_get_missing(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold,
                               HObject* receiver, void* key) @private @noinline {
    if (!hobject::ic_matches_missing_read(th_ic_at(cold, pc), receiver, key, cold.heap)) return pc;
    TVal missing;
    missing.set_undefined();
    return th_publish_read(pc, handlers, regs, cold, missing);
}

// A read whose receiver shape differs from the entry's: the entry's
// polymorphic set answers it, or the megamorphic cache does. Out of line so the
// handlers' hit path stays as short as a monomorphic site needs.
fn Instruction* th_get_other_shape(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold,
                                   HObject* hobj, void* key) @private @noinline {
    hobject::ICEntry* ic = th_ic_at(cold, pc);
    if (ic.key.borrow() == key) {
        hobject::PropValue* known = hobject::ic_poly_slot(ic, hobj);
        if (known != null) return th_publish_read(pc, handlers, regs, cold, known.get());
    }
    return th_get_shared(pc, handlers, regs, cold, hobj, key);
}

// A read the site cache cannot answer: the heap's megamorphic cache, which the
// switch's lookups fill, may still answer it with a data property.
fn Instruction* th_get_shared(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold,
                              HObject* hobj, void* key) @private @noinline {
    if (key == null || !hobj.mega_cacheable(key, cold.heap)) return pc;
    hobject::MegamorphicEntry* me;
    hobject::PropValue* slot = hobject::mega_cache_lookup(cold.heap, hobj, key, &me);
    if (slot == null || me.is_accessor) return pc;
    // An entry that has cached nothing takes the hit. An own data read for
    // another shape joins the set of an entry caching the key, or, when the
    // set is full or the entry caches an inherited read, moves the entry to
    // the receiver's shape so a site whose objects changed shape for good
    // returns to the site cache.
    hobject::ICEntry* ic = th_ic_at(cold, pc);
    if (ic.key.borrow() == null) {
        th_fill_from_mega(pc, cold.heap, ic, hobj, key, me);
    } else if (me.proto == null && ic.key.borrow() == key
               && !hobject::ic_poly_add(ic, hobj.shape_id, me.prop_idx, cold.heap)) {
        // A full set keeps answering for its shapes, all own data reads.
        if (ic.chain_len != hobject::IC_CHAIN_POLY) ic.chain_len = 0;
        ic.shape_id = hobj.shape_id;
        ic.prop_idx = me.prop_idx;
        ic.prop_flags = me.flags;
        ic.has_proto = false;
    }
    return th_publish_read(pc, handlers, regs, cold, slot.get());
}

// Fill an empty read entry from a megamorphic hit. An inherited one is filled as a miss would
// have (ic_fill_read_heap), so that the site gets the epoch entry its chain allows, which the
// optimizer reads as constants. A GETPROPC becomes GETPROPC_CACHED, as when the switch fills its
// entry.
fn void th_fill_from_mega(Instruction* pc, heap::Heap* h, hobject::ICEntry* ic, HObject* hobj, void* key,
                          hobject::MegamorphicEntry* me) @private @noinline {
    if (me.proto != null) {
        if (!ic_fill_read_heap(h, ic, hobj, key, (HObject*)me.proto)) return;
    } else {
        ic.chain_len = 0;
        ic.has_proto = false;
        ic.shape_id = hobj.shape_id;
        ic.prop_idx = me.prop_idx;
        ic.prop_flags = me.flags;
        ic.key.set(h, (hstring::HString*)key);
    }
    if (pc.op == Opcode.GETPROPC) *pc = bytecode::make_abc(Opcode.GETPROPC_CACHED, pc.a, pc.b, pc.c);
}

// Copy a borrowed value into the instruction's destination register.
fn Instruction* th_publish_read(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold,
                                TVal ic_val) @private @inline {
    Instruction insn = *pc;
    Vm* vm = cold.vm;
    TVal* ra = regs + insn.a;
    // An inert value needs no publication, retain or tracking, and a register
    // that holds anything but a string has no count to release. An object
    // needs only the tracking, since it has no count either.
    if (!ra.is_refcounted()) {
        if (ic_val.is_inert()) {
            *ra = ic_val;
            return th_next(pc + 1, handlers, regs, cold);
        }
        if (ic_val.is_object() && th_can_publish(vm.heap, ic_val)) {
            *ra = ic_val;
            track_heap_store(cold.act, ra, (uint)insn.a);
            return th_next(pc + 1, handlers, regs, cold);
        }
    }
    if (!th_can_publish(vm.heap, ic_val)) return pc;
    if (!ic_val.is_heap_allocated()) {
        *ra = ic_val;
    } else {
        // Inline refcount, matching th_getvar/th_ldreg (c32cc52b): tval_copy_ref
        // calls Heap.decref, which frames the handler (ten callee-saved registers
        // saved/restored on every IC hit). An incref is a plain increment, and a
        // decref is a decrement plus a zero test whose free path is rare. Both
        // sides are tested before either is mutated: bailing after a completed
        // retain would leak the reference it took.
        *ra = ic_val;
        track_heap_store(cold.act, ra, (uint)insn.a);
    }
    pc++;
    return th_next(pc, handlers, regs, cold);
}

// The reference-counted and traced half of a slot store. It is a tail call from
// the handler, so the handler itself makes no call and needs no frame.
//
// The barrier takes the address of a local, which would keep a store inlined
// here from ending in a tail call, so the store is its own function.
fn void th_store_slot_ref(Vm* vm, HObject* hobj, hobject::PropValue* slot, TVal* value) @private @noinline {
    vm.heap.store_slot_ref(hobj, slot, value);
}

fn Instruction* th_store_slot_ref_next(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold,
                                       HObject* hobj, hobject::PropValue* slot, TVal* value) @private @noinline {
    th_store_slot_ref(cold.vm, hobj, slot, value);
    return th_next(pc + 1, handlers, regs, cold);
}

// The reference-counted and traced half of an absent-property append, out of
// line for the same reason as th_store_slot_ref_next. A full property table
// is grown here: the cache proves the key absent.
fn Instruction* th_append_ref_next(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold,
                                   HObject* hobj, hobject::ICEntry* ic, void* key, TVal* value) @private @noinline {
    if (!hobj.append_cached_prop_grow(ic, *value, cold.heap)) {
        return th_put_lookup(pc, handlers, regs, cold, hobj, (HString*)key, value, null);
    }
    return th_next(pc + 1, handlers, regs, cold);
}

// A store of a key the receiver and its whole prototype chain lack, the shape of
// every constructor's `this.x = x`. The cache holds the shape the append moves
// to, so a hit needs no lookup of the key or of the transition.
fn Instruction* th_put_absent(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold,
                              HObject* hobj, hobject::ICEntry* ic, void* key, TVal* value) @private @inline {
    if (value.is_heap_allocated() || hobj.prop_count >= hobj.prop_capacity || hobj.prop_hash != null) {
        return th_append_ref_next(pc, handlers, regs, cold, hobj, ic, key, value);
    }
    if (hobj.gc.prototype_observed) cold.heap.bump_prototype_epoch(hobj);
    hobject::PropValue* slot = &hobj.prop_values()[hobj.prop_count];
    *slot = (hobject::PropValue)*value;
    hobj.prop_count++;
    hobj.shape_id = ic.absent_next_shape;
    return th_next(pc + 1, handlers, regs, cold);
}

// A cached store to an inherited setter: calls the lean setter the entry names with the receiver
// as `this` and the value as its argument. The call's window lies above the frame's registers,
// which keep the receiver and the value for the whole call; the setter's result lands in the
// callee slot there and is dropped. Anything else bails to the switch.
fn Instruction* th_call_setter(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold,
                               HObject* hobj, hobject::ICEntry* ic, TVal* receiver, TVal* value) @private @noinline {
    Vm* vm = cold.vm;
    Activation* act = cold.act;
    // A private name keeps PrivateSet's checks; the receiver and a heap value stay rooted by the
    // frame's `this` or a register under its watermark.
    if (((HString*)ic.key.borrow()).is_hidden()) return pc;
    if (receiver != &act.this_binding && (uint)(receiver - regs) >= act.heap_reg_count) return pc;
    if (value.is_heap_allocated() && (uint)(value - regs) >= act.heap_reg_count) return pc;
    hobject::PropValue* slot = hobject::ic_resolve_slot(ic, hobj);
    if (slot == null) return pc;
    TVal setter = hobject::hobject_access_setter(slot.get());
    uint callee_reg = max((uint)vm.current_func.num_regs, (uint)(vm.valstack_top - regs));
    CompiledFunction* target = th_lean_target(vm, setter, regs + callee_reg + 2, false);
    if (target == null || target.arguments_in_reg() || target.call_flags.rest_length_only) return pc;
    if (th_call_gate(cold)) return pc;
    TVal this_value = *receiver;
    regs[callee_reg] = setter;
    regs[callee_reg + 2] = *value;
    return th_enter_lean(pc, handlers, regs, cold, target, callee_reg, callee_reg, 1, true, true,
                         this_value, true);
}

// The cached store shared by PUTPROP and PUTPROPC: `key` is the interned
// string the instruction names, `value` the register being stored.
fn Instruction* th_put_cached(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold,
                              TVal* target, void* key, TVal* value, bool computed) @private @inline {
    Vm* vm = cold.vm;
    if (!target.is_object()) return pc;
    HObject* hobj = (HObject*)target.get_heapptr();
    if (hobj.get_class() != hobject::ObjClass.OBJECT
        || hobj.is_proxy() || hobj.flags.exotic_module_ns) return pc;
    hobject::ICEntry* ic = th_ic_at(cold, pc);
    if (ic.prop_idx == hobject::IC_PROP_ABSENT) {
        if (!hobject::ic_matches_absent_put(ic, hobj, key, cold.heap)) {
            return th_put_lookup(pc, handlers, regs, cold, hobj, (HString*)key, value, computed ? null : ic);
        }
        return th_put_absent(pc, handlers, regs, cold, hobj, ic, key, value);
    }
    if (ic.prop_flags.is_accessor && ic.has_proto && ic.key.borrow() == key && ic.shape_id == hobj.shape_id) {
        return th_call_setter(pc, handlers, regs, cold, hobj, ic, target, value);
    }
    // Shapes describe slot indices across receivers with distinct storage.
    // Exotic receivers must run their [[Set]] semantics in the switch.
    if (ic.key.borrow() != key || ic.shape_id != hobj.shape_id || ic.has_proto
        || ic.shape_gen != hobj.live_shape_generation(cold.heap)) {
        // A site that has cached nothing bails so the switch can fill the
        // cache. Otherwise the store runs by lookup, and a constant key also
        // moves the site's entry to this receiver, as the switch would.
        if (ic.key.borrow() == null && ((HString*)key).flags.is_interned) return pc;
        return th_put_lookup(pc, handlers, regs, cold, hobj, (HString*)key, value, computed ? null : ic);
    }
    if (ic.prop_flags.is_accessor || !ic.prop_flags.writable) return pc;
    hobject::PropValue* slot = &hobj.prop_values()[ic.prop_idx];
    // Replacing one non-heap value with another has no reference count or
    // barrier to maintain, which keeps the common numeric store a leaf. The
    // reference-counted and traced cases tail-call out of line.
    if (value.is_heap_allocated() || slot.get().is_heap_allocated()) {
        return th_store_slot_ref_next(pc, handlers, regs, cold, hobj, slot, value);
    }
    *slot = (hobject::PropValue)*value;
    return th_next(pc + 1, handlers, regs, cold);
}

// A store by lookup into a plain object: an own writable data property, or a
// new property when the receiver is extensible and the first holder of the key
// on its chain, if any, is a writable data property (OrdinarySet). The chain
// must consist of plain objects, so no proxy or exotic [[Set]] is skipped.
// Any other case returns false to the switch, which runs the whole of [[Set]]: an
// accessor or read-only property, an array index or hidden new key, or a
// non-extensible receiver. A non-null `ic` is refilled for the receiver.
fn bool put_by_lookup(heap::Heap* h, HObject* hobj, HString* key, TVal* value, hobject::ICEntry* ic,
                      bool fresh_name) @inline {
    HString* interned = h.ensure_interned(key);
    int idx = hobj.find_prop_idx((void*)interned, h);
    if (idx >= 0) {
        hobject::PropFlags flags = hobj.get_prop_flags((uint)idx, h);
        if (flags.is_accessor || !flags.writable) return false;
        // An own entry stays valid on a dictionary too, since indexes never
        // move. The hit path matches the key by pointer, so only the interned
        // key itself is cached.
        if (ic != null && interned == key) {
            hobject::ic_fill_put_own(ic, hobj, (uint)idx, flags, interned, h);
        }
        hobject::PropValue* slot = &hobj.prop_values()[idx];
        if (value.is_heap_allocated() || slot.get().is_heap_allocated()) {
            h.store_slot_ref(hobj, slot, value);
        } else {
            *slot = (hobject::PropValue)*value;
        }
        return true;
    }
    if (!hobj.flags.extensible || interned.flags.is_arridx || interned.flags.is_hidden) return false;
    HObject* cur = hobj.prototype;
    for (uint depth = 0; cur != null; depth++) {
        if (depth >= hobject::MAX_PROTO_DEPTH || !hobject::plain_property_object(cur)) return false;
        int at = cur.find_prop_idx((void*)interned, h);
        if (at >= 0) {
            hobject::PropFlags flags = cur.get_prop_flags((uint)at, h);
            if (flags.is_accessor || !flags.writable) return false;
            break;
        }
        cur = cur.prototype;
    }
    if (ic != null && cur == null && hobj.prototype != null) hobject::absent_chain_store(h, hobj.prototype, (void*)interned);
    uint incoming = hobj.shape_id;
    uint epoch = h.shape_recycle_epoch;
    if (fresh_name) hobj.note_computed_name(interned);
    if (!hobj.put_prop_new((void*)interned, *value, hobject::PROP_FLAGS_WEC, h)) return false;
    if (ic != null) {
        hobject::ic_fill_absent_put(ic, hobj, (void*)interned, incoming, hobj.shape_id, epoch, h);
    }
    return true;
}

fn Instruction* th_put_lookup(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold,
                              HObject* hobj, HString* key, TVal* value, hobject::ICEntry* ic) @private @noinline {
    bool fresh_name = pc.op == Opcode.PUTPROP && !key.flags.is_interned;
    if (!put_by_lookup(cold.heap, hobj, key, value, ic, fresh_name)) return pc;
    return th_next(pc + 1, handlers, regs, cold);
}

// a[i] = v on a dense array, for an index inside the dense part: the switch's
// dense indexed store without its growth and named-property cases, which bail.
// The dense part marks a hole with `undefined`, so storing `undefined` bails
// too. An append updates the length here only when no named "length" entry
// needs the switch's sync_named_length.
fn Instruction* th_put_array_element(Instruction* pc, HandlerTable* handlers, TVal* regs,
                                     ColdCtx* cold) @private @inline {
    Instruction insn = *pc;
    TVal* target = regs + insn.a;
    TVal* value = regs + insn.c;
    long index = regs[insn.b].get_fastint();
    if (!target.is_object() || value.is_undefined() || index < 0) return pc;

    HObject* array = (HObject*)target.get_heapptr();
    if (builtins::is_typed_array_class(array.get_class()) && !array.is_proxy()) return th_put_typed_element(pc, handlers, regs, cold, array);
    if (array.get_class() != hobject::ObjClass.ARRAY || array.is_proxy()
        || array.flags.has_indexed_named_prop || index >= (long)array.array_size) return pc;
    hobject::PropValue* elements = array.array_part();
    if (elements == null) return pc;

    hobject::PropValue* slot = &elements[(uint)index];
    if (slot.get().is_undefined()) {
        // A new index runs OrdinarySet, which must consult the prototype
        // chain and define the element: any chain but the clean usual one, an
        // array that is not extensible, and an append past a length that cannot
        // change go to the switch, keeping this handler free of calls.
        if (array.prototype != cold.heap.index_clean_proto || !array.flags.extensible) return pc;
        if ((uint)index >= *array.array_len_ptr()) {
            if (array.prop_count != 0 || !array.flags.array_len_writable) return pc;
            *array.array_len_ptr() = (uint)index + 1;
        }
        array.array_used++;
    }
    if (value.is_heap_allocated() || slot.get().is_heap_allocated()) {
        return th_store_slot_ref_next(pc, handlers, regs, cold, array, slot, value);
    }
    *slot = (hobject::PropValue)*value;
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_putprop(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    TVal* rb = regs + insn.b;
    if (rb.is_fastint()) return th_put_array_element(pc, handlers, regs, cold);
    if (!rb.is_string()) return pc;
    return th_put_cached(pc, handlers, regs, cold, regs + insn.a, rb.get_heapptr(), regs + insn.c, true);
}

fn Instruction* th_putpropc(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    return th_put_cached(pc, handlers, regs, cold, regs + insn.a,
                         cold.vm.current_func.constants[insn.c].get_heapptr(), regs + insn.b, false);
}

// PUTTHISC: `this.name = value`, the value in register A.
fn Instruction* th_putthisc(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    return th_put_cached(pc, handlers, regs, cold, &cold.act.this_binding,
                         cold.vm.current_func.constants[insn.c].get_heapptr(), regs + insn.a, false);
}

// NEWARR. The allocation is a call either way, so the handler is out of line and
// keeps its frame; what it saves is the round trip through the switch. It
// mirrors the switch case, which documents the register-ownership order. A
// failed allocation bails, and the switch repeats it and reports the failure.
fn Instruction* th_newarr(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    if (!alloc_newarr(cold.vm, cold.act, regs, *pc)) return pc;
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_newarr_const(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    if (!alloc_newarr_const(cold.vm, cold.act, regs, *pc)) return pc;
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_newarr_fill(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    if (!alloc_newarr_fill(cold.vm, cold.act, regs, *pc)) return pc;
    return th_next(pc + 1, handlers, regs, cold);
}

// NEWOBJ and NEWOBJ_SHAPE, out of line like th_newarr for the same reason. A
// failed allocation bails, and the switch repeats it and reports the failure.
fn Instruction* th_newobj(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    if (!alloc_newobj(cold.heap, cold.act, regs, *pc)) return pc;
    return th_next(pc + 1, handlers, regs, cold);
}

// The allocation ops' bodies, shared with the baseline tier's direct calls
// (jit_alloc). False when the allocation failed before the result register
// was written.
fn bool alloc_newarr(Vm* vm, Activation* act, TVal* regs, Instruction insn) @inline {
    TVal* ra = regs + insn.a;
    uint capacity_hint = insn.get_bc();
    vm.heap.set_reg_undefined(ra);
    HObject*? new_arr = vm.heap.alloc_object(hobject::ObjClass.ARRAY, capacity_hint);
    HObject* a = new_arr ?? null;
    if (a == null) return false;
    a.prototype = vm.heap.array_proto;
    vm.heap.set_reg_object(ra, a);
    track_heap_store(act, ra, (uint)insn.a);
    if (capacity_hint > a.array_size) a.grow_array(capacity_hint, vm.heap);
    return true;
}

fn bool alloc_newarr_const(Vm* vm, Activation* act, TVal* regs, Instruction insn) @inline {
    TVal* dst = regs + insn.a;
    vm.heap.set_reg_undefined(dst);
    HObject* array = vm.heap.alloc_constant_array(vm.current_func.constants + insn.get_bc()) ?? null;
    if (array == null) return false;
    vm.heap.set_reg_object(dst, array);
    track_heap_store(act, dst, (uint)insn.a);
    return true;
}

fn bool alloc_newarr_fill(Vm* vm, Activation* act, TVal* regs, Instruction insn) @inline {
    TVal* dst = regs + insn.a;
    vm.heap.set_reg_undefined(dst);
    HObject* array = vm.heap.alloc_array_of(regs + insn.b, insn.c) ?? null;
    if (array == null) return false;
    vm.heap.set_reg_object(dst, array);
    track_heap_store(act, dst, (uint)insn.a);
    return true;
}

// The new object needs no shading: allocation shades it during marking.
fn bool alloc_newobj(heap::Heap* h, Activation* act, TVal* regs, Instruction insn) @inline {
    TVal* ra = regs + insn.a;
    HObject*? new_obj = insn.op == Opcode.NEWOBJ_SHAPE
        ? h.alloc_shaped_object(insn.get_bc(), h.object_proto)
        : h.alloc_plain_object();
    HObject* o = new_obj ?? null;
    if (o == null) return false;
    if (insn.op == Opcode.NEWOBJ) o.shape_id = h.plain_root_shape();
    o.prototype = h.object_proto;
    ra.set_object(o);
    track_heap_store(act, ra, (uint)insn.a);
    return true;
}

// NEW_OBJ of a base constructor whose `prototype` read the switch has cached at
// this site. A constructor the switch has classified as simple has its stores
// replayed from their caches by init_simple_constructor without entering it;
// any other lean one runs on a lean frame that holds the instance as its
// `this`. Anything else, a cold cache or a failed allocation bails before the
// instance is published.
fn Instruction* th_new_obj(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    return @new_obj(pc, handlers, regs, cold, false);
}

// th_new_obj, and with `$jit` the baseline tier's native construct call.
macro Instruction* @new_obj(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold, bool $jit) @private {
    Vm* vm = cold.vm;
    Instruction insn = *pc;
    TVal callee = regs[insn.b];
    if (!callee.is_object()) return pc;
    HObject* ctor = (HObject*)callee.get_heapptr();
    if (!ctor.is_callable() || !ctor.is_constructable()
        || ctor.callable_kind() != hobject::CallableKind.COMPILED_FN) return pc;
    CompiledFunction* target = (*ctor.extra_ptr()).func.comp_func;
    if (target == null || target.is_arrow() || target.is_derived_ctor()
        || target.brand_name_hstr != null || target.field_init_func != null) return pc;
    bool simple = target.call_flags.simple_constructor;
    if (!simple && th_lean_target(vm, callee, regs + insn.b + 2, false) == null) return pc;
    hobject::ICEntry* ic = th_ic_at(cold, pc);
    hobject::ic_note_constructor(ic, target.func_index);
    if (ic.key.borrow() != (void*)vm.heap.strs[heap::BuiltinStr.PROTOTYPE] || ic.has_proto
        || ic.shape_id != ctor.shape_id || ic.shape_gen != ctor.shape_generation(vm.heap)
        || ic.prop_flags.is_accessor || ic.prop_idx >= ctor.prop_count) return pc;
    TVal proto = ctor.prop_values()[ic.prop_idx].get();
    TVal* ra = regs + insn.a;
    if (!proto.is_object()) return pc;
    if (!simple && @lean_gate(cold, $jit)) return pc;
    HObject* obj = vm.heap.alloc_plain_object() ?? null;
    if (obj == null) return pc;
    vm.heap.set_prototype(obj, (HObject*)proto.get_heapptr());
    if (!simple) {
        if (target.call_flags.constructor_capacity > hobject::INLINE_PROPS) {
            obj.reserve_props(vm.heap, constructor_reserve_capacity(target.call_flags.constructor_capacity));
        }
        // The frame holds the new object as its `this`, and its return
        // answers it unless the body returns an object.
        TVal this_value;
        this_value.set_object(obj);
        return th_enter_lean(pc, handlers, regs, cold, target, insn.b, insn.a, insn.c, false, false,
                             this_value, true, new_target: ctor);
    }
    if (!init_simple_constructor(vm, target, obj, regs + insn.b + 2, insn.c)) return pc;
    ra.set_object(obj);
    track_heap_store(cold.act, ra, (uint)insn.a);
    return th_next(pc + 1, handlers, regs, cold);
}

// Define element `index` on a fresh dense array literal. The generic
// CreateDataPropertyOrThrow cases stay in the switch: this path only handles an
// empty slot on an extensible array with no indexed named properties, holding a
// value that is not `undefined` (an `undefined` element is a hole in the dense
// part).
fn Instruction* th_init_array_element(Instruction* pc, HandlerTable* handlers, TVal* regs,
                                      ColdCtx* cold, TVal* target, long index, TVal* value) @private @inline {
    if (!target.is_object() || value.is_undefined()) return pc;

    HObject* array = (HObject*)target.get_heapptr();
    if (array == null || array.get_class() != hobject::ObjClass.ARRAY
        || array.is_proxy() || !array.flags.extensible
        || array.flags.has_indexed_named_prop) return pc;

    if (index < 0 || index >= (long)array.array_size) return pc;
    hobject::PropValue* elements = array.array_part();
    if (elements == null) return pc;
    hobject::PropValue* slot = &elements[(uint)index];
    if (!slot.get().is_undefined()) return pc;

    array.array_used++;
    if ((uint)index >= *array.array_len_ptr()) {
        *array.array_len_ptr() = (uint)index + 1;
    }
    // A non-heap value has no reference count or barrier to maintain.
    if (value.is_heap_allocated()) {
        return th_store_slot_ref_next(pc, handlers, regs, cold, array, slot, value);
    }
    *slot = (hobject::PropValue)*value;
    return th_next(pc + 1, handlers, regs, cold);
}

fn Instruction* th_initprop_array(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    TVal* key = regs + insn.b;
    if (!key.is_fastint()) return pc;
    return th_init_array_element(pc, handlers, regs, cold, regs + insn.a, key.get_fastint(), regs + insn.c);
}

fn Instruction* th_initelem(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    return th_init_array_element(pc, handlers, regs, cold, regs + insn.a, (long)insn.b, regs + insn.c);
}

// Initialize an empty fixed-shape object slot.
fn Instruction* th_init_slot(Instruction* pc, HandlerTable* handlers,
                             TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    TVal* target = regs + insn.a;
    TVal* value = regs + insn.c;
    if (!target.is_object()) return pc;

    HObject* object = (HObject*)target.get_heapptr();
    if (object == null || object.is_proxy()
        || object.get_class() != hobject::ObjClass.OBJECT
        || insn.b >= object.prop_count) return pc;
    hobject::PropValue* slots = object.prop_values();
    if (slots == null) return pc;
    hobject::PropValue* slot = &slots[insn.b];
    if (!slot.get().is_undefined()) return pc;

    // Only a heap value has a reference count or needs the write barrier.
    if (value.is_heap_allocated()) return th_store_slot_ref_next(pc, handlers, regs, cold, object, slot, value);
    *slot = (hobject::PropValue)*value;
    return th_next(pc + 1, handlers, regs, cold);
}

// The rare tail of th_resume_caller when the caller's function belongs to
// another realm: enter it, then bind the caller's burst state.
fn Instruction* th_resume_other_realm(HandlerTable* handlers, ColdCtx* cold, Activation* caller,
                                      CompiledFunction* caller_func) @private @noinline {
    Vm* vm = cold.vm;
    vm.heap.enter_realm(caller_func.realm);
    vm.current_func = caller_func;
    if (caller_func.ic_entries == null) return caller.curr_pc;
    th_bind_ic_bias(cold, caller_func.code, caller_func.ic_entries, caller_func.var_ic_entries);
    return th_next(caller.curr_pc, handlers, caller.bottom, cold);
}

// Pop the returning frame `fa`, making `caller` current; the result is
// already written.
macro void th_pop_frame(ColdCtx* cold, Activation* fa, Activation* caller) @private {
    Vm* vm = cold.vm;
    TVal* caller_top = fa.caller_valstack_top;
    fa.release_callee(vm.heap);
    vm.activation_count--;
    vm.gc_root_frame_count_changed();
    cold.act = caller;
    cold.capture_refs = null;
    vm.valstack_bottom = caller.bottom;
    vm.valstack_top = caller_top;
    *cold.regs_base_ptr = caller.bottom;
}

// Pop the returning frame `fa` and continue in `caller`. The result is already
// written. A leaf, so the return handlers tail-jump here with no frame of
// their own; an owned `this` is released by the caller of this routine.
fn Instruction* th_resume_caller(HandlerTable* handlers, ColdCtx* cold, Activation* fa,
                                 Activation* caller, bool cross_function) @private {
    $if $feat(OP_PROFILE): opprof_thread_complete(); $endif
    Vm* vm = cold.vm;
    Instruction* caller_pc = caller.curr_pc;
    th_pop_frame(cold, fa, caller);

    if (cross_function) {
        // The current burst's bounds and IC biases belong to the returning
        // callee. The switch picks up the caller from vm.current_func when the
        // burst returns (Dispatch.sync_code).
        CompiledFunction* caller_func = (CompiledFunction*)caller.func;
        if (vm.heap.realm != caller_func.realm) return th_resume_other_realm(handlers, cold, caller, caller_func);
        vm.current_func = caller_func;
        // A caller without caches (their allocation failed) runs on the switch.
        if (caller_func.ic_entries == null) return caller_pc;
        th_bind_ic_bias(cold, caller_func.code, caller_func.ic_entries, caller_func.var_ic_entries);
    }
    return th_next(caller_pc, handlers, caller.bottom, cold);
}

// The outermost frame of a Vm.run, entered by a host call, returning a heap
// value or holding tracked heap registers. The result goes to vm.return_val,
// which owns a reference of its own, so the value is pinned across the
// register sweep that may release its last other holder. Anything the switch's
// RET handles beyond a plain frame -- catchers, for-in state, a mapped
// arguments object, a construct or async frame -- bails to it.
fn Instruction* th_return_entry(Instruction* pc, ColdCtx* cold, TVal value,
                                bool is_undefined) @private @noinline {
    Vm* vm = cold.vm;
    Activation* fa = cold.act;
    if (fa.cat != null || fa.forin != null
        || ((CompiledFunction*)fa.func).maps_formals()
        || (fa.flags & ~TH_LEAN_FRAME_FLAGS) != 0
        || vm.heap.gc_safepoint_due(false)) {
        return pc;
    }
    if (is_undefined) value.set_undefined();
    bool pinned = value.is_heap_allocated() && value.get_heapptr() != null;
    if (pinned) ((types::HeapHeader*)value.get_heapptr()).incref();
    sweep_callee_regs(vm, fa);
    vm.activation_count = 0;
    vm.gc_root_frame_count_changed();
    vm.heap.tval_copy_ref(&vm.return_val, &value);
    if (pinned) vm.heap.decref_tval(&value);
    fa.release_callee(vm.heap);
    ((Dispatch*)cold.dispatch_ptr).needs_restart = true;
    $if $feat(OP_PROFILE): opprof_thread_complete(); $endif
    return pc;
}

// The return handlers' general path: a frame with tracked heap registers to
// sweep, an owned `this`, or a returned receiver. It calls into the heap, so it
// carries a full register-saving frame; th_try_fast_return reaches it only when
// its own leaf path does not apply.
fn Instruction* th_return_general(Instruction* pc, HandlerTable* handlers,
                                  ColdCtx* cold, TVal value, bool is_undefined) @private @noinline {
    Vm* vm = cold.vm;
    Activation* fa = cold.act;
    if (vm.activation_count > 1 && fa.retval != null) {
        Activation* caller = &vm.activations[vm.activation_count - 2];
        bool cross_function = caller.func != fa.func;
        // A base constructor's [[Construct]] answers its `this` unless the
        // body returned an object (ES2026 §10.2.2 [[Construct]]). A derived one's
        // does when the body returned undefined and super() has bound it; any
        // other value it returns throws, which the switch raises in the caller.
        bool construct = (fa.flags & ACT_FLAG_CONSTRUCT) != 0;
        bool derived = (fa.flags & ACT_FLAG_DERIVED) != 0;
        if (derived && !is_undefined && !value.is_object()) return pc;
        if (construct && (is_undefined || !value.is_object())) {
            if (!fa.this_binding.is_object()) return pc;
            value = fa.this_binding;
            is_undefined = false;
        }
        bool primitive_return = is_undefined || !value.is_heap_allocated();
        // Objects carry no count, so returning one is a store the caller's
        // watermark tracks. During marking it must already be shaded: the
        // sweep below removes the callee's copy, which may be the last one the
        // collector would scan (th_can_publish). Strings and other heap values
        // keep the switch path's write-back.
        bool object_return = false;
        if (!primitive_return && value.is_object() && value.get_heapptr() != null
            && caller.func != null && caller.bottom != null && th_can_publish(vm.heap, value)) {
            CompiledFunction* caller_func = (CompiledFunction*)caller.func;
            TVal* caller_end = caller.bottom + caller_func.num_regs;
            object_return = fa.retval >= caller.bottom && fa.retval < caller_end;
        }
        if (!primitive_return && !object_return) return pc;
        if (fa.func != vm.current_func) return pc;
        if (cross_function && (caller.func == null || caller.curr_pc == null)) return pc;
        if (fa.cat == null && fa.forin == null
            && !((CompiledFunction*)fa.func).maps_formals()
            && (fa.flags & ~(RET_FAST_FLAGS | ACT_FLAG_CONSTRUCT | ACT_FLAG_DERIVED)) == 0
            && !vm.heap.gc_safepoint_due(false)) {
            if (is_undefined) value.set_undefined();
            if (construct) record_constructor_capacity(fa);
            // Primitive and object return values survive the sweep in this
            // local copy. The tracked registers still need the same cleanup as
            // the general path before the sliding window is reused.
            sweep_callee_regs(vm, fa);
            TVal* result = fa.retval;
            if ((fa.flags & ACT_FLAG_BORROWED_CALLEE) == 0 && result.is_heap_allocated()) {
                vm.heap.decref_tval(result);
            }
            *result = value;
            if (object_return) {
                track_heap_store(caller, result, (uint)(result - caller.bottom));
            }
            fa.release_this(vm.heap);
            return th_resume_caller(handlers, cold, fa, caller, cross_function);
        }
    }
    return pc;
}

// The outermost frame of a Vm.run, entered by a host call: there is no caller
// register to write, so the pop stores the result in vm.return_val and asks
// Vm.run to unwind by restarting with no activation left. The frame has to be
// as plain as th_try_fast_return's leaf path requires; any other goes to
// th_return_entry. Out of line because the release of the previous
// return_val is a call, which would give the leaf path a frame.
fn Instruction* th_return_outermost(Instruction* pc, ColdCtx* cold, TVal value,
                                    bool is_undefined) @private @noinline {
    Vm* vm = cold.vm;
    Activation* fa = cold.act;
    if (fa.heap_reg_count == 0
        && (is_undefined || !value.is_heap_allocated())
        && (fa.flags & ~TH_LEAN_FRAME_FLAGS) == 0
        && fa.cat == null && fa.forin == null
        && !((CompiledFunction*)fa.func).maps_formals()
        && !vm.heap.gc_safepoint_due(false)) {
        if (is_undefined) value.set_undefined();
        vm.heap.decref_tval(&vm.return_val);
        vm.return_val = value;
        vm.activation_count = 0;
        vm.gc_root_frame_count_changed();
        fa.release_callee(vm.heap);
        ((Dispatch*)cold.dispatch_ptr).needs_restart = true;
        $if $feat(OP_PROFILE): opprof_thread_complete(); $endif
        return pc;
    }
    return th_return_entry(pc, cold, value, is_undefined);
}

// The registers a frame tracks as holding heap values: those below its
// watermark, within its window.
macro uint th_tracked_reg_count(Activation* fa) @private {
    uint count = fa.heap_reg_count;
    uint nregs = ((CompiledFunction*)fa.func).num_regs;
    return count < nregs ? count : nregs;
}

// Whether every tracked register holds a value with no count to release, such
// as an object, so that popping the frame is plain stores.
macro bool th_tracked_regs_uncounted(Activation* fa) @private {
    uint count = th_tracked_reg_count(fa);
    for (uint i = 0; i < count; i++) {
        if (fa.bottom[i].is_refcounted()) return false;
    }
    return true;
}

// The pop's sweep of such a frame: the stale bits must not outlive it.
macro void th_clear_tracked_regs(Activation* fa) @private {
    uint count = th_tracked_reg_count(fa);
    for (uint i = 0; i < count; i++) fa.bottom[i].set_undefined();
}

// RET and RETUNDEF. The leaf path covers the common return: a primitive
// result from a frame with no tracked heap registers and no owned `this`, so
// the pop is plain stores. The outermost frame goes to th_return_outermost,
// any other to th_return_general, and from there to the switch.
fn Instruction* th_try_fast_return(Instruction* pc, HandlerTable* handlers,
                                  ColdCtx* cold, TVal value, bool is_undefined) {
    Activation* fa = cold.act;
    Activation* caller;
    bool cross_function;
    if (th_leaf_return(cold.vm, fa, value, is_undefined, &caller, &cross_function)) {
        return th_resume_caller(handlers, cold, fa, caller, cross_function);
    }
    return th_return_slow(pc, handlers, cold, value, is_undefined);
}

// The leaf return's checks and result write-back: true when the frame `fa` is
// plain enough and its result is written into the caller's register, with
// `caller_out` and `cross_out` describing the caller the pop resumes.
macro bool th_leaf_return(Vm* vm, Activation* fa, TVal value, bool is_undefined,
                          Activation** caller_out, bool* cross_out, bool counted_ok = false) @private {
    if (th_frame_is_replaceable(vm, fa)
        && (counted_ok || fa.heap_reg_count == 0 || th_tracked_regs_uncounted(fa))
        && !vm.heap.gc_safepoint_due(false)) {
        Activation* caller = &vm.activations[vm.activation_count - 2];
        bool cross_function = caller.func != fa.func;
        TVal* result = fa.retval;
        // An object result is stored where the caller's watermark tracks it, so
        // it needs a register inside the caller's window and, during marking,
        // must already be shaded (th_return_general). With `counted_ok` a string
        // result is stored the same way, as tval_copy_ref stores it.
        bool string_return = counted_ok && !is_undefined && value.is_refcounted() && value.get_heapptr() != null;
        bool object_return = !is_undefined && value.is_heap_allocated();
        if (object_return) {
            object_return = (string_return || (value.is_object() && value.get_heapptr() != null
                && th_can_publish(vm.heap, value)))
                && caller.func != null && caller.bottom != null
                && result >= caller.bottom
                && result < caller.bottom + ((CompiledFunction*)caller.func).num_regs;
        }
        if ((is_undefined || !value.is_heap_allocated() || object_return)
            && (!cross_function || (caller.func != null && caller.curr_pc != null))
            && ((fa.flags & ACT_FLAG_BORROWED_CALLEE) != 0 || !result.is_refcounted())) {
            if (is_undefined) value.set_undefined();
            th_clear_tracked_regs(fa);
            if (string_return) {
                vm.heap.tval_copy_ref(result, &value);
            } else {
                *result = value;
            }
            if (object_return) track_heap_store(caller, result, (uint)(result - caller.bottom));
            *caller_out = caller;
            *cross_out = cross_function;
            return true;
        }
    }
    return false;
}

// th_try_fast_return's other cases, in one tail call so that it stays a leaf:
// a direct call to th_return_outermost, which always returns `pc`, is
// lowered as a call plus a return of the original `pc`, and the call frames
// the whole handler.
fn Instruction* th_return_slow(Instruction* pc, HandlerTable* handlers,
                               ColdCtx* cold, TVal value, bool is_undefined) @private @noinline {
    if (cold.vm.activation_count == 1) return th_return_outermost(pc, cold, value, is_undefined);
    return th_return_general(pc, handlers, cold, value, is_undefined);
}

fn Instruction* th_ret(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    Instruction insn = *pc;
    return th_try_fast_return(pc, handlers, cold, regs[insn.a], false);
}

fn Instruction* th_retundef(Instruction* pc, HandlerTable* handlers, TVal* regs, ColdCtx* cold) {
    TVal value; value.set_undefined();
    return th_try_fast_return(pc, handlers, cold, value, true);
}

// Entry point from Vm.run's inner loop. Runs a burst starting at pc; returns
// the resume pc (== pc if the first opcode isn't in the hot set). Never sets
// needs_restart/halt -- the switch loop re-decodes from the returned pc.
fn Instruction* run_threaded_burst(Instruction* pc, Instruction* code_end, TVal* regs, ColdCtx* cold) {
    if (pc >= code_end) return pc;
    // Caches are allocated on a function's first run; a function whose
    // allocation failed runs entirely on the switch.
    if (cold.ic_base == null || cold.var_ic_base == null) return pc;
    th_bind_ic_bias(cold, cold.code_base, cold.ic_base, cold.var_ic_base);
    cold.capture_refs = null;
    Instruction first = *pc;
    opprof_th_record(first.op);
    $if $feat(OP_PROFILE):
        Opcode saved_op = opprof_pending_op;
        bool saved_valid = opprof_pending_valid;
        bool saved_fused = opprof_pending_fused;
        opprof_thread_begin(first.op);
        defer {
            opprof_pending_op = saved_op;
            opprof_pending_valid = saved_valid;
            opprof_pending_fused = saved_fused;
        }
        return g_threaded_table.fns[first.op.ordinal](pc, &g_threaded_table, regs, cold);
    $else
        return g_threaded_table.fns[first.op.ordinal](pc, &g_threaded_table, regs, cold);
    $endif
}
