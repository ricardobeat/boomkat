module boomkat::vm;

import boomkat::types;
import boomkat::compiler;
import boomkat::bytecode;
import boomkat::heap;
import boomkat::hstring;
import boomkat::hobject;
import boomkat::env;
import boomkat::builtins;
import boomkat::esm;
import std::io;
import boomkat::re_bindings;
import std::math;

// ============================================================================
// GETPROP, PUTPROP, DELPROP, and the inline-cache paths
// ============================================================================
// Rethrow a pending proxy-op error (heap.error_value) in the current frame.
// Returns the opcode-handler result: {} when a catcher was found, VM_ERROR~ otherwise.
fn TVal? vm_proxy_rethrow(Vm* vm, Dispatch* ds) @local {
    TVal errv = vm.heap.error_value;
    vm.heap.has_error = false;
    if (!vm_throw_value(vm, errv, ds.act, &ds.curr_pc, &ds.needs_restart)) {
        return vm_uncaught_error(vm, &errv);
    }
    return (TVal){};
}

// Call an accessor's setter that the frame-staging paths cannot enter (a bound
// function, a callable proxy, a builtin with no dispatch index) through the
// host call, as a proxy trap is called, and rethrow what it throws here.
fn TVal? putprop_host_setter(Vm* vm, Dispatch* ds, TVal setter_fn, HObject* hobj, TVal put_val) @noinline @local {
    TVal this_tv;
    this_tv.set_object(hobj);
    TVal arg = put_val;
    vm.heap.call_fn((void*)vm, setter_fn, &arg, 1, this_tv);
    ds.regs_base = ds.act.bottom;
    if (vm.heap.has_error) return vm_proxy_rethrow(vm, ds);
    return (TVal){};
}

// Cold tail: TypeError for a property read on null/undefined. The bprintf +
// error-object allocation keeps the message construction out of the dispatch
// hot path, so this stays a call while the IC probe above it stays inline.
fn TVal? getprop_null_throw(Vm* vm, Dispatch* ds, bool is_null, HString* name) @noinline @local {
    char[types::ERROR_MSG_BUF] msg_buf;
    char[types::ERROR_MSG_BUF] name_text;
    int msg_len;
    if (name != null) {
        msg_len = (int)(io::bprintf(&msg_buf, "Cannot read properties of %s (reading '%s')",
                                    (is_null ? "null" : "undefined"),
                                    name.cesu8_zstr(name_text[..])) ?? msg_buf[:0]).len;
    } else {
        msg_len = (int)(io::bprintf(&msg_buf, "Cannot read properties of %s",
                                    (is_null ? "null" : "undefined")) ?? msg_buf[:0]).len;
    }
    char[] msg_slice = (msg_len > 0 && msg_len < types::ERROR_MSG_BUF) ? msg_buf[:msg_len] : msg_buf[:0];
    if (!vm_throw_error(vm, vm.heap.type_err_proto, msg_slice, ds.act, &ds.curr_pc, &ds.needs_restart)) {
        return VM_ERROR~;
    }
    return (TVal){};
}

// Cold tail: conditional heap store of a value into a register. Keeps the
// tval_copy_ref + track_heap_store sequence in one place so every path out of
// the handlers balances refcounts the same way. Small enough to inline into
// the IC-hit paths, which run it on every heap result.
fn void getprop_store(Vm* vm, Dispatch* ds, TVal* dst, TVal* src, uint reg) @inline @local {
    vm.heap.tval_copy_ref(dst, src);
    if (src.is_heap_allocated()) track_heap_store(ds.act, dst, reg);
}




// Cold tail: fill an IC slot for an own-property data hit. Preserves the
// incref-new-before-decref-old order: when the same string is re-cached at
// this slot whose only live reference is the IC entry, decref-first would
// free it before the incref.
fn void ic_fill_own(Vm* vm, Dispatch* ds, hobject::ICEntry* ic, HObject* hobj,
                    void* key, HObject* owner, uint prop_idx) @local {
    ic.shape_id = hobj.shape_id;
    ic.shape_gen = hobj.shape_generation(vm.heap);
    ic.has_proto = false;
    ic.chain_len = 0;
    ic.prop_idx = prop_idx;
    ic.prop_flags = owner.get_prop_flags(prop_idx, vm.heap);
    ic.key.set(vm.heap, (HString*)key);
}

// Cold tail: fill a read IC for `key`, found as a data property or an accessor
// on `owner`: the receiver itself or an object within IC_MAX_CHAIN prototype
// links. The entry records the objects stepped onto, so a hit revalidates the
// walk by identity and shape instead of searching the chain again. Returns
// false, leaving the entry alone, when the owner is deeper than the snapshot
// can describe, or a dictionary-mode object, which can gain a shadowing key
// with its shape unchanged, is the receiver while still gaining keys
// (Shape.dict_settled) or lies anywhere on a chain the epoch cannot cover.
fn bool ic_fill_read(Vm* vm, hobject::ICEntry* ic, HObject* hobj, void* key, HObject* owner) {
    return ic_fill_read_heap(vm.heap, ic, hobj, key, owner);
}

fn bool ic_fill_read_heap(heap::Heap* heap, hobject::ICEntry* ic, HObject* hobj, void* key, HObject* owner) {
    bool is_own = owner == hobj;
    uint chain_len = 0;
    void*[hobject::IC_MAX_CHAIN] chain_protos;
    uint[hobject::IC_MAX_CHAIN] chain_shapes;
    bool dict_receiver = !is_own && hobj.in_dict_mode(heap);
    bool dict_proto = dict_receiver;
    if (!is_own) {
        if (dict_receiver && !hobj.get_shape(heap).dict_settled()) return false;
        HObject* walk = hobj;
        while (chain_len < hobject::IC_MAX_CHAIN) {
            HObject* next = walk.prototype;
            if (next == null) return false;
            dict_proto = dict_proto || next.in_dict_mode(heap);
            chain_protos[chain_len] = (void*)next;
            chain_shapes[chain_len] = next.shape_id;
            chain_len++;
            if (next == owner) break;
            walk = next;
        }
        if (chain_protos[chain_len - 1] != (void*)owner) return false;
    }
    int owner_idx = owner.find_prop_idx(key, heap);
    if (owner_idx < 0) return false;
    // Ordinary named chains can share one mutation token, which also covers
    // dictionary-mode prototypes: their indexes move only through epoch-bumping
    // layout changes. The receiver's immediate prototype still needs an
    // identity guard: shape sharing alone does not imply the same prototype.
    // Other chains keep the bounded replay.
    bool epoch_chain = !is_own && hobject::plain_property_object(hobj)
        && !((HString*)key).is_arridx() && !((HString*)key).is_hidden();
    for (uint i = 0; epoch_chain && i < chain_len; i++) {
        epoch_chain = hobject::plain_property_object((HObject*)chain_protos[i]);
    }
    if (dict_proto && !epoch_chain) return false;
    if (chain_len > 0 && !hobject::ic_reserve_chain(ic, heap)) return false;
    if (epoch_chain && ic.key.borrow() == key) {
        hobject::ic_proto_note(ic, hobj.shape_id, hobj.prototype, heap);
    } else if (ic.chain != null && ic.chain.protos != null && ic.key.borrow() != key) {
        ic.chain.protos.count = 0;
    }
    ic.shape_id = hobj.shape_id;
    ic.shape_gen = hobj.shape_generation(heap);
    ic.has_proto = !is_own;
    if (!is_own) heap.root_store_object(owner);
    ic.chain_len = (char)chain_len;
    for (uint i = 0; i < chain_len; i++) {
        ic.chain.snapshot.protos[i] = chain_protos[i];
        ic.chain.snapshot.shapes[i] = chain_shapes[i];
    }
    ic.prop_idx = (uint)owner_idx;
    ic.prop_flags = owner.get_prop_flags((uint)owner_idx, heap);
    if (epoch_chain) {
        // A dictionary receiver is skipped like a prototype, and observed like one.
        if (dict_receiver) hobj.observe_prototype();
        for (uint i = 0; i < chain_len; i++) {
            ((HObject*)chain_protos[i]).observe_prototype();
        }
        ic.chain_len = hobject::IC_CHAIN_EPOCH;
        ic.chain.epoch.value = heap.prototype_epoch;
        ic.chain.epoch.current = &heap.prototype_epoch;
        ic.chain.epoch.first = hobj.prototype;
        ic.chain.epoch.owner = owner;
    }
    // Retain the new key before releasing the old one: re-caching the same
    // string whose only live reference is this entry would otherwise free it
    // before the retain.
    ic.key.set(heap, (HString*)key);
    return true;
}

// A read at the site of the entry `ic` whose receiver `hobj` the entry does not hold (an optimized
// load left for it), when one site meets both kinds of receiver: an epoch entry's receiver with
// the property as its own data property, or an own entry's (one shape or several) receiver that
// inherits it as an ordinary data property of a prototype an epoch entry could cache. The case
// joins the entry's prototype-read set, an own one with no owner (hobject::ICProtoCase). True when
// the set gained it.
fn bool ic_note_proto_read(Heap* heap, hobject::ICEntry* ic, HObject* hobj) {
    void* key = (void*)ic.key.borrow();
    if (key == null || ic.prop_flags.is_accessor) return false;
    bool epoch = ic.has_proto && ic.chain_len == hobject::IC_CHAIN_EPOCH && ic.chain != null;
    bool own = !ic.has_proto && (ic.chain_len == 0 || ic.chain_len == hobject::IC_CHAIN_POLY);
    if (!epoch && !own) return false;
    if (((HString*)key).is_arridx() || ((HString*)key).is_hidden()) return false;
    if (!hobject::plain_property_object(hobj) || hobj.in_dict_mode(heap)) return false;
    int own_idx = hobj.find_prop_idx(key, heap);
    if (own_idx >= 0) {
        if (!epoch || hobj.get_prop_flags((uint)own_idx, heap).is_accessor) return false;
        return hobject::ic_proto_add(ic, hobj.shape_id, hobj.prototype, null, (uint)own_idx, heap);
    }
    if (!hobject::ic_reserve_chain(ic, heap)) return false;
    HObject* walk = hobj;
    for (uint depth = 0; depth < hobject::IC_MAX_CHAIN; depth++) {
        walk = walk.prototype;
        if (walk == null || !hobject::plain_property_object(walk)) return false;
        int idx = walk.find_prop_idx(key, heap);
        if (idx < 0) continue;
        if (walk.get_prop_flags((uint)idx, heap).is_accessor) return false;
        for (HObject* p = hobj.prototype; p != walk; p = p.prototype) p.observe_prototype();
        walk.observe_prototype();
        return hobject::ic_proto_add(ic, hobj.shape_id, hobj.prototype, walk, (uint)idx, heap);
    }
    return false;
}

// Cold tail: the virtual .name/.length/.prototype reads on a LIGHTFUNC plus
// the Function.prototype fallback for every other key. Returns true when the
// read completed (including the throw on .caller/.arguments), false when the
// key was null and the caller must answer undefined.
fn bool lightfunc_meta_read(Vm* vm, Dispatch* ds, uint fn_idx, HString* key,
                            TVal* dst, uint dst_reg) @noinline @local {
    if (key == null) return false;
    if (key.equals("name")) {
        if (!heap::lf_is_deleted(&vm.heap.lf_deleted_props[0], fn_idx, 0)) {
            builtins::BuiltinMeta meta = builtins::builtin_get_metadata(fn_idx);
            if (meta.name.len > 0) {
                HString* name_str = intern_string(vm, meta.name);
                vm.heap.set_reg_string(dst, name_str);
            } else {
                dst.set_undefined();
            }
        } else if (vm.heap.function_proto != null) {
            TVal? result = vm.heap.function_proto.get_prop_proto(key, ds.vm.heap);
            if (try v = result) { vm.heap.tval_copy_ref(dst, &v); track_heap_store(ds.act, dst, dst_reg); }
            else { dst.set_undefined(); }
        } else { dst.set_undefined(); }
        return true;
    }
    if (key.equals("length")) {
        if (!heap::lf_is_deleted(&vm.heap.lf_deleted_props[0], fn_idx, 1)) {
            builtins::BuiltinMeta meta = builtins::builtin_get_metadata(fn_idx);
            if (meta.arity >= 0) {
                dst.set_number(meta.arity);
            } else {
                dst.set_undefined();
            }
        } else if (vm.heap.function_proto != null) {
            TVal? result = vm.heap.function_proto.get_prop_proto(key, ds.vm.heap);
            if (try v = result) { vm.heap.tval_copy_ref(dst, &v); track_heap_store(ds.act, dst, dst_reg); }
            else { dst.set_undefined(); }
        } else { dst.set_undefined(); }
        return true;
    }
    if (key.equals("prototype")) {
        if (!heap::lf_is_deleted(&vm.heap.lf_deleted_props[0], fn_idx, 2)) {
            HObject* proto_obj = lightfunc_get_proto(vm, fn_idx);
            if (proto_obj != null) {
                ds.vm.heap.shade_root_object(proto_obj);
                dst.set_object(proto_obj);
                track_heap_store(ds.act, dst, dst_reg);
            } else {
                dst.set_undefined();
            }
        } else if (vm.heap.function_proto != null) {
            TVal? result = vm.heap.function_proto.get_prop_proto(key, ds.vm.heap);
            if (try v = result) { vm.heap.tval_copy_ref(dst, &v); track_heap_store(ds.act, dst, dst_reg); }
            else { dst.set_undefined(); }
        } else { dst.set_undefined(); }
        return true;
    }
    if (key.equals("caller") || key.equals("arguments")) {
        // The function being inspected is a lightfunc, i.e. a built-in. ECMA-262
        // §16.2 Forbidden Extensions restricts `caller`/`arguments` on every
        // function that is not a legacy sloppy function declaration or
        // expression, and a built-in never is, so the pill fires whatever the
        // reading code's strictness — the same verdict restricted_fn_props
        // reaches for a null CompiledFunction on the object path.
        if (!poison_pill_throw(vm, ds, false)) {
            dst.set_undefined();
        }
        return true;
    }
    if (vm.heap.function_proto != null) {
        TVal? result = vm.heap.function_proto.get_prop_proto(key, ds.vm.heap);
        if (try v = result) {
            vm.heap.tval_copy_ref(dst, &v);
            track_heap_store(ds.act, dst, dst_reg);
        } else {
            dst.set_undefined();
        }
    } else {
        dst.set_undefined();
    }
    return true;
}

// Cold tail: force a deferred namespace before a property read. Takes the
// already-resolved key, since GETPROP coerces its dynamic key via get_prop_key
// while GETPROPC/2 pass their constant HString directly. Returns true when the
// read may proceed; on force failure the error is already rethrown.
fn bool deferred_ns_force(Vm* vm, Dispatch* ds, HObject* hobj, HString* key) @inline @local {
    if (hobj.flags.exotic_deferred_ns && !esm::deferred_trigger_exempt_key(key)) {
        if (!esm::force_deferred_namespace(vm.heap, vm, hobj)) {
            return false;
        }
    }
    return true;
}

// Cold tail: the strict-mode poison-pill throws. `is_callee` selects the
// arguments.callee message; otherwise the function caller/arguments message.
// Runs the throw and reports whether a catcher was found, like vm_throw_error.
fn bool poison_pill_throw(Vm* vm, Dispatch* ds, bool is_callee) @noinline @local {
    if (is_callee) {
        return vm_throw_error(vm, vm.heap.type_err_proto, "'callee', 'arguments', and 'arguments.caller' may not be accessed in strict mode", ds.act, &ds.curr_pc, &ds.needs_restart);
    }
    return vm_throw_error(vm, vm.heap.type_err_proto, "'caller' and 'arguments' properties may not be accessed on strict mode functions or the arguments objects for calls to them", ds.act, &ds.curr_pc, &ds.needs_restart);
}

// The AddRestrictedFunctionProperties poison pill (ES2026 §10.2.4) and the
// arguments.callee TypeError (ES2026 §10.4.4.6) only fire in strict code. In
// sloppy mode the access is permitted: `arguments.callee` returns the running
// function (this activation's callee), while `f.caller` / `f.arguments` return
// null. Per ES2026 §17.2 Forbidden Extensions and Annex B.3.2 / B.3.3.6, the value when
// permitted is null regardless of who called.
fn bool poison_pill_active(Vm* vm, Dispatch* ds) @inline {
    return ds.act.func != null && ((CompiledFunction*)ds.act.func).is_strict();
}

// ES2026 §17.2 Forbidden Extensions: `caller` and `arguments` are restricted
// on every function object except a legacy sloppy function declaration or
// expression. Arrows, generators, async functions and async generators are
// all "newer-type" functions, so the poison pill fires for them even when
// both the target and the reading code are sloppy. Plain sloppy functions
// expose their active caller. A null CompiledFunction is a
// built-in, which is likewise restricted.
fn bool restricted_fn_props(CompiledFunction* target_cf) @inline {
    return target_cf == null
        || target_cf.is_strict()
        || target_cf.is_arrow()
        || target_cf.is_user_generator()
        || target_cf.is_async()
        || target_cf.is_async_gen()
        // Concise methods, getters and setters (object-literal and class
        // alike) are methods, not function declarations or expressions.
        // has_home_object marks exactly those.
        || target_cf.has_home_object();
}

// Native reentry publishes the enclosing activation segment as shadow roots.
fn Activation* legacy_parent(Vm* vm, Activation* frame) {
    if (frame.parent != null) return frame.parent;
    for (ShadowActFrame* shadow = (ShadowActFrame*)vm.shadow_act_list;
         shadow != null; shadow = (ShadowActFrame*)shadow.prev) {
        if (shadow.count > 0 && shadow.acts + shadow.count <= frame) {
            return &shadow.acts[shadow.count - 1];
        }
    }
    return null;
}

// Recursive functions expose the caller of their newest invocation.
fn TVal legacy_function_caller(Vm* vm, Activation* current, HObject* target) {
    TVal result; result.set_null();
    for (Activation* frame = current; frame != null; frame = legacy_parent(vm, frame)) {
        if (!frame.tv_func.is_object() || (HObject*)frame.tv_func.get_heapptr() != target) continue;
        CompiledFunction* cf = (CompiledFunction*)frame.func;
        if (cf != null && cf.is_eval_fn()) continue;
        for (Activation* parent = legacy_parent(vm, frame); parent != null; parent = legacy_parent(vm, parent)) {
            CompiledFunction* caller = (CompiledFunction*)parent.func;
            if (caller == null || caller.is_eval_fn()) continue;
            if (caller.is_strict() || caller.is_user_generator()
                || caller.is_async() || caller.is_async_gen()) return result;
            if (parent.tv_func.is_object()) return parent.tv_func;
        }
        return result;
    }
    return result;
}

// Resolve `key` on a primitive receiver with full [[Get]] semantics: walk
// the boxed prototype chain, and when an accessor is found, invoke its
// getter with `this` = the primitive itself. The boxed wrapper here is only
// the lookup start, not the receiver; invoke_getter then applies ES2026 §10.2.1.2
// OrdinaryCallBindThis for the callee, so a strict getter keeps the primitive
// `this` while a sloppy one boxes it. Writes the result into `*dst`
// (register `dst_reg`) and sets `ds.needs_restart` if a JS-defined getter
// needs a call-frame restart.
fn void primitive_getprop(Vm* vm, Dispatch* ds, TVal* prim, HObject* proto, void* key,
                          TVal* dst, uint dst_reg) {
    // Walk starting at the wrapper prototype with the primitive as the
    // receiver, so a [[Get]] trap on the chain sees the original primitive
    // value (ES2026 §7.3.3 GetV -> §10.1.8.1 OrdinaryGet).
    hobject::PropLookupResult res = proto.get_prop_or_accessor_proto(key, true, ds.vm.heap, prim);
    if (res.kind == hobject::PropLookupKind.PROP_ACCESSOR) {
        if (invoke_getter(vm, &res.acc, prim, dst_reg, ds.act, &ds.curr_pc, &ds.needs_restart, ds.regs_base)) {
            ds.regs_base = ds.act.bottom;
        }
    } else if (res.kind == hobject::PropLookupKind.PROP_DATA) {
        vm.heap.tval_copy_ref(dst, &res.data_val);
        track_heap_store(ds.act, dst, dst_reg);
    } else {
        vm.heap.set_reg_undefined(dst);
    }
}

// A read on a primitive resolves against its wrapper prototype. An own data
// property there is cached by the prototype's shape in the site's IC, so a
// `s.indexOf(...)` site skips the property lookup. Accessors and inherited
// results take primitive_getprop.
fn void primitive_getprop_cached(Vm* vm, Dispatch* ds, TVal* prim, HObject* proto, HString* key,
                                 TVal* dst, uint dst_reg) @local {
    if (ds.ic_base != null) {
        hobject::ICEntry* ic = ds.ic_base + (uint)(ds.curr_pc - 1 - ds.code_base);
        int idx = -1;
        if (ic.key.borrow() == (void*)key && !ic.has_proto && ic.shape_id == proto.shape_id
            && !ic.prop_flags.is_accessor) {
            idx = (int)ic.prop_idx;
        } else {
            idx = proto.find_prop_idx((void*)key, vm.heap);
            if (idx >= 0 && !proto.get_prop_flags((uint)idx, vm.heap).is_accessor) {
                ic_fill_own(vm, ds, ic, proto, key, proto, (uint)idx);
            } else {
                idx = -1;
            }
        }
        if (idx >= 0) {
            TVal value = proto.prop_values()[(uint)idx].get();
            getprop_store(vm, ds, dst, &value, dst_reg);
            return;
        }
    }
    primitive_getprop(vm, ds, prim, proto, key, dst, dst_reg);
}

// Cold tail: run an accessor found by an object [[Get]] in the current frame.
// Covers the set-only private-member throw plus the invoke_getter dispatch,
// reporting the getter frame restart the same way on every path.
fn TVal? getprop_read_accessor(Vm* vm, Dispatch* ds, hobject::AccessorResult* acc,
                               HObject* hobj, TVal* dst, uint dst_reg, HString* key) @local {
    // ES2026 §7.3.30 PrivateGet: a set-only private accessor throws TypeError
    // on read (unlike a public set-only accessor, which reads as undefined).
    // Hidden-symbol keys are exclusively used for private members, so this
    // check never fires for public accessors.
    if ((!acc.accessor_fn.is_object() || acc.accessor_fn.get_heapptr() == null)
        && key != null && key.is_hidden()) {
        HString* priv_desc = key.unit_len() > 2
            ? vm.heap.str_slice(key, 2, key.unit_len()) : vm.heap.str_intern("?");
        if (!vm_throw_error_fmt_str(vm, vm.heap.type_err_proto,
                "Cannot read private member #%s from an object because it only has a setter",
                priv_desc, ds.act, &ds.curr_pc, &ds.needs_restart)) {
            return VM_ERROR~;
        }
        return (TVal){};
    }
    TVal obj_val;
    obj_val.set_object(hobj);
    if (invoke_getter(vm, acc, &obj_val, dst_reg, ds.act, &ds.curr_pc, &ds.needs_restart, ds.regs_base)) {
        ds.regs_base = ds.act.bottom;
        return (TVal){};
    }
    if (vm.has_error) return VM_ERROR~;
    return (TVal){};
}

// Sub-dispatch for GETPROP, GETPROPC, GETPROPC_CACHED, PUTPROP, DELPROP opcodes.
// [[Get]] on a LIGHTFUNC that has already been promoted to a real function
// object, which is where an assignment or a defineProperty on that builtin put
// its own properties. Returns false when the builtin has never been promoted,
// leaving the caller's metadata-based .name/.length/.prototype handling to run.
//
// The receiver passed to any accessor is the original LIGHTFUNC value rather
// than the promoted object. Both denote the same function and the LIGHTFUNC is
// what the program actually holds, so `this` stays === the value under test.
fn bool lightfunc_promoted_getprop(Vm* vm, Dispatch* ds, TVal* lf, void* key,
                                   TVal* dst, uint dst_reg) {
    HObject* pf = builtins::promoted_lightfunc_obj(vm.heap, *lf);
    if (pf == null || key == null) return false;
    primitive_getprop(vm, ds, lf, pf, key, dst, dst_reg);
    return true;
}

// The cached and uncached property reads differ only in their opcode: both
// name the destination register in A, the receiver in B and the key's
// constant index in C. Switching between them therefore rewrites the opcode
// alone, leaving the operands -- and the WIDE prefix that carries their high
// bytes -- exactly as the compiler emitted them.
fn void rewrite_read_opcode(Dispatch* ds, Opcode op) {
    ds.curr_pc[-1].op = op;
}

// Switch the property read at the current instruction back to its uncached
// form and run it again. The rewind has to reach the start of the
// instruction: a WIDE-prefixed one spans two words, and re-running only the
// payload would decode its operands as narrow and read the wrong registers.
// A WIDE word is never a payload, so the word before the payload is the
// prefix whenever there is one.
fn void downgrade_read_to_uncached(Dispatch* ds) {
    rewrite_read_opcode(ds, Opcode.GETPROPC);
    ds.curr_pc--;
    if (ds.curr_pc > ds.code_base && ds.curr_pc[-1].op == Opcode.WIDE) ds.curr_pc--;
}

fn TVal? dispatch_property(Dispatch* ds, Opcode op, TVal* ra, TVal* rb, TVal* rc, DecodedInsn insn) {
    Vm* vm = ds.vm;
    if (vm.heap.realm != null && rb.is_lightfunc()) {
        if (!builtins::promote_lightfunc_tval(vm.heap, rb)) return VM_ERROR~;
        track_heap_store(ds.act, rb, (uint)(rb - ds.act.bottom));
    }
    switch (op) {
        case Opcode.GETPROP:
        case Opcode.GETPROP_CACHE:
            if (rb.is_object()) {
                HObject* hobj = (HObject*)rb.get_heapptr();

                // Proxy exotic: route through [[Get]] before any cache/fast path.
                if (hobj.is_proxy()) {
                    void* pkey = get_prop_key(vm, rc);
                    if (pkey == null) { vm.heap.set_reg_undefined(ra); return (TVal){}; }
                    TVal pout;
                    if (!builtins::proxy_mop_get(vm, vm.heap, hobj, (HString*)pkey, *rb, &pout)) {
                        return vm_proxy_rethrow(vm, ds);
                    }
                    getprop_store(vm, ds, ra, &pout, (uint)insn.a);
                    return (TVal){};
                }

                // Deferred namespace (import defer): a string key runs
                // the module before the read, so the export accessor below
                // resolves a live binding instead of a TDZ one. Symbol keys
                // never trigger it, and the flag clears once forced, so this
                // costs one predictable branch on the ordinary path.
                if (hobj.flags.exotic_deferred_ns) {
                    void* dkey = get_prop_key(vm, rc);
                    if (!deferred_ns_force(vm, ds, hobj, (HString*)dkey)) {
                        return vm_proxy_rethrow(vm, ds);
                    }
                }

                // Inline Cache fast path: check shape + key, then resolve the
                // current receiver's slot or validate inherited storage.
                if (ds.ic_base != null) {
                    uint pc_off = (uint)(ds.curr_pc - 1 - ds.code_base);
                    hobject::ICEntry* ic = ds.ic_base + pc_off;
                    void* lookup_key = null;
                    if (rc.is_string()) lookup_key = rc.get_heapptr();
                    // Check shape_id first: most likely to differ on polymorphic sites.
                    if (lookup_key != null && ic.shape_id == hobj.shape_id && ic.key.borrow() == lookup_key) {
                        hobject::PropValue* ic_value = hobject::ic_resolve_value(ic, hobj);
                        if (ic_value != null) {
                            TVal ic_val = ic_value.get();
                            getprop_store(vm, ds, ra, &ic_val, (uint)insn.a);
                            return (TVal){};
                        }
                    }
                }

                // Fast path: dense array indexed access (a[i] where i is a non-negative integer)
                // Also handles ARGUMENTS exotic objects for arguments[i] access.
                // A named accessor entry shadows the dense slot: check it
                // first so a redefined index invokes the getter path below
                // instead of returning the stale dense value.
                hobject::ObjClass hobj_cls = hobj.get_class();
                if ((hobj_cls == hobject::ObjClass.ARRAY || hobj_cls == hobject::ObjClass.ARGUMENTS) && hobj.array_part() != null && (rc.is_fastint() || rc.is_number())) {
                    long idx_long = rc.is_fastint() ? rc.get_fastint() : (long)rc.get_number();
                    bool is_int_idx = rc.is_fastint() || rc.get_number() == (double)idx_long;
                    if (is_int_idx && idx_long >= 0 && idx_long < (long)hobj.array_size) {
                        if (hobj_cls == hobject::ObjClass.ARGUMENTS) {
                            int nidx = hobj.find_prop_idx(vm.heap.int_to_hstring(idx_long), vm.heap);
                            if (nidx >= 0 && hobj.get_prop_flags((uint)nidx, vm.heap).is_accessor) {
                                // Fall through to the named accessor path.
                            } else {
                            // Sloppy mapped arguments (ES2026 §10.4.4.7): the index
                            // aliases the owning activation's parameter register,
                            // which always holds the current value.
                            TVal mapped_v;
                            if (mapped_args_read(vm, hobj, (uint)idx_long, &mapped_v)) {
                                getprop_store(vm, ds, ra, &mapped_v, (uint)insn.a);
                                return (TVal){};
                            }
                            TVal? av = hobj.get_array_idx((uint)idx_long);
                            if (try v = av) {
                                getprop_store(vm, ds, ra, &v, (uint)insn.a);
                                return (TVal){};
                            }
                            // An array hole falls through to the prototype chain.
                            }
                        } else {
                            TVal? av = hobj.get_array_idx((uint)idx_long);
                            if (try v = av) {
                                getprop_store(vm, ds, ra, &v, (uint)insn.a);
                                return (TVal){};
                            }
                            // An element that an unpacked array holds with the value
                            // undefined lives only in the named table, where it is an
                            // own data property.
                            if (hobj.flags.has_indexed_named_prop) {
                                int nidx = hobj.find_prop_idx(vm.heap.int_to_hstring(idx_long), vm.heap);
                                if (nidx >= 0 && !hobj.get_prop_flags((uint)nidx, vm.heap).is_accessor) {
                                    TVal named = hobj.prop_values()[(uint)nidx].get();
                                    getprop_store(vm, ds, ra, &named, (uint)insn.a);
                                    return (TVal){};
                                }
                            }
                            // An array hole falls through to the prototype chain.
                        }
                    }
                }

                // An ARRAY exotic's .length comes straight from array_length.
                if (hobj_cls == hobject::ObjClass.ARRAY && rc.is_string() && rc.get_heapptr() == (void*)vm.heap.strs[heap::BuiltinStr.LENGTH]) {
                    vm.heap.set_reg_fastint(ra, (long)*hobj.array_len_ptr());
                    return (TVal){};
                }

                // TypedArray element access: ta[i] where i is a numeric index.
                // Out-of-bounds or detached reads as undefined, not a hole, so it never falls
                // through to the prototype chain.
                if (builtins::is_typed_array_class(hobj_cls)
                    && (rc.is_fastint() || rc.is_number())) {
                    long idx_long = rc.is_fastint() ? rc.get_fastint() : (long)rc.get_number();
                    bool is_int_idx = rc.is_fastint() || rc.get_number() == (double)idx_long;
                    HObject* buf = (*hobj.extra_ptr()).view.buffer;
                    uint shift = builtins::ta_elem_shift(hobj.get_class());
                    // Fixed (non-resizable) buffers: raw byte_length is authoritative.
                    // Resizable-backed views recompute effective length (tracking/OOB).
                    uint elem_count = (buf != null && (*buf.extra_ptr()).ab.resizable)
                        ? builtins::ta_element_count(hobj)
                        : (*hobj.extra_ptr()).view.byte_length >> shift;
                    if (is_int_idx && idx_long >= 0 && buf != null
                        && (*buf.extra_ptr()).ab.data != null
                        && (ulong)idx_long < (ulong)elem_count) {
                        char* base = (*buf.extra_ptr()).ab.data + (*hobj.extra_ptr()).view.byte_offset;
                        TVal v = builtins::ta_load_element(vm.heap, base, hobj.get_class(), (uint)idx_long);
                        getprop_store(vm, ds, ra, &v, (uint)insn.a);
                        return (TVal){};
                    }
                    vm.heap.set_reg_undefined(ra);
                    return (TVal){};
                }

                void* key = get_prop_key(vm, rc);
                if (key == null && vm.throw_pending) {
                    vm.throw_pending = false;
                    if (!vm_throw_value(vm, vm.throw_value, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                        return vm_uncaught_error(vm, &vm.throw_value);
                    }
                    return (TVal){};
                }
                // ToPropertyKey (§7.1.19) must be idempotent when a compound
                // assignment reuses this same key register for the follow-up
                // PUTPROP: `base[prop] *= expr()` may only call prop.toString()
                // once. GETPROP_CACHE, which is opt-in (see bytecode.c3), writes the
                // resolved string key back into rc so that a later
                // get_prop_key(vm, rc) on this register is a no-op (STRING
                // tag short-circuits without re-invoking ToPrimitive). Plain
                // GETPROP never does this: rc may alias a live local-variable
                // register (e.g. `arr[i]` where `i` is a parameter), and
                // unconditional writeback would silently corrupt the local.
                if (op == Opcode.GETPROP_CACHE && key != null && !rc.is_string()) {
                    TVal key_tv;
                    key_tv.set_string_borrowed(key);
                    vm.heap.tval_copy_ref(rc, &key_tv);
                    track_heap_store(ds.act, rc, (uint)insn.c);
                }

                // Integer-indexed exotic [[Get]] (ES2026 §10.4.5.4):
                // For TypedArray objects, any canonical numeric index string must
                // bypass OrdinaryGet and go through IntegerIndexedElementGet.
                // - Non-arridx numeric strings ("1.5", "-0", "NaN"): always undefined.
                // - Arridx strings ("0", "1", "2"): read element if in-bounds, else undefined.
                // Neither case walks the prototype chain, preventing spurious accessor hits.
                if (key != null
                    && builtins::is_typed_array_class(hobj_cls)) {
                    HString* key_hstr = (HString*)key;
                    if (!key_hstr.is_symbol()) {
                        if (key_hstr.is_arridx()) {
                            // Array-index string key ("0", "1", …): use II-exotic element read.
                            uint idx = key_hstr.array_index();
                            HObject* buf = (*hobj.extra_ptr()).view.buffer;
                            uint shift = builtins::ta_elem_shift(hobj_cls);
                            uint elem_count = (buf != null && (*buf.extra_ptr()).ab.resizable)
                                ? builtins::ta_element_count(hobj)
                                : (*hobj.extra_ptr()).view.byte_length >> shift;
                            if (buf != null && (*buf.extra_ptr()).ab.data != null
                                && (ulong)idx < (ulong)elem_count) {
                                char* base = (*buf.extra_ptr()).ab.data + (*hobj.extra_ptr()).view.byte_offset;
                                TVal v = builtins::ta_load_element(vm.heap, base, hobj_cls, idx);
                                getprop_store(vm, ds, ra, &v, (uint)insn.a);
                            } else {
                                vm.heap.set_reg_undefined(ra);
                            }
                            return (TVal){};
                        } else {
                            double cni_d;
                            if (builtins::is_canonical_numeric_index(vm.heap, key_hstr, &cni_d)) {
                                vm.heap.set_reg_undefined(ra);
                                return (TVal){};
                            }
                        }
                    }
                }

                if (key != null) {
                    // ES2026 §10.4.4.6: the arguments object's own `callee`
                    // decides the outcome, not the reading code's mode. A
                    // mapped (sloppy) arguments object installs callee as a
                    // data property holding the function value; a strict one
                    // installs the %ThrowTypeError% accessor, which throws on
                    // every invocation regardless of who reads it.
                    if (hobj_cls == hobject::ObjClass.ARGUMENTS
                        && key == (void*)vm.heap.strs[heap::BuiltinStr.CALLEE]) {
                        int cidx = hobj.find_prop_idx(key, ds.vm.heap);
                        if (cidx >= 0 && !hobj.get_prop_flags((uint)cidx, ds.vm.heap).is_accessor) {
                            vm.heap.copy_slot_to_tval(ra, &hobj.prop_values()[cidx]);
                            track_heap_store(ds.act, ra, (uint)insn.a);
                        } else if (cidx >= 0) {
                            if (!poison_pill_throw(vm, ds, true)) {
                                return VM_ERROR~;
                            }
                        }
                        // cidx < 0 (callee deleted or reconfigured): fall
                        // through to the ordinary property path below.
                        if (cidx >= 0) {
                            return (TVal){};
                        }
                    }
                    // ES2026 §10.2.4 AddRestrictedFunctionProperties: caller
                    // and arguments throw TypeError when the target function is
                    // strict (or its own property shadows the poison pill).
                    // Sloppy targets return null per Annex B.3.2.
                    if (hobj.is_callable() && hobj_cls == hobject::ObjClass.FUNCTION) {
                        HString* key_hstr = (HString*)key;
                        if (key_hstr != null && (key_hstr.equals("caller") || key_hstr.equals("arguments"))
                            && hobj.find_prop_idx(key, ds.vm.heap) < 0) {
                            // The target function's kind governs the poison
                            // pill, not the caller's. ES2026 §17.2 Forbidden
                            // Extensions restricts `caller`/`arguments` on
                            // every function except a legacy sloppy function
                            // declaration or expression, so arrows, generators
                            // and async functions all throw even when both the
                            // target and the reader are sloppy.
                            CompiledFunction* target_cf = (*hobj.extra_ptr()).func.comp_func;
                            bool target_strict = restricted_fn_props(target_cf);
                            if (target_strict) {
                                if (!poison_pill_throw(vm, ds, false)) {
                                    return VM_ERROR~;
                                }
                            } else {
                                TVal value; value.set_null();
                                if (key_hstr.equals("caller")) value = legacy_function_caller(vm, ds.act, hobj);
                                getprop_store(vm, ds, ra, &value, (uint)insn.a);
                            }
                            return (TVal){};
                        }
                    }
                    // STRING exotic: indexed access reads characters lazily from the primitive value.
                    // Handles both fastint/number keys (e.g. s[0]) and array-index string keys
                    // (e.g. s["0"]), avoiding the need to materialise per-character own properties.
                    if (hobj.flags.exotic_stringobj && (*hobj.extra_ptr()).prim.primitive_value.is_string()) {
                        long sidx = -1;
                        if (rc.is_fastint()) {
                            sidx = rc.get_fastint();
                        } else if (rc.is_number()) {
                            double d = rc.get_number();
                            if (d >= 0 && d == (double)(long)d) sidx = (long)d;
                        } else if (rc.is_string()) {
                            // String key that is a canonical array index (cached on HString)
                            HString* key_hstr = (HString*)rc.get_heapptr();
                            if (key_hstr != null && key_hstr.is_arridx()) {
                                sidx = (long)key_hstr.array_index();
                            }
                        }
                        if (sidx >= 0) {
                            HString* prim_str = (HString*)(*hobj.extra_ptr()).prim.primitive_value.get_heapptr();
                            if (sidx < (long)prim_str.unit_len()) {
                                uint cp = prim_str.unit_at((uint)sidx);
                                char[4] sbuf;
                                uint sblen = hstring::encode_codepoint(cp, sbuf[:4]);
                                HString* interned = intern_string(vm, sbuf[:sblen]);
                                if (interned != null) {
                                    vm.heap.set_reg_string(ra, interned);
                                } else {
                                    return VM_ERROR~;
                                }
                                return (TVal){};
                            }
                            // Out-of-range index on a string exotic: fall through to own-property
                            // lookup so that explicitly assigned out-of-range slots are still found.
                        }
                    }
                    // The megamorphic cache is probed inside
                    // get_prop_or_accessor_proto, which knows which receivers
                    // it may answer for; a probe out here would have to repeat
                    // those tests and would serve exotic receivers it must not.
                    hobject::PropLookupResult res = hobj.get_prop_or_accessor_proto(key, true, ds.vm.heap);
                    if (res.kind == hobject::PropLookupKind.PROP_ACCESSOR) {
                        if (catch err = getprop_read_accessor(vm, ds, &res.acc, hobj, ra, (uint)insn.a, (HString*)key)) { return err~; }
                        return (TVal){};
                        } else if (res.kind == hobject::PropLookupKind.PROP_DATA) {
                            // Sloppy mapped arguments: a NAMED index still
                            // aliases the parameter register while the map is
                            // live. The dense fast path above handled owner ==
                            // null hits; this covers the promoted named case.
                            if (res.owner == hobj && hobj_cls == hobject::ObjClass.ARGUMENTS && key != null) {
                                HString* mapped_key = (HString*)key;
                                if (mapped_key.is_arridx()) {
                                    TVal mapped_v;
                                    if (mapped_args_read(vm, hobj, mapped_key.array_index(), &mapped_v)) {
                                        getprop_store(vm, ds, ra, &mapped_v, (uint)insn.a);
                                        return (TVal){};
                                    }
                                }
                            }
                            getprop_store(vm, ds, ra, &res.data_val, (uint)insn.a);
                            // Populate IC for this site.
                            // Only cache OWN property lookups. Inherited lookups are not cached
                            // because the IC would have no way to detect modifications to
                            // intermediate objects in the prototype chain (e.g. when
                            // B.prototype.foo = ... is set, an IC that previously resolved
                            // b.foo via A.prototype would return a stale value). The shape
                            // itself encodes the proto and lookups always walk the current
                            // chain. A live
                            // mapped ARGUMENTS index never populates: the IC
                            // would snapshot the parameter's CURRENT value.
                            if (res.owner == hobj && res.owner != null && ds.ic_base != null) {
                                bool is_live_mapped = false;
                                if (hobj_cls == hobject::ObjClass.ARGUMENTS && key != null) {
                                    HString* mk = (HString*)key;
                                    if (mk.is_arridx()) {
                                        TVal probe_v;
                                        is_live_mapped = mapped_args_read(vm, hobj, mk.array_index(), &probe_v);
                                    }
                                }
                                if (!is_live_mapped) {
                                    uint pc_off = (uint)(ds.curr_pc - 1 - ds.code_base);
                                    int owner_idx = res.owner.find_prop_idx(key, ds.vm.heap);
                                    if (owner_idx >= 0) {
                                        ic_fill_own(vm, ds, ds.ic_base + pc_off, hobj, key, res.owner, (uint)owner_idx);
                                    }
                                }
                            }
                        } else {
                            vm.heap.set_reg_undefined(ra);
                        }
                    } else {
                        vm.heap.set_reg_undefined(ra);
                    }
            } else if (rb.is_null() || rb.is_undefined()) {
                HString* name_hstr = null;
                if (rc.is_string()) {
                    name_hstr = (HString*)rc.get_heapptr();
                }
                if (catch err = getprop_null_throw(vm, ds, rb.is_null(), name_hstr)) { return err~; }
            } else if (rb.is_string()) {
                // Check if this is a Symbol (0xFF-prefixed string)
                HString* h_str = (HString*)rb.get_heapptr();
                if (h_str != null && h_str.is_symbol() && vm.heap.symbol_proto != null) {
                    // Auto-box symbol primitive: resolve accessor properties
                    // (like the description getter) with the symbol itself as
                    // the receiver, not the temporary wrapper.
                    HString* key = get_prop_key(vm, rc);
                    if (key != null) {
                        primitive_getprop(vm, ds, rb, vm.heap.symbol_proto, key, ra, (uint)insn.a);
                        if (vm.has_error) return VM_ERROR~;
                    } else {
                        vm.heap.set_reg_undefined(ra);
                    }
                } else {
                    // Auto-box string primitive
                    HString* str_prim = (HString*)rb.get_heapptr();

                    // Fast path: numeric index → character at index. The fastint
                    // and number cases cover literals (`s[0]`, `s[0.0]`) and the
                    // string case covers canonical array-index string keys after
                    // TOPROPKEY (`s["0"]`, `s["0"]`). Mirrors the String exotic
                    // object [[GetOwnProperty]] for primitive sources, so a
                    // destructuring like `{ [0]: x } = "abc"` reads the
                    // character rather than walking the prototype chain.
                    long str_idx = -1;
                    if (rc.is_fastint()) {
                        str_idx = rc.get_fastint();
                    } else if (rc.is_number()) {
                        double d = rc.get_number();
                        if (d >= 0 && d == (double)(long)d) {
                            str_idx = (long)d;
                        }
                    } else if (rc.is_string()) {
                        HString* key_prim = (HString*)rc.get_heapptr();
                        if (key_prim != null && key_prim.is_arridx()) {
                            str_idx = (long)key_prim.array_index();
                        }
                    }
                    if (str_idx >= 0 && str_idx < (long)str_prim.unit_len()) {
                        uint cp = str_prim.unit_at((uint)str_idx);
                        char[4] cbuf;
                        uint cblen = hstring::encode_codepoint(cp, cbuf[:4]);
                        HString* interned = intern_string(vm, cbuf[:cblen]);
                        if (interned != null) {
                            vm.heap.set_reg_string(ra, interned);
                        } else {
                            return VM_ERROR~;
                        }
                        return (TVal){};
                    }

                    HString* key = get_prop_key(vm, rc);
                    if (key != null) {
                        // Fast path: .length → string character count
                        if (key == (void*)vm.heap.strs[heap::BuiltinStr.LENGTH]) {
                            vm.heap.set_reg_fastint(ra, (long)h_str.unit_len());
                            return (TVal){};
                        }
                        // A String exotic object's own properties include its
                        // indices (§10.4.3.1), so a key that is a canonical
                        // array index resolves to a character before the
                        // prototype chain is consulted. The numeric-rc fast
                        // path above misses this when the key arrives already
                        // interned as a string, as `s["0"]` and destructuring
                        // patterns do.
                        uint sidx = key.array_index();
                        if (sidx != hstring::ARRIDX_NONE
                                && sidx < str_prim.unit_len()) {
                            uint cp = str_prim.unit_at(sidx);
                            char[4] cbuf;
                            uint cblen = hstring::encode_codepoint(cp, cbuf[:4]);
                            HString* interned = intern_string(vm, cbuf[:cblen]);
                            if (interned == null) return VM_ERROR~;
                            vm.heap.set_reg_string(ra, interned);
                            return (TVal){};
                        }
                        // Slow path: full [[Get]] on String.prototype chain,
                        // invoking accessor getters with the primitive as this.
                        if (vm.heap.string_proto != null) {
                            // The key is a register here, not a constant index,
                            // when a function has too many constants for GETPROPC.
                            primitive_getprop_cached(vm, ds, rb, vm.heap.string_proto, key, ra, (uint)insn.a);
                            if (vm.has_error) return VM_ERROR~;
                        } else {
                            vm.heap.set_reg_undefined(ra);
                        }
                    } else {
                        vm.heap.set_reg_undefined(ra);
                    }
                }
            } else if (rb.is_number() || rb.is_fastint()) {
                // Auto-box number primitive: full [[Get]] on Number.prototype chain
                HString* key = get_prop_key(vm, rc);
                if (key != null && vm.heap.number_proto != null) {
                    primitive_getprop(vm, ds, rb, vm.heap.number_proto, key, ra, (uint)insn.a);
                    if (vm.has_error) return VM_ERROR~;
                } else {
                    vm.heap.set_reg_undefined(ra);
                }
            } else if (rb.is_boolean()) {
                // Auto-box boolean primitive: full [[Get]] on Boolean.prototype chain
                HString* key = get_prop_key(vm, rc);
                if (key != null && vm.heap.bool_proto != null) {
                    primitive_getprop(vm, ds, rb, vm.heap.bool_proto, key, ra, (uint)insn.a);
                    if (vm.has_error) return VM_ERROR~;
                } else {
                    vm.heap.set_reg_undefined(ra);
                }
            } else if (rb.is_bigint()) {
                // Auto-box BigInt primitive: full [[Get]] on BigInt.prototype chain.
                HString* key = get_prop_key(vm, rc);
                if (key != null && vm.heap.bigint_proto != null) {
                    primitive_getprop(vm, ds, rb, vm.heap.bigint_proto, key, ra, (uint)insn.a);
                    if (vm.has_error) return VM_ERROR~;
                } else {
                    vm.heap.set_reg_undefined(ra);
                }
            } else if (rb.is_lightfunc()) {
                // LIGHTFUNC: resolve .name and .length from metadata, other props from Function.prototype
                uint fn_idx = (uint)(usz)rb.get_heapptr();
                HString* key = get_prop_key(vm, rc);
                // A promoted builtin owns its properties, so it answers the
                // read before the metadata table, which knows only the three
                // virtual ones.
                if (lightfunc_promoted_getprop(vm, ds, rb, (void*)key, ra, (uint)insn.a)) {
                    return (TVal){};
                }
                if (key != null && !lightfunc_meta_read(vm, ds, fn_idx, key, ra, (uint)insn.a)) {
                    vm.heap.set_reg_undefined(ra);
                }
                if (vm.has_error) return VM_ERROR~;
            } else {
                vm.heap.set_reg_undefined(ra);
            }
            return (TVal){};

        case Opcode.GETPROPC:
        case Opcode.GETTHISC:
            // Fused LDCONST+GETPROP: key comes from constant pool (always a string).
            // GETTHISC reads from the frame's `this`, which `rb` points to.
            {
                TVal key_tval = ds.constants[(uint)insn.c];
                HString* key_hstr = (HString*)key_tval.get_heapptr();
                if (rb.is_object()) {
                    HObject* hobj = (HObject*)rb.get_heapptr();

                    // Proxy exotic: route through [[Get]] before the IC.
                    if (hobj.is_proxy()) {
                        TVal pout;
                        if (!builtins::proxy_mop_get(vm, vm.heap, hobj, key_hstr, *rb, &pout)) {
                            return vm_proxy_rethrow(vm, ds);
                        }
                        getprop_store(vm, ds, ra, &pout, (uint)insn.a);
                        return (TVal){};
                    }

                    // Deferred namespace (import defer): run the module
                    // before the read so the export accessor resolves a live
                    // binding rather than a TDZ one. A constant key is always
                    // a string, so this always triggers; the flag clears once
                    // forced, leaving one predictable branch.
                    if (!deferred_ns_force(vm, ds, hobj, key_hstr)) {
                        return vm_proxy_rethrow(vm, ds);
                    }

                    // Inline Cache fast path: key is always non-null, skip lookup_key check.
                    if (ds.ic_base != null) {
                        uint pc_off = (uint)(ds.curr_pc - 1 - ds.code_base);
                        hobject::ICEntry* ic = ds.ic_base + pc_off;
                        if (ic.key.borrow() == (void*)key_hstr && ic.shape_id == hobj.shape_id) {
                            hobject::PropValue* ic_value = hobject::ic_resolve_value(ic, hobj);
                            if (ic_value != null) {
                                TVal ic_val = ic_value.get();
                                getprop_store(vm, ds, ra, &ic_val, (uint)insn.a);
                                return (TVal){};
                            }
                            if (hobject::ic_matches_missing_read(ic, hobj, (void*)key_hstr, vm.heap)) {
                                vm.heap.set_reg_undefined(ra);
                                return (TVal){};
                            }
                        }
                    }

                    // ARRAY exotic: .length fast path
                    if (hobj.get_class() == hobject::ObjClass.ARRAY && (void*)key_hstr == (void*)vm.heap.strs[heap::BuiltinStr.LENGTH]) {
                        vm.heap.set_reg_fastint(ra, (long)*hobj.array_len_ptr());
                        return (TVal){};
                    }

                    void* key = (void*)key_hstr;
                    if (key != null) {
                        // ES2026 §10.4.4.6: the arguments object's own
                        // `callee` decides: a mapped (sloppy) object holds a
                        // data property with the function value, a strict one
                        // holds the %ThrowTypeError% accessor, which throws
                        // on every invocation.
                        if (hobj.get_class() == hobject::ObjClass.ARGUMENTS
                            && key == (void*)vm.heap.strs[heap::BuiltinStr.CALLEE]) {
                            int cidx2 = hobj.find_prop_idx(key, ds.vm.heap);
                            if (cidx2 >= 0 && !hobj.get_prop_flags((uint)cidx2, ds.vm.heap).is_accessor) {
                                vm.heap.copy_slot_to_tval(ra, &hobj.prop_values()[cidx2]);
                            } else if (cidx2 >= 0) {
                                if (!poison_pill_throw(vm, ds, true)) {
                                    return VM_ERROR~;
                                }
                            }
                            if (cidx2 >= 0) {
                                return (TVal){};
                            }
                        }
                        // ES2026 §10.2.4: f.caller / f.arguments throw in
                        // strict; sloppy returns null (Annex B.3.2). The
                        // caller/arguments own-property override (e.g. a
                        // class static getter) already short-circuits in
                        // OrdinaryGet above.
                        if (hobj.is_callable() && hobj.get_class() == hobject::ObjClass.FUNCTION
                            && (key_hstr.equals("caller") || key_hstr.equals("arguments"))
                            && hobj.find_prop_idx(key, ds.vm.heap) < 0) {
                            CompiledFunction* target_cf2 = (*hobj.extra_ptr()).func.comp_func;
                            bool target_strict2 = restricted_fn_props(target_cf2);
                            if (target_strict2) {
                                if (!poison_pill_throw(vm, ds, false)) {
                                    return VM_ERROR~;
                                }
                            } else {
                                TVal value; value.set_null();
                                if (key_hstr.equals("caller")) value = legacy_function_caller(vm, ds.act, hobj);
                                getprop_store(vm, ds, ra, &value, (uint)insn.a);
                            }
                            return (TVal){};
                        }
                        // Sloppy mapped arguments (ES2026 §10.4.4.7): a
                        // canonical index aliases the owning activation's
                        // parameter register, which holds the current value.
                        if (hobj.get_class() == hobject::ObjClass.ARGUMENTS && key_hstr.is_arridx()) {
                            TVal mapped_v;
                            if (mapped_args_read(vm, hobj, key_hstr.array_index(), &mapped_v)) {
                                getprop_store(vm, ds, ra, &mapped_v, (uint)insn.a);
                                return (TVal){};
                            }
                        }
                        // STRING exotic: string-key indexed access (array-index string keys like "0")
                        if (hobj.flags.exotic_stringobj && (*hobj.extra_ptr()).prim.primitive_value.is_string()) {
                            if (key_hstr != null && key_hstr.is_arridx()) {
                                long sidx = (long)key_hstr.array_index();
                                HString* prim_str = (HString*)(*hobj.extra_ptr()).prim.primitive_value.get_heapptr();
                                if (sidx < (long)prim_str.unit_len()) {
                                    uint cp = prim_str.unit_at((uint)sidx);
                                    char[4] sbuf;
                                    uint sblen = hstring::encode_codepoint(cp, sbuf[:4]);
                                    HString* interned = intern_string(vm, sbuf[:sblen]);
                                    if (interned != null) {
                                        vm.heap.set_reg_string(ra, interned);
                                    } else {
                                        return VM_ERROR~;
                                    }
                                    return (TVal){};
                                }
                            }
                        }
                        // Integer-indexed exotic [[Get]] (ES2026 §10.4.5.4) for GETPROPC.
                        // TypedArray string keys that are canonical numeric indices must
                        // bypass OrdinaryGet (no prototype chain walk).
                        {
                            hobject::ObjClass cls_c = hobj.get_class();
                            if (key_hstr != null && !key_hstr.is_symbol()
                                && builtins::is_typed_array_class(cls_c)) {
                                if (key_hstr.is_arridx()) {
                                    uint cidx = key_hstr.array_index();
                                    HObject* cbuf = (*hobj.extra_ptr()).view.buffer;
                                    uint cshift = builtins::ta_elem_shift(cls_c);
                                    uint ccount = (cbuf != null && (*cbuf.extra_ptr()).ab.resizable)
                                        ? builtins::ta_element_count(hobj)
                                        : (*hobj.extra_ptr()).view.byte_length >> cshift;
                                    if (cbuf != null && (*cbuf.extra_ptr()).ab.data != null
                                        && (ulong)cidx < (ulong)ccount) {
                                        char* cbase = (*cbuf.extra_ptr()).ab.data + (*hobj.extra_ptr()).view.byte_offset;
                                        TVal cv = builtins::ta_load_element(vm.heap, cbase, cls_c, cidx);
                                        getprop_store(vm, ds, ra, &cv, (uint)insn.a);
                                    } else {
                                        vm.heap.set_reg_undefined(ra);
                                    }
                                    return (TVal){};
                                } else {
                                    double cni_d;
                                    if (builtins::is_canonical_numeric_index(vm.heap, key_hstr, &cni_d)) {
                                        vm.heap.set_reg_undefined(ra);
                                        return (TVal){};
                                    }
                                }
                            }
                        }
                        // The megamorphic cache is probed inside
                        // get_prop_or_accessor_proto, which knows which
                        // receivers it may answer for.
                        hobject::PropLookupResult res = hobj.get_prop_or_accessor_proto(key, true, ds.vm.heap);
                        if (res.kind == hobject::PropLookupKind.PROP_ACCESSOR) {
                            // A cached getter lets the threaded handler call it
                            // without a lookup.
                            if (res.owner != null && ds.ic_base != null && res.acc.accessor_fn.is_object()
                                && ic_fill_read(vm, ds.ic_base + (uint)(ds.curr_pc - 1 - ds.code_base), hobj, key, res.owner)
                                && op == Opcode.GETPROPC) {
                                rewrite_read_opcode(ds, Opcode.GETPROPC_CACHED);
                            }
                            if (catch err = getprop_read_accessor(vm, ds, &res.acc, hobj, ra, (uint)insn.a, key_hstr)) { return err~; }
                            return (TVal){};
                        } else if (res.kind == hobject::PropLookupKind.PROP_DATA) {
                            // Sloppy mapped arguments (ES2026 §10.4.4.7): a
                            // NAMED index still aliases the owning
                            // activation's parameter register while the map
                            // is live (writable, or configurable). The dense
                            // path above already handled owner == null hits.
                            if (res.owner == hobj && hobj.get_class() == hobject::ObjClass.ARGUMENTS && key_hstr != null && key_hstr.is_arridx()) {
                                TVal mapped_v;
                                if (mapped_args_read(vm, hobj, key_hstr.array_index(), &mapped_v)) {
                                    getprop_store(vm, ds, ra, &mapped_v, (uint)insn.a);
                                    return (TVal){};
                                }
                            }
                            getprop_store(vm, ds, ra, &res.data_val, (uint)insn.a);
                            // Populate the IC for this site, caching own
                            // properties and anything found within
                            // IC_MAX_CHAIN prototype links. A live mapped
                            // ARGUMENTS index (handled above) never populates:
                            // the IC would snapshot the parameter's CURRENT
                            // value while later writes keep moving it.
                            if (res.owner != null && ds.ic_base != null) {
                                bool is_mapped_arg = res.owner == hobj
                                    && hobj.get_class() == hobject::ObjClass.ARGUMENTS
                                    && key_hstr != null && key_hstr.is_arridx();
                                if (is_mapped_arg) {
                                    TVal mapped_probe;
                                    if (mapped_args_read(vm, hobj, key_hstr.array_index(), &mapped_probe)) {
                                        return (TVal){};
                                    }
                                }
                                if (ic_fill_read(vm, ds.ic_base + (uint)(ds.curr_pc - 1 - ds.code_base), hobj, key, res.owner)
                                    && op == Opcode.GETPROPC) {
                                    // Upgrade to the cached variant now that the IC is populated.
                                    rewrite_read_opcode(ds, Opcode.GETPROPC_CACHED);
                                }
                            }
                        } else {
                            vm.heap.set_reg_undefined(ra);
                            if (ds.ic_base != null
                                && hobject::ic_fill_missing_read(ds.ic_base + (uint)(ds.curr_pc - 1 - ds.code_base),
                                                                 hobj, key, vm.heap)
                                && op == Opcode.GETPROPC) {
                                rewrite_read_opcode(ds, Opcode.GETPROPC_CACHED);
                            }
                        }
                    } else {
                        vm.heap.set_reg_undefined(ra);
                    }
                } else if (rb.is_null() || rb.is_undefined()) {
                    if (catch err = getprop_null_throw(vm, ds, rb.is_null(), key_hstr)) { return err~; }
                } else if (rb.is_string()) {
                    HString* h_str = (HString*)rb.get_heapptr();
                    if (h_str != null && h_str.is_symbol() && vm.heap.symbol_proto != null) {
                        if (key_hstr != null) {
                            primitive_getprop(vm, ds, rb, vm.heap.symbol_proto, key_hstr, ra, (uint)insn.a);
                            if (vm.has_error) return VM_ERROR~;
                        } else {
                            vm.heap.set_reg_undefined(ra);
                        }
                    } else {
                        // Auto-box string primitive. Mirror the String exotic
                        // object [[GetOwnProperty]] for canonical array-index
                        // string keys (`"abc"["0"]`), so a destructuring
                        // pattern with a literal numeric key (e.g.
                        // `{ 0: c } = "0"`) reads the character at that
                        // index instead of walking the prototype chain. An
                        // out-of-range index falls through to the prototype
                        // chain lookup so explicitly-assigned out-of-range
                        // slots are still found.
                        if (key_hstr != null && key_hstr.is_arridx()) {
                            long sidx = (long)key_hstr.array_index();
                            if (sidx < (long)h_str.unit_len()) {
                                uint cp = h_str.unit_at((uint)sidx);
                                char[4] sbuf;
                                uint sblen = hstring::encode_codepoint(cp, sbuf[:4]);
                                HString* interned = intern_string(vm, sbuf[:sblen]);
                                if (interned != null) {
                                    vm.heap.set_reg_string(ra, interned);
                                } else {
                                    return VM_ERROR~;
                                }
                                return (TVal){};
                            }
                        }
                        if (key_hstr != null) {
                            // Fast path: .length → string character count
                            if ((void*)key_hstr == (void*)vm.heap.strs[heap::BuiltinStr.LENGTH]) {
                                vm.heap.set_reg_fastint(ra, (long)h_str.unit_len());
                                return (TVal){};
                            }
                            // A String exotic's own properties include its indices
                            // (§10.4.3.1), so a canonical array index resolves to a
                            // character before the prototype chain. The constant key
                            // arrives interned, which the numeric fast path misses:
                            // `{0: c} = "x"` compiles to this opcode.
                            uint cidx = key_hstr.array_index();
                            if (cidx != hstring::ARRIDX_NONE && cidx < h_str.unit_len()) {
                                uint ccp = h_str.unit_at(cidx);
                                char[4] cbuf;
                                uint cblen = hstring::encode_codepoint(ccp, cbuf[:4]);
                                HString* cinterned = intern_string(vm, cbuf[:cblen]);
                                if (cinterned == null) return VM_ERROR~;
                                vm.heap.set_reg_string(ra, cinterned);
                                return (TVal){};
                            }
                            if (vm.heap.string_proto != null) {
                                primitive_getprop_cached(vm, ds, rb, vm.heap.string_proto, key_hstr, ra, (uint)insn.a);
                                if (vm.has_error) return VM_ERROR~;
                            } else {
                                vm.heap.set_reg_undefined(ra);
                            }
                        } else {
                            vm.heap.set_reg_undefined(ra);
                        }
                    }
                } else if (rb.is_number() || rb.is_fastint()) {
                    if (key_hstr != null && vm.heap.number_proto != null) {
                        primitive_getprop_cached(vm, ds, rb, vm.heap.number_proto, key_hstr, ra, (uint)insn.a);
                        if (vm.has_error) return VM_ERROR~;
                    } else {
                        vm.heap.set_reg_undefined(ra);
                    }
                } else if (rb.is_boolean()) {
                    if (key_hstr != null && vm.heap.bool_proto != null) {
                        primitive_getprop_cached(vm, ds, rb, vm.heap.bool_proto, key_hstr, ra, (uint)insn.a);
                        if (vm.has_error) return VM_ERROR~;
                    } else {
                        vm.heap.set_reg_undefined(ra);
                    }
                } else if (rb.is_bigint()) {
                    if (key_hstr != null && vm.heap.bigint_proto != null) {
                        primitive_getprop(vm, ds, rb, vm.heap.bigint_proto, key_hstr, ra, (uint)insn.a);
                        if (vm.has_error) return VM_ERROR~;
                    } else {
                        vm.heap.set_reg_undefined(ra);
                    }
                } else if (rb.is_lightfunc()) {
                    // LIGHTFUNC: resolve .name and .length from metadata, other props from Function.prototype
                    uint fn_idx = (uint)(usz)rb.get_heapptr();
                    // A promoted builtin owns its properties, so consult it
                    // before the metadata table, which knows only the three
                    // virtual ones.
                    if (lightfunc_promoted_getprop(vm, ds, rb, (void*)key_hstr, ra, (uint)insn.a)) {
                        return (TVal){};
                    }
                    if (key_hstr != null) {
                        // No `vm.has_error` check follows this call. That flag
                        // is set only where a throw found no catcher, and it is
                        // never cleared in this file, so once execution resumes
                        // (a later microtask, say) it is still set. Guarding
                        // here would read that stale state and fault on a read
                        // that itself never failed: `builtin.call` resolves
                        // `call` off Function.prototype, so a plain
                        // `Object.prototype.hasOwnProperty.call(...)` after an
                        // earlier uncaught throw aborted the whole script with
                        // a bare VM_ERROR. lightfunc_meta_read reports a failed
                        // read through its own return value instead.
                        (void)lightfunc_meta_read(vm, ds, fn_idx, key_hstr, ra, (uint)insn.a);
                    } else {
                        vm.heap.set_reg_undefined(ra);
                    }
                } else {
                    vm.heap.set_reg_undefined(ra);
                }
            }
            return (TVal){};

        case Opcode.GETPROPC_CACHED: {
            // Specialized GETPROPC: IC is known warm. Checks the shape and resolves
            // the receiver slot. Falls back to GETPROPC if validation fails.
            // key_tval/key_hstr are only needed on miss; defer them to avoid wasted loads on hit.
            if (rb.is_object() && ds.ic_base != null) {
                HObject* hobj = (HObject*)rb.get_heapptr();
                uint pc_off = (uint)(ds.curr_pc - 1 - ds.code_base);
                hobject::ICEntry* ic = ds.ic_base + pc_off;
                if (ic.shape_id == hobj.shape_id) {
                    hobject::PropValue* ic_value = hobject::ic_resolve_value(ic, hobj);
                    if (ic_value != null) {
                        TVal ic_val = ic_value.get();
                        getprop_store(vm, ds, ra, &ic_val, (uint)insn.a);
                        return (TVal){};
                    }
                    if (ic.prop_idx == hobject::IC_PROP_MISSING) {
                        if (hobject::ic_matches_missing_read(ic, hobj, ic.key.borrow(), vm.heap)) {
                            vm.heap.set_reg_undefined(ra);
                            return (TVal){};
                        }
                        downgrade_read_to_uncached(ds);
                        return (TVal){};
                    }
                    hobject::PropValue* accessor_slot = hobject::ic_resolve_slot(ic, hobj);
                    if (accessor_slot != null) {
                        hobject::AccessorResult acc = {
                            .accessor_fn = hobject::hobject_access_getter(accessor_slot.get()),
                            .this_obj = hobj,
                            .found = true,
                        };
                        if (acc.accessor_fn.is_object()) {
                            if (catch err = getprop_read_accessor(vm, ds, &acc, hobj, ra, (uint)insn.a,
                                                                  (HString*)ds.constants[(uint)insn.c].get_heapptr())) { return err~; }
                            return (TVal){};
                        }
                    }
                }
            }
            // IC miss or ds.ic_base null: downgrade back to GETPROPC and re-execute
            downgrade_read_to_uncached(ds);
            return (TVal){};
        }

        case Opcode.PUTPROP:
            // A LIGHTFUNC base carries no storage, so an assignment to one has
            // nowhere to land and the primitive path below reports "Cannot
            // create property on function". Promotion gives the write a real
            // function object, after which the ordinary object path applies
            // unchanged, including the caller/arguments poison pills.
            //
            // The promoted value stays a local rather than replacing the
            // register: a register write owes an incref and a track_heap_store
            // to stay within the frame's decref sweep, and the promotion cache
            // makes recomputing it on the next assignment a single load.
            TVal put_base = *ra;
            builtins::promote_lightfunc_tval(vm.heap, &put_base);
            if (put_base.is_object()) {
                HObject* hobj = (HObject*)put_base.get_heapptr();

                // Annex B.3.5 / ES2026 §10.2.4: f.caller = ... and f.arguments = ... throw
                // TypeError in both strict and sloppy modes (the Get can be
                // permitted via Annex B.3.2, the Set cannot — otherwise
                // restoring a poisoned value would unwedge the function).
                // Own-property override (e.g. class static setter `arguments`)
                // shadows the pill via OrdinarySet.
                if (hobj.is_callable() && hobj.get_class() == hobject::ObjClass.FUNCTION && rb.is_string()) {
                    HString* key_hstr = (HString*)rb.get_heapptr();
                    if (key_hstr != null && (key_hstr.equals("caller") || key_hstr.equals("arguments"))
                        && hobj.find_prop_idx((void*)key_hstr, ds.vm.heap) < 0) {
                        if (!poison_pill_throw(vm, ds, false)) {
                            return VM_ERROR~;
                        }
                        return (TVal){};
                    }
                }

                // Proxy exotic: route through [[Set]] UNLESS this is a private
                // field write. ECMA-262 PrivateFieldSet bypasses proxy traps: a
                // frozen Proxy's existing private fields are still modifiable,
                // and the field is stored on the proxy's [[ProxyTarget]] only
                // when the target was stamped via PrivateBrandAdd (the brand
                // was added to the proxy, not its target). Look up directly on
                // the proxy and update there, bypassing the [[Set]] trap.
                if (hobj.is_proxy()) {
                    void* pkey = get_prop_key(vm, rb);
                    bool is_private_set = pkey != null && ((HString*)pkey).is_hidden();
                    if (!is_private_set) {
                        if (pkey == null) { return (TVal){}; }
                        bool set_ok;
                        if (!builtins::proxy_mop_set(vm, vm.heap, hobj, (HString*)pkey, *rc, *ra, &set_ok)) {
                            return vm_proxy_rethrow(vm, ds);
                        }
                        if (!set_ok) {
                            // [[Set]] returning false throws only in strict code;
                            // sloppy drops the write silently (§13.15.2 PutValue).
                            if (ds.act.func != null && ((CompiledFunction*)ds.act.func).is_strict()) {
                                if (!vm_throw_error(vm, vm.heap.type_err_proto, "'set' on proxy: trap returned falsish", ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                    return VM_ERROR~;
                                }
                            }
                        }
                        return (TVal){};
                    }
                    // Private field write on a proxy: fall through to the
                    // ordinary private field path on the proxy itself (which
                    // may not be the original ProxyTarget - the field was
                    // stamped onto whatever `new C(proxy)` returned, which is
                    // the proxy object when the constructor returns `this`).
                    // No-op here; the existing private-field path below reads
                    // and writes through the proxy object's own table.
                }

                // Module Namespace Exotic [[Set]] (§10.4.6.11): always returns
                // false, which PutValue turns into a TypeError in strict code
                // and drops in sloppy code. A deferred namespace is NOT forced
                // by it: the write cannot succeed either way, so evaluating
                // first would be a side effect with nothing to show for it
                // (test262 import-defer/evaluation-triggers/ignore-set-string-*).
                if (hobj.flags.exotic_module_ns) {
                    // §10.4.6.12: [[Set]] on a namespace always returns false;
                    // only strict PutValue turns that into a TypeError.
                    if (ds.act.func != null && ((CompiledFunction*)ds.act.func).is_strict()) {
                        if (!vm_throw_error(vm, vm.heap.type_err_proto, "Cannot assign to read only property of module namespace object", ds.act, &ds.curr_pc, &ds.needs_restart)) {
                            return VM_ERROR~;
                        }
                    }
                    return (TVal){};
                }

                // TypedArray element write: convert FIRST, bounds-check AFTER
                // (ToNumber on rc can run user code, such as valueOf, that
                // detaches the buffer; spec requires the conversion to happen
                // regardless, then silently drop the store if now OOB).
                if (builtins::is_typed_array_class(hobj.get_class())
                    && (rb.is_fastint() || rb.is_number())) {
                    long idx_long = rb.is_fastint() ? rb.get_fastint() : (long)rb.get_number();
                    bool is_int_idx = rb.is_fastint() || rb.get_number() == (double)idx_long;
                    hobject::ObjClass ta_cls = hobj.get_class();

                    BuiltinContext conv_ctx;
                    conv_ctx.callee_obj = null;
                    conv_ctx.vm = vm;
                    conv_ctx.heap = vm.heap;
                    conv_ctx.should_throw = false;
                    // ta_write_element's rejection paths (Symbol/BigInt) write
                    // through ctx.result unconditionally, so it must not be stack garbage.
                    TVal conv_scratch; conv_scratch.set_undefined();
                    conv_ctx.result = builtins::result_slot(&conv_scratch);
                    TVal converted = *rc;
                    // Only run the (possibly side-effecting) conversion when
                    // the index is a plausible integer. A non-integer or negative
                    // indices are ignored per CanonicalNumericIndexString
                    // without needing to touch the value at all here, matching
                    // the "assignment is a no-op" spec outcome.
                    if (is_int_idx && idx_long >= 0) {
                        // Coerce the value to its element scalar ONCE. This may run
                        // user code (valueOf/toString/toPrimitive) that resizes and
                        // reallocates the backing buffer, so bounds and the data
                        // pointer must be (re-)derived AFTER coercion, and the store
                        // itself must use ta_store_scalar (which never re-enters).
                        builtins::TAScalar sc = builtins::ta_coerce_element(ta_cls, &converted, &conv_ctx);
                        if (conv_ctx.should_throw) {
                            if (!vm_throw_value(vm, conv_ctx.throw_value, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                return vm_uncaught_error(vm, &conv_ctx.throw_value);
                            }
                            return (TVal){};
                        }

                        HObject* buf = (*hobj.extra_ptr()).view.buffer;
                        uint shift = builtins::ta_elem_shift(ta_cls);
                        uint elem_count = (buf != null && (*buf.extra_ptr()).ab.resizable)
                            ? builtins::ta_element_count(hobj)
                            : (*hobj.extra_ptr()).view.byte_length >> shift;
                        // An immutable backing buffer makes every index invalid
                        // for a WRITE, so the store is dropped exactly as an
                        // out-of-bounds one is — after the conversion above,
                        // whose side effects the spec still requires.
                        if (buf != null && (*buf.extra_ptr()).ab.data != null
                            && !(*buf.extra_ptr()).ab.immutable
                            && (ulong)idx_long < (ulong)elem_count) {
                            char* base = (*buf.extra_ptr()).ab.data + (*hobj.extra_ptr()).view.byte_offset;
                            char* p = base + (idx_long << shift);
                            builtins::ta_store_scalar(p, ta_cls, &sc);
                        }
                        // Out-of-bounds, detached or immutable after conversion
                        // silently succeeds.
                    }
                    return (TVal){};
                }

                // Dense ARRAY indexed store (a[i] = v): array index P with
                // ToString(ToUint32(P))===P (ES2026 §6.1.7), capped at 2^24.
                // Guarded on array_part() != null, since after seal or freeze
                // it is abandoned and elements live as named properties.
                // ARGUMENTS skips this: its dense slot needs the
                // mapped-parameter sync and the accessor / non-writable
                // checks, which live on the ordinary named path below.
                // Storing `undefined` takes the named path: the dense part
                // marks holes with `undefined`, so a dense store would make
                // the index read as absent (`i in a`, Object.keys, forEach).
                if (hobj.get_class() == hobject::ObjClass.ARRAY
                    && hobj.array_part() != null
                    && !rc.is_undefined()
                    && (rb.is_fastint() || rb.is_number())) {
                    long idx_long = rb.is_fastint() ? rb.get_fastint() : (long)rb.get_number();
                    bool is_int_idx = rb.is_fastint() || rb.get_number() == (double)idx_long;
                    // A new index runs OrdinarySet, which must consult an
                    // inherited accessor or read-only element first.
                    if (is_int_idx && idx_long >= 0 && idx_long < 0xFFFFFFFFL && idx_long < 0x1000000L
                        && (hobj.dense_idx_present((uint)idx_long)
                            || hobj.dense_store_defines((uint)idx_long, vm.heap))) {
                        uint idx = (uint)idx_long;
                        // A named entry promoted by defineProperty owns the
                        // index, so the named path below must run the full
                        // OrdinarySet: invoke an accessor's setter, reject a
                        // non-writable data property (strict throws, sloppy
                        // drops silently), or write a writable one through to
                        // the dense copy. The object flag is sticky once any
                        // array-index key enters the named table, so ordinary
                        // dense arrays avoid interning and looking up every
                        // numeric write.
                        bool named_shadows = false;
                        if (hobj.flags.has_indexed_named_prop) {
                            int widx = hobj.find_prop_idx(vm.heap.int_to_hstring((long)idx), ds.vm.heap);
                            named_shadows = widx >= 0;
                        }
                        if (!named_shadows && hobj.set_array_idx(idx, *rc, ds.vm.heap)) {
                            // Update .length fast: use array_length field directly (ARRAY only)
                            if (hobj.get_class() == hobject::ObjClass.ARRAY && idx >= *hobj.array_len_ptr()) {
                                *hobj.array_len_ptr() = idx + 1;
                                // A "length" data property can already be
                                // materialised in the named table (e.g. by
                                // SETALEN for an array literal); this shadow
                                // update must not leave it stale. See
                                // hobject.c3's sync_named_length.
                                hobj.sync_named_length(ds.vm.heap);
                            }
                            return (TVal){};
                        }
                        // The dense write hit the capacity cap, so fall through to put_prop.
                    }
                }

                // Integer-indexed exotic [[Set]] (ES2026 §10.4.5.5) for TypedArray string keys.
                // This handles the case where receiver == hobj (the TypedArray itself).
                // - An arridx string key runs IntegerIndexedElementSet: convert the value,
                //   write if in-bounds (or no-op if OOB/detached).
                // - Non-arridx numeric-looking keys ("1.5", "-0", "NaN"): silently no-op.
                if (rb.is_string()
                    && builtins::is_typed_array_class(hobj.get_class())) {
                    HString* key_hstr = (HString*)rb.get_heapptr();
                    if (key_hstr != null && !key_hstr.is_symbol()) {
                        if (key_hstr.is_arridx()) {
                            // Array-index string key: perform IntegerIndexedElementSet.
                            // Value conversion (ToNumber) runs FIRST, THEN bounds check.
                            hobject::ObjClass ta_cls = hobj.get_class();
                            BuiltinContext conv_ctx;
                            conv_ctx.callee_obj = null;
                            conv_ctx.vm = vm;
                            conv_ctx.heap = vm.heap;
                            conv_ctx.should_throw = false;
                            // Same as the numeric-key site above: rejection paths
                            // write through ctx.result unconditionally.
                            TVal conv_scratch; conv_scratch.set_undefined();
                            conv_ctx.result = builtins::result_slot(&conv_scratch);
                            TVal converted = *rc;
                            // Coerce once, then re-derive bounds/pointer and store a
                            // scalar, since coercion may resize or realloc the buffer (see the
                            // numeric-key site above).
                            builtins::TAScalar sc = builtins::ta_coerce_element(ta_cls, &converted, &conv_ctx);
                            if (conv_ctx.should_throw) {
                                if (!vm_throw_value(vm, conv_ctx.throw_value, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                    return vm_uncaught_error(vm, &conv_ctx.throw_value);
                                }
                                return (TVal){};
                            }
                            uint idx = key_hstr.array_index();
                            HObject* buf = (*hobj.extra_ptr()).view.buffer;
                            uint shift = builtins::ta_elem_shift(ta_cls);
                            uint elem_count = (buf != null && (*buf.extra_ptr()).ab.resizable)
                                ? builtins::ta_element_count(hobj)
                                : (*hobj.extra_ptr()).view.byte_length >> shift;
                            if (buf != null && (*buf.extra_ptr()).ab.data != null
                                && (ulong)idx < (ulong)elem_count) {
                                char* base = (*buf.extra_ptr()).ab.data + (*hobj.extra_ptr()).view.byte_offset;
                                char* p = base + ((ulong)idx << shift);
                                builtins::ta_store_scalar(p, ta_cls, &sc);
                            }
                            // OOB/detached after conversion: spec says silently succeed.
                            return (TVal){};
                        } else {
                            double cni_d;
                            if (builtins::is_canonical_numeric_index(vm.heap, key_hstr, &cni_d)) {
                                // IntegerIndexedElementSet (§10.4.5.10) coerces the
                                // value (ToNumber/ToBigInt) BEFORE checking that the
                                // canonical numeric index is a valid integer index, so
                                // a non-arridx canonical index ("1.1", "-0", ...) is
                                // always out of bounds, so the write itself is a
                                // no-op, but the coercion must still run (and its
                                // exceptions must still propagate) rather than
                                // falling through to OrdinarySet, which would invoke
                                // the prototype's [[Get]]/[[Set]] instead.
                                hobject::ObjClass ta_cls = hobj.get_class();
                                BuiltinContext conv_ctx;
                                conv_ctx.callee_obj = null;
                                conv_ctx.vm = vm;
                                conv_ctx.heap = vm.heap;
                                conv_ctx.should_throw = false;
                                TVal conv_scratch; conv_scratch.set_undefined();
                                conv_ctx.result = builtins::result_slot(&conv_scratch);
                                TVal converted = *rc;
                                builtins::ta_coerce_element(ta_cls, &converted, &conv_ctx);
                                if (conv_ctx.should_throw) {
                                    if (!vm_throw_value(vm, conv_ctx.throw_value, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                        return vm_uncaught_error(vm, &conv_ctx.throw_value);
                                    }
                                }
                                return (TVal){};
                            }
                        }
                    }
                }

                // Inline Cache fast path for own property writes (string keys only)
                if (ds.ic_base != null && rb.is_string()
                    && hobj.get_class() == hobject::ObjClass.OBJECT
                    && !hobj.is_proxy()) {
                    uint pc_off = (uint)(ds.curr_pc - 1 - ds.code_base);
                    hobject::ICEntry* ic = ds.ic_base + pc_off;
                    void* wkey = rb.get_heapptr();
                    if (wkey != null && !((HString*)wkey).is_arridx()
                        && !((HString*)wkey).is_hidden()
                        && hobject::ic_matches_absent_put(ic, hobj, wkey, ds.vm.heap)) {
                        if (!hobj.append_cached_prop(ic, *rc, ds.vm.heap)) {
                            hobj.put_prop_new(wkey, *rc, hobject::PROP_FLAGS_WEC, ds.vm.heap);
                        }
                        return (TVal){};
                    }
                    if (wkey != null && ic.prop_idx != hobject::IC_PROP_ABSENT
                        && ic.key.borrow() == wkey && ic.shape_id == hobj.shape_id && !ic.has_proto
                        && ic.shape_gen == hobj.shape_generation(ds.vm.heap)) {
                        if (!ic.prop_flags.is_accessor
                            && ic.prop_flags.writable) {
                            vm.heap.store_slot_ref(hobj, &hobj.prop_values()[ic.prop_idx], rc);
                            return (TVal){};
                        }
                    }
                }

                // A length write on an ARRAY exotic: a plain assignment is Set(A, "length",
                // v, true) (ES2026 §6.2.5.6 PutValue), which OrdinarySet defines as
                // DefineOwnProperty(A, "length", {[[Value]]: v})
                // when "length" is an own data property (§10.1.9.2 step 4). Route
                // through the shared ArraySetLength algorithm (proxy.c3) so plain
                // assignment, Object.defineProperty, and Reflect.defineProperty all
                // apply the same double ToUint32/ToNumber coercion, writable checks,
                // and element-deletion semantics. A rejected definition (e.g.
                // non-writable length) throws TypeError in strict code and is
                // dropped in sloppy code.
                if (hobj.get_class() == hobject::ObjClass.ARRAY && rb.is_string() && rb.get_heapptr() == (void*)vm.heap.strs[heap::BuiltinStr.LENGTH]) {
                    builtins::ProxyDesc pd;
                    pd.has_value = true;
                    pd.value = *rc;
                    bool dok;
                    if (!builtins::array_set_length_desc(vm, vm.heap, hobj, &pd, &dok)) {
                        TVal t = vm.heap.error_value;
                        vm.heap.has_error = false;
                        if (!vm_throw_value(vm, t, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                            return vm_uncaught_error(vm, &t);
                        }
                        return (TVal){};
                    }
                    if (!dok) {
                        // ArraySetLength rejected (e.g. non-writable length):
                        // strict PutValue throws, sloppy silently drops (§13.15.2).
                        if (ds.act.func != null && ((CompiledFunction*)ds.act.func).is_strict()) {
                            if (!vm_throw_error(vm, vm.heap.type_err_proto, "Cannot assign to read only property 'length'", ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                return VM_ERROR~;
                            }
                        }
                    }
                    return (TVal){};
                }

                bool fresh_name = rb.is_string() && !((HString*)rb.get_heapptr()).flags.is_interned;
                void* key = get_prop_key(vm, rb);
                if (key == null && vm.throw_pending) {
                    vm.throw_pending = false;
                    if (!vm_throw_value(vm, vm.throw_value, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                        return vm_uncaught_error(vm, &vm.throw_value);
                    }
                    return (TVal){};
                }
                if (key != null) {
                    // Save the value before ensure_valstack may reallocate
                    TVal put_val = *rc;

                    // Single find_prop_idx call for both existence check and accessor check
                    int exist_idx = hobj.find_prop_idx(key, ds.vm.heap);
                    if (exist_idx >= 0) {
                        hobject::PropValue* entry = &hobj.prop_values()[exist_idx];
                        hobject::PropFlags exist_flags = hobj.get_prop_flags((uint)exist_idx, ds.vm.heap);
                        if (exist_flags.is_accessor) {
                            // An accessor property invokes its setter.
                            TVal setter_fn = hobject::hobject_access_setter(entry.get());
                            // No setter (get-only accessor): §10.1.9.3 / OrdinarySet
                            // returns false, which PutValue turns into a TypeError
                            // in strict code and drops in sloppy code (§13.15.2).
                            if (!setter_fn.is_object() || setter_fn.get_heapptr() == null) {
                                // OrdinarySet without a setter returns false;
                                // only strict PutValue turns it into a TypeError.
                                if (ds.act.func != null && ((CompiledFunction*)ds.act.func).is_strict()) {
                                    HString* nm = (HString*)key;
                                    if (!vm_throw_error_fmt_str(vm, vm.heap.type_err_proto, "Cannot set property '%s' which has only a getter", nm, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                        return VM_ERROR~;
                                    }
                                }
                                return (TVal){};
                            }
                            if (setter_fn.is_object() && setter_fn.get_heapptr() != null) {
                                HObject* setter_obj = (HObject*)setter_fn.get_heapptr();
                                // BUILTIN_FN setter (e.g. Function.prototype.caller/arguments
                                // thrower). Stage a call frame with [callee, this, value]
                                // mirroring the regular BUILTIN_FN dispatch, so the setter
                                // receives one argument (the assigned value) and the receiver
                                // is the accessor-owning object. Stage above the current
                                // activation's frame (not at vm.valstack[0..2]) so parent
                                // activation data is preserved.
                                if (setter_obj.is_callable()
                                    && setter_obj.callable_kind() == hobject::CallableKind.BUILTIN_FN
                                    && (*setter_obj.extra_ptr()).func.builtin_fn_index >= 0) {
                                    uint setter_fn_idx = (uint)(*setter_obj.extra_ptr()).func.builtin_fn_index;
                                    // Determine staging slot above the current activation's
                                    // register frame. PUTPROP's A/B/C are arbitrary live
                                    // locals so A+1.. cannot be used as scratch (unlike
                                    // GETPROP). num_regs may be unreliable for builtin-driven
                                    // frames; use vm.valstack_top clamped to bottom+num_regs.
                                    uint cur_num_regs = ds.act.func != null
                                        ? ((CompiledFunction*)ds.act.func).num_regs
                                        : (uint)(vm.valstack_top - ds.act.bottom);
                                    uint stage_offset = cur_num_regs;
                                    uint needed = (uint)(ds.act.bottom - vm.valstack) + stage_offset + 4;
                                    if (!ensure_valstack(vm, needed)) {
                                        return VM_ERROR~;
                                    }
                                    ds.regs_base = ds.act.bottom;
                                    TVal* stage = ds.act.bottom + stage_offset;
                                    // Advance valstack_top past the staged frame so builtin
                                    // dispatchers (e.g. those that re-enter the VM) see
                                    // GC-visible memory.
                                    TVal* stage_top = stage + 4;
                                    // These slots are above the frame, so they still hold
                                    // whatever an earlier deeper frame left there. Zero them
                                    // before valstack_top exposes them to the mark phase.
                                    zero_regs_undefined(stage, 0, 4);
                                    if (stage_top > vm.valstack_top) { vm.valstack_top = stage_top; }

                                    TVal setter_result; setter_result.set_undefined();
                                    builtins::BuiltinContext sctx;
                                    sctx.callee_obj = null;
                                    sctx.vm = vm;
                                    // regs = vm.valstack; base_reg = offset to stage, so the
                                    // builtin reads regs[base_reg-2] = stage[0] = callee,
                                    // regs[base_reg-1] = stage[1] = this, regs[base_reg] =
                                    // stage[2] = put_val. stage[0] is a borrow kept alive by
                                    // the accessor property; stage[1] carries the reference
                                    // set_object takes. All three are cleared after the
                                    // dispatch: the staging slots sit above this frame's
                                    // register window, so no frame initializes or sweeps
                                    // them, and pointer bits left behind are decref'd by
                                    // whichever enclosing frame owns the same slot.
                                    sctx.regs = vm.valstack;
                                    sctx.base_reg = (ushort)((uint)(stage - vm.valstack) + 2);
                                    sctx.argc = 1;
                                    sctx.result = builtins::result_slot(&setter_result);
                                    sctx.heap = vm.heap;
                                    TVal setter_this; setter_this.set_object(hobj);
                                    sctx.this_val = setter_this;
                                    sctx.is_constructor = false;
                                    sctx.needs_re_dispatch = false;
                                    sctx.re_nargs = 0;
                                    sctx.global_env = vm.global_env;
                                    sctx.should_throw = false;
                                    sctx.callee_obj = setter_obj;
                                    stage[0] = setter_fn;
                                    stage[1] = setter_this;
                                    stage[2] = put_val;
                                    builtins::dispatch_builtin(setter_fn_idx, &sctx);
                                    ds.regs_base = ds.act.bottom;
                                    // Clear the staged frame: registers hold no counts.
                                    stage[2].set_undefined();
                                    stage[0].set_undefined();
                                    stage[1].set_undefined();
                                    if (sctx.should_throw) {
                                        if (!vm_throw_value(vm, sctx.throw_value, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                            return vm_uncaught_error(vm, &sctx.throw_value);
                                        }
                                        return (TVal){};
                                    }
                                    return (TVal){};
                                }
                                if (setter_obj.is_callable() && (*setter_obj.extra_ptr()).func.comp_func != null) {
                                    CompiledFunction* target = (*setter_obj.extra_ptr()).func.comp_func;
                                    if (!vm_materialize(vm, target, ds.act, &ds.curr_pc, &ds.needs_restart)!) return (TVal){};
                                    // Stage the call frame above the caller's live registers:
                                    // PUTPROP's A/B/C are arbitrary live locals, so A+1.. cannot
                                    // be used as scratch (unlike GETPROP where A is a fresh temp).
                                    // Note: vm.valstack_top is not reliable here (builtin calls
                                    // may leave it below bottom + num_regs), so use num_regs.
                                    uint callee_reg = ds.act.func != null
                                        ? ((CompiledFunction*)ds.act.func).num_regs
                                        : (uint)(vm.valstack_top - ds.act.bottom);
                                    uint frame_start = callee_reg + 2;
                                    TVal* new_bottom = ds.act.bottom + frame_start;
                                    uint needed = (uint)(new_bottom - vm.valstack) + target.num_regs;

                                    if (ensure_valstack(vm, needed) && vm.activation_count < vm.activation_capacity) {
                                        new_bottom = ds.act.bottom + frame_start;
                                        TVal* caller_regs = ds.act.bottom;

                                        // Raw stores: these slots are above the initialized frame,
                                        // so tval_copy_ref would decref stale garbage. The setter fn
                                        // and object are kept alive by the property entry and ra.
                                        caller_regs[callee_reg] = setter_fn;
                                        TVal obj_tv;
                                        obj_tv.set_object(hobj);
                                        caller_regs[callee_reg + 1] = obj_tv;

                                        // Setter invocation is never async and never a construct call:
                                        // activation_begin clears async_promise, async_gen_state and
                                        // new_target, which the pooled slot would otherwise inherit.
                                        Activation* new_act = activation_begin(vm, setter_fn);

                                        EnvRecord* setter_var_env = (*setter_obj.extra_ptr()).func.var_env;
                                        if (try fv_s = env::env_create_function_scope(vm.heap, (*setter_obj.extra_ptr()).func.var_env, (*setter_obj.extra_ptr()).func.comp_func.scope_capacity())) { setter_var_env = fv_s; }
                                        new_act.parent = ds.act;
                                        new_act.func = target;
                                        new_act.var_env = setter_var_env;
                                        vm.heap.shade_root_env(new_act.var_env);
                                        new_act.lex_env = resolve_call_lex_env(vm, setter_obj, target, setter_var_env);
                                        vm.heap.shade_root_env(new_act.lex_env);
                                                                            new_act.cat = null;
                                        new_act.curr_pc = target.code;
                                        new_act.bottom = new_bottom;
                                        new_act.retval = null;  // setter return value is discarded
                                        new_act.flags = 0;
                                        if (target.has_direct_eval()) {
                                            new_act.flags |= ACT_FLAG_DIRECT_EVAL;
                                        }
                                        vm.heap.tval_copy_ref(&new_act.this_binding, &obj_tv);

                                        TVal* new_regs = new_act.bottom;
                                        mem::clear(new_regs, (sz)((usz)target.num_regs * TVal::size));
                                        // A setter always receives exactly one argument (the
                                        // assigned value). Any additional declared formal
                                        // parameters must be `undefined`, not the raw zeroed
                                        // bytes from memset (which decode as fastint 0 in this
                                        // TVal encoding, not undefined).
                                        for (uint pi = 1; pi < target.num_regs; pi++) {
                                            new_regs[pi].set_undefined();
                                        }
                                        vm.heap.tval_copy_ref(&new_regs[0], &put_val);

                                        // Setter bodies that reference `arguments` need a
                                        // bound arguments object (ES2026 §10.4.4.7). The
                                        // setter receives exactly one user arg (the assigned
                                        // value) and the rest are undefined if declared.
                                        if (target.uses_arguments()) {
                                            bind_arguments(vm, new_act, target, setter_obj, &put_val, 1, true);
                                        }

                                        publish_frame_top(vm, new_regs, target.num_regs, 1);
                                        vm.valstack_bottom = new_act.bottom;

                                        ds.act.curr_pc = ds.curr_pc;

                                        ds.needs_restart = true;
                                        return (TVal){};
                                    }
                                }
                                // Any other callable (a bound function, a callable proxy, a builtin with no
                                // dispatch index) is called through the host call.
                                if (setter_obj.is_callable()) return putprop_host_setter(vm, ds, setter_fn, hobj, put_val);
                            }
                        } else if (!exist_flags.writable) {
                            // ECMA-262 PrivateFieldSet skips [[Writable]] entirely: a frozen
                            // object's existing private field is still modifiable. Bypass the
                            // ordinary [[Set]] writability check when the key is a hidden
                            // symbol naming a private FIELD. Private methods/accessors are
                            // still rejected (PrivateSet §7.3.29 step 4 throws TypeError
                            // when the entry's [[Kind]] is "method" or "accessor").
                            bool is_private_field = key != null
                                && ((HString*)key).is_hidden()
                                && !exist_flags.is_private_method;
                            if (is_private_field) {
                                // Update value, preserve existing flags
                                vm.heap.store_slot_ref(hobj, entry, &put_val);
                            } else {
                                // Sloppy [[Set]] silently drops writes to non-writable
                                // own data properties (ES2026 §10.1.9.1 OrdinarySet +
                                // §6.2.4.5 SetMutableBinding on declarative envs); only
                                // strict mode throws. An accessor with a setter would
                                // still call through (handled above).
                                if (ds.act.func != null && ((CompiledFunction*)ds.act.func).is_strict()) {
                                    if (!vm_throw_error(vm, vm.heap.type_err_proto, "Cannot assign to read only property", ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                        return VM_ERROR~;
                                    }
                                    return (TVal){};
                                }
                                // The source register still owns the value after a failed write.
                                return (TVal){};
                            }
                        } else {
                            // Ordinary own data-property write: update the
                            // named slot. A mapped ARGUMENTS index also syncs
                            // the parameter register (mapped_args_write is a
                            // no-op once unmapped).
                            if (hobj.get_class() == hobject::ObjClass.ARGUMENTS && key != null) {
                                HString* mkey = (HString*)key;
                                if (mkey.is_arridx()) {
                                    mapped_args_write(vm, hobj, mkey.array_index(), &put_val);
                                }
                            }
                            // Update value, preserve existing flags
                            vm.heap.store_slot_ref(hobj, entry, &put_val);
                            // The shape and slot index apply to every ordinary
                            // receiver with this layout. Descriptor changes must
                            // miss the cache before writing through that index.
                            // The hit path matches on rb's own pointer, so a key
                            // that get_prop_key replaced (an uninterned string, or
                            // any coerced non-string) must not be cached under it.
                            if (ds.ic_base != null && rb.is_string() && rb.get_heapptr() == key) {
                                uint put_pc_off = (uint)(ds.curr_pc - 1 - ds.code_base);
                                hobject::ICEntry* put_ic = ds.ic_base + put_pc_off;
                                hobject::ic_fill_put_own(put_ic, hobj, (uint)exist_idx, exist_flags, (HString*)key, vm.heap);
                            }
                        }
                    } else {
                        // ARRAY exotic: element may live in the dense array part even when
                        // absent from the named-property table (string key "0" on an array
                        // that only has a dense slot at 0). Treat dense elements as own
                        // writable data properties (§10.1.9.2: an own property found is updated).
                        TVal dense_existing;
                        if (hobj.dense_arridx_lookup(key, &dense_existing)) {
                            HString* dense_key = (HString*)key;
                            uint dense_ai = (uint)dense_key.array_index();
                            // Sloppy mapped arguments (§9.4.4.8 [[Set]]): a
                            // non-writable named entry rejects the store
                            // (silently in sloppy); the dense slot itself
                            // carries no flags.
                            if (hobj.get_class() == hobject::ObjClass.ARGUMENTS) {
                                int widx = hobj.find_prop_idx(key, ds.vm.heap);
                                if (widx >= 0 && !hobj.get_prop_flags((uint)widx, ds.vm.heap).writable) {
                                    return (TVal){};
                                }
                                mapped_args_write(vm, hobj, dense_ai, &put_val);
                            }
                            // A dense `undefined` reads as a hole, so storing one
                            // moves the element to the named table, which records
                            // that the index is still present.
                            if (put_val.is_undefined()) {
                                hobj.put_prop(key, put_val, hobject::PROP_FLAGS_WEC, ds.vm.heap);
                                return (TVal){};
                            }
                            vm.heap.store_slot_ref(hobj, &hobj.array_part()[dense_ai], &put_val);
                            return (TVal){};
                        }

                        // Proxy or TypedArray anywhere on the prototype chain: both
                        // have exotic [[Set]] methods that OrdinarySetWithOwnDescriptor
                        // must recurse into (§9.1.9.2 step 2.b), not treat as a flat
                        // OrdinaryGetOwnProperty lookup, so run the full [[Set]]
                        // (receiver = hobj) through js_set_with_receiver.
                        {
                            HObject* pscan = hobj.prototype;
                            uint pdepth = 0;
                            while (pscan != null && pdepth < 256) {
                                if (pscan.is_proxy() || builtins::is_typed_array_class(pscan.get_class())) {
                                    bool sres;
                                    TVal recv_tv; recv_tv.set_object(hobj);
                                    if (!builtins::js_set_with_receiver(vm, vm.heap, hobj, (HString*)key, put_val, recv_tv, &sres)) {
                                        return vm_proxy_rethrow(vm, ds);
                                    }
                                    if (!sres) {
                                        if (ds.act.func != null && ((CompiledFunction*)ds.act.func).is_strict()) {
                                            if (!vm_throw_error(vm, vm.heap.type_err_proto, "'set' on proxy: trap returned falsish", ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                                return VM_ERROR~;
                                            }
                                        }
                                    }
                                    return (TVal){};
                                }
                                pscan = pscan.prototype;
                                pdepth++;
                            }
                        }

                        // Property doesn't exist: check prototype for accessors
                        hobject::AccessorResult acc = hobj.find_accessor_proto(key, false, ds.vm.heap, true);
                        // find_accessor_proto sets found=true for any accessor property on
                        // the chain, even a get-only one (accessor_fn left as undefined in
                        // that case). ES2026 §10.1.9.2 OrdinarySetWithOwnDescriptor returns false for
                        // an inherited accessor with no [[Set]], rather than creating an own
                        // property. Only a STRICT PutValue turns that false into a TypeError
                        // (§13.15.2); sloppy code drops the write silently, exactly as the
                        // own-property getter-only path above already does. The write is
                        // skipped either way, so the two modes differ only in the throw.
                        if (acc.found && (!acc.accessor_fn.is_object() || acc.accessor_fn.get_heapptr() == null)) {
                            if (ds.act.func != null && ((CompiledFunction*)ds.act.func).is_strict()) {
                                if (!vm_throw_error(vm, vm.heap.type_err_proto, "Cannot set property which has only a getter", ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                    return VM_ERROR~;
                                }
                            }
                            return (TVal){};
                        }
                        if (acc.found && acc.accessor_fn.is_object() && acc.accessor_fn.get_heapptr() != null) {
                            // Invoke setter from prototype
                            HObject* setter_obj = (HObject*)acc.accessor_fn.get_heapptr();
                            // BUILTIN_FN setter (e.g. Object.prototype.__proto__). Stage a
                            // call frame with [callee, this, value] above the current
                            // activation (mirrors the own-property setter path).
                            if (setter_obj.is_callable()
                                && setter_obj.callable_kind() == hobject::CallableKind.BUILTIN_FN
                                && (*setter_obj.extra_ptr()).func.builtin_fn_index >= 0) {
                                uint setter_fn_idx = (uint)(*setter_obj.extra_ptr()).func.builtin_fn_index;
                                uint cur_num_regs = ds.act.func != null
                                    ? ((CompiledFunction*)ds.act.func).num_regs
                                    : (uint)(vm.valstack_top - ds.act.bottom);
                                uint stage_offset = cur_num_regs;
                                uint needed = (uint)(ds.act.bottom - vm.valstack) + stage_offset + 4;
                                if (!ensure_valstack(vm, needed)) {
                                    return VM_ERROR~;
                                }
                                ds.regs_base = ds.act.bottom;
                                TVal* stage = ds.act.bottom + stage_offset;
                                TVal* stage_top = stage + 4;
                                // See the own-property setter path above.
                                zero_regs_undefined(stage, 0, 4);
                                if (stage_top > vm.valstack_top) { vm.valstack_top = stage_top; }

                                TVal setter_result; setter_result.set_undefined();
                                builtins::BuiltinContext sctx;
                                sctx.callee_obj = null;
                                sctx.vm = vm;
                                sctx.regs = vm.valstack;
                                sctx.base_reg = (ushort)((uint)(stage - vm.valstack) + 2);
                                sctx.argc = 1;
                                sctx.result = builtins::result_slot(&setter_result);
                                sctx.heap = vm.heap;
                                TVal setter_this; setter_this.set_object(hobj);
                                sctx.this_val = setter_this;
                                sctx.is_constructor = false;
                                sctx.needs_re_dispatch = false;
                                sctx.re_nargs = 0;
                                sctx.global_env = vm.global_env;
                                sctx.should_throw = false;
                                sctx.callee_obj = setter_obj;
                                stage[0] = acc.accessor_fn;
                                stage[1] = setter_this;
                                stage[2] = put_val;
                                builtins::dispatch_builtin(setter_fn_idx, &sctx);
                                ds.regs_base = ds.act.bottom;
                                // Clear the whole staged frame; see the own-property
                                // setter path above for why the slots cannot be left
                                // populated.
                                stage[2].set_undefined();
                                stage[0].set_undefined();
                                stage[1].set_undefined();
                                if (sctx.should_throw) {
                                    if (!vm_throw_value(vm, sctx.throw_value, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                        return vm_uncaught_error(vm, &sctx.throw_value);
                                    }
                                }
                                return (TVal){};
                            }
                            if (setter_obj.is_callable() && (*setter_obj.extra_ptr()).func.comp_func != null) {
                                CompiledFunction* target = (*setter_obj.extra_ptr()).func.comp_func;
                                    if (!vm_materialize(vm, target, ds.act, &ds.curr_pc, &ds.needs_restart)!) return (TVal){};
                                // The site's entry names the setter's holder, as a read's names a
                                // getter's: the threaded store calls it from there (th_call_setter).
                                hobject::ICEntry* set_ic = ds.ic_base == null ? null : ds.ic_base + (uint)(ds.curr_pc - 1 - ds.code_base);
                                bool cached = set_ic != null && set_ic.prop_flags.is_accessor && set_ic.has_proto
                                    && set_ic.shape_id == hobj.shape_id && set_ic.key.borrow() == key
                                    && hobject::ic_resolve_slot(set_ic, hobj) != null;
                                if (set_ic != null && !cached && rb.is_string() && rb.get_heapptr() == key && acc.owner != null
                                    && hobj.get_class() == hobject::ObjClass.OBJECT) {
                                    target.classify_lean_call();
                                    ic_fill_read_heap(vm.heap, ds.ic_base + (uint)(ds.curr_pc - 1 - ds.code_base), hobj, key, acc.owner);
                                }

                                // Stage the call frame above the caller's live registers
                                // (see own-property setter path above).
                                uint callee_reg = ds.act.func != null
                                    ? ((CompiledFunction*)ds.act.func).num_regs
                                    : (uint)(vm.valstack_top - ds.act.bottom);
                                uint frame_start = callee_reg + 2;
                                TVal* new_bottom = ds.act.bottom + frame_start;
                                uint needed = (uint)(new_bottom - vm.valstack) + target.num_regs;

                                if (ensure_valstack(vm, needed) && vm.activation_count < vm.activation_capacity) {
                                    new_bottom = ds.act.bottom + frame_start;
                                    TVal* caller_regs = ds.act.bottom;

                                    caller_regs[callee_reg] = acc.accessor_fn;
                                    TVal obj_tv;
                                    obj_tv.set_object(acc.this_obj);
                                    caller_regs[callee_reg + 1] = obj_tv;

                                    // Setter invocation is never async and never a construct call:
                                    // activation_begin clears async_promise, async_gen_state and
                                    // new_target, which the pooled slot would otherwise inherit.
                                    Activation* new_act = activation_begin(vm, acc.accessor_fn);

                                    EnvRecord* setter_var_env = (*setter_obj.extra_ptr()).func.var_env;
                                    if (try fv_s = env::env_create_function_scope(vm.heap, (*setter_obj.extra_ptr()).func.var_env, (*setter_obj.extra_ptr()).func.comp_func.scope_capacity())) { setter_var_env = fv_s; }
                                    new_act.parent = ds.act;
                                    new_act.func = target;
                                    new_act.var_env = setter_var_env;
                                    vm.heap.shade_root_env(new_act.var_env);
                                    new_act.lex_env = resolve_call_lex_env(vm, setter_obj, target, setter_var_env);
                                    vm.heap.shade_root_env(new_act.lex_env);
                                                                    new_act.cat = null;
                                    new_act.curr_pc = target.code;
                                    new_act.bottom = new_bottom;
                                    new_act.retval = null;  // setter return value is discarded
                                    new_act.flags = 0;
                                    if (target.has_direct_eval()) {
                                        new_act.flags |= ACT_FLAG_DIRECT_EVAL;
                                    }
                                    vm.heap.tval_copy_ref(&new_act.this_binding, &obj_tv);

                                    TVal* new_regs = new_act.bottom;
                                    for (uint pi = 0; pi < target.num_regs; pi++) new_regs[pi].set_undefined();
                                    vm.heap.tval_copy_ref(&new_regs[0], &put_val);

                                    // Setter bodies that reference `arguments` need a
                                    // bound arguments object (ES2026 §10.4.4.7). Mirror
                                    // of the own-property setter path above.
                                    if (target.uses_arguments()) {
                                        bind_arguments(vm, new_act, target, setter_obj, &put_val, 1, true);
                                    }

                                    publish_frame_top(vm, new_regs, target.num_regs, 1);
                                    vm.valstack_bottom = new_act.bottom;

                                    ds.act.curr_pc = ds.curr_pc;

                                    ds.needs_restart = true;
                                    return (TVal){};
                                }
                            }
                            // Any other callable (a bound function, a callable proxy, a builtin with no
                            // dispatch index) is called through the host call.
                            if (setter_obj.is_callable()) return putprop_host_setter(vm, ds, acc.accessor_fn, hobj, put_val);
                        } else {
                            // ES2026 §10.1.9.2 OrdinarySetWithOwnDescriptor
                            // step 3: if no accessor on the chain, walk the chain for a
                            // data property. find_accessor_proto also reports the first
                            // data descriptor, so its flags avoid a second walk. If it is
                            // not writable, return false:
                            // silent in sloppy, TypeError in strict.
                            if (acc.property_found && !acc.property_writable) {
                                // Sloppy [[Set]] silently drops writes to non-writable
                                // own-or-inherited data properties (§10.2.1.2 OrdinarySet);
                                // only strict mode throws. The source register
                                // retains ownership of the assigned value.
                                if (ds.act.func != null && ((CompiledFunction*)ds.act.func).is_strict()) {
                                    if (!vm_throw_error(vm, vm.heap.type_err_proto, "Cannot assign to read only property", ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                        return VM_ERROR~;
                                    }
                                    return (TVal){};
                                }
                                // The source register still owns the value after a failed write.
                                return (TVal){};
                            }
                            // A private write (hidden symbol key) must never fall
                            // through to creating a property. CHK_BRAND proved the
                            // object is a class instance, but PrivateFieldSet
                            // (ES2026 §7.3.31 PrivateSet) requires the field to already exist
                            // as an own data property or a prototype accessor; a
                            // write that finds neither means the field initializer
                            // has not run yet (`y = this.#x = 1` before `#x;`),
                            // which is a TypeError, not a silent field creation.
                            // test262 privatefieldset-typeerror-1 pins this.
                            if (key != null && ((HString*)key).is_hidden()) {
                                if (!vm_throw_error(vm, vm.heap.type_err_proto,
                                        "Cannot write private member to an object whose class did not declare it",
                                        ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                    return VM_ERROR~;
                                }
                                return (TVal){};
                            }
                            // No accessor, no non-writable data on chain: insert new property,
                            // unless the receiver cannot take it: one not extensible, or an array
                            // whose length cannot grow to cover the index (§10.4.2.1 step 3.f).
                            bool length_fixed = hobj.flags.exotic_array && !hobj.flags.array_len_writable
                                && key != null && ((HString*)key).is_arridx()
                                && ((HString*)key).array_index() >= *hobj.array_len_ptr();
                            if (hobj.flags.extensible && !length_fixed) {
                                // This path established that the key is absent
                                // from the receiver and its first holder on the
                                // chain, if any, is a writable data property, so
                                // the store adds an own property. get_prop_key
                                // returned the interned key required by
                                // put_prop_new, so avoid repeating the own lookup.
                                uint incoming_shape_id = hobj.shape_id;
                                uint recycle_epoch = ds.vm.heap.shape_recycle_epoch;
                                bool cache_absent = ds.ic_base != null
                                    && rb.is_string() && rb.get_heapptr() == key
                                    && key != null
                                    && !((HString*)key).is_arridx()
                                    && !((HString*)key).is_hidden()
                                    && hobject::plain_property_object(hobj);
                                if (fresh_name) hobj.note_computed_name((HString*)key);
                                bool inserted = hobj.put_prop_new(key, put_val, hobject::PROP_FLAGS_WEC, ds.vm.heap);
                                if (inserted && cache_absent) {
                                    uint put_pc_off = (uint)(ds.curr_pc - 1 - ds.code_base);
                                    hobject::ic_fill_absent_put(ds.ic_base + put_pc_off, hobj, key,
                                        incoming_shape_id, hobj.shape_id, recycle_epoch, ds.vm.heap);
                                }
                            } else {
                                // ES2026 §10.1.6.3, §10.4.2.1: if O cannot take the property,
                                // throw TypeError in strict code; sloppy drops the write silently.
                                if (ds.act.func != null && ((CompiledFunction*)ds.act.func).is_strict()) {
                                    if (!vm_throw_error(vm, vm.heap.type_err_proto, "Cannot add property to non-extensible object", ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                        return VM_ERROR~;
                                    }
                                }
                            }
                        }
                    }
                }
            } else if (ra.is_null() || ra.is_undefined()) {
                // TypeError: Cannot set properties of null/undefined
                HString* name_hstr = null;
                if (rb.is_string()) {
                    name_hstr = (HString*)rb.get_heapptr();
                }
                char[types::ERROR_MSG_BUF] msg_buf;
                char[types::ERROR_MSG_BUF] name_text;
                int msg_len;
                if (name_hstr != null) {
                    msg_len = (int)(io::bprintf(&msg_buf, "Cannot set properties of %s (setting '%s')",
                                              (ra.is_null() ? "null" : "undefined"),
                                              name_hstr.cesu8_zstr(name_text[..])) ?? msg_buf[:0]).len;
                } else {
                    msg_len = (int)(io::bprintf(&msg_buf, "Cannot set properties of %s",
                                              (ra.is_null() ? "null" : "undefined")) ?? msg_buf[:0]).len;
                }
                char[] msg_slice = (msg_len > 0 && msg_len < types::ERROR_MSG_BUF) ? msg_buf[:msg_len] : msg_buf[:0];
                if (!vm_throw_error(vm, vm.heap.type_err_proto, msg_slice, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                    return VM_ERROR~;
                }
            } else {
                // ES2026 §6.2.5.6 PutValue: a primitive property base is first
                // boxed with ToObject, then [[Set]] is called with the original
                // primitive as Receiver.  Using the primitive Receiver preserves
                // strict-mode failures for ordinary writes (including immutable
                // string indices), while still allowing inherited setters and
                // Proxy [[Set]] traps to observe the assignment.
                TVal error_base = *ra;
                HString* error_name = rb.is_string() ? (HString*)rb.get_heapptr() : null;
                bool boxable_primitive = ra.is_boolean() || ra.is_number() || ra.is_fastint()
                    || ra.is_bigint() || ra.is_string();  // strings include Symbols
                if (boxable_primitive) {
                    TVal primitive_base = *ra;
                    TVal put_val = *rc;
                    TVal boxed_base;
                    boxed_base.set_undefined();
                    builtins::BuiltinContext box_ctx;
                    box_ctx.callee_obj = null;
                    box_ctx.heap = vm.heap;
                    box_ctx.result = builtins::result_slot(&boxed_base);
                    if (!builtins::builtin_to_object(&box_ctx, primitive_base)
                        || !boxed_base.is_object() || boxed_base.get_heapptr() == null) {
                        return VM_ERROR~;
                    }

                    void* key = get_prop_key(vm, rb);
                    if (key == null) {
                        if (vm.throw_pending) {
                            vm.throw_pending = false;
                            if (!vm_throw_value(vm, vm.throw_value, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                return vm_uncaught_error(vm, &vm.throw_value);
                            }
                        }
                        return (TVal){};
                    }

                    error_name = (HString*)key;
                    bool set_ok;
                    if (!builtins::js_set_with_receiver(vm, vm.heap,
                        (HObject*)boxed_base.get_heapptr(), (HString*)key,
                        put_val, primitive_base, &set_ok)) {
                        return vm_proxy_rethrow(vm, ds);
                    }
                    if (set_ok) return (TVal){};
                }

                // Strict mode turns [[Set]] returning false into a TypeError.
                // This is the normal result when no inherited setter/proxy
                // handles a write whose Receiver is still primitive. Sloppy
                // code drops the write silently (ES2026 §6.2.5.6 PutValue).
                if (ds.act.func == null || !((CompiledFunction*)ds.act.func).is_strict()) {
                    return (TVal){};
                }
                HString* type_hstr = typeof_string(vm, &error_base);
                char[types::ERROR_MSG_BUF] msg_buf;
                char[types::ERROR_MSG_BUF] name_text, type_text;
                int msg_len;
                if (error_name != null) {
                    msg_len = (int)(io::bprintf(&msg_buf, "Cannot create property '%s' on %s",
                                              error_name.cesu8_zstr(name_text[..]), type_hstr.cesu8_zstr(type_text[..])) ?? msg_buf[:0]).len;
                } else {
                    msg_len = (int)(io::bprintf(&msg_buf, "Cannot create property on %s",
                                              type_hstr.cesu8_zstr(type_text[..])) ?? msg_buf[:0]).len;
                }
                char[] msg_slice = (msg_len > 0 && msg_len < types::ERROR_MSG_BUF) ? msg_buf[:msg_len] : msg_buf[:0];
                if (!vm_throw_error(vm, vm.heap.type_err_proto, msg_slice, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                    return VM_ERROR~;
                }
            }
            return (TVal){};

        case Opcode.PUTPROP_NE: {
            // A[B] = C as a fresh non-enumerable data property. Only used by
            // the compiler for the `.raw` property of tagged template
            // objects, on a plain array just created, so no exotic
            // receiver (Proxy/TypedArray) is ever passed here.
            if (ra.is_object()) {
                HObject* hobj = (HObject*)ra.get_heapptr();
                void* key = get_prop_key(vm, rb);
                if (key != null) {
                    hobj.put_prop(key, *rc, hobject::PROP_FLAGS_NWC, ds.vm.heap);
                }
            }
            return (TVal){};
        }

        case Opcode.PUTPROP_SUPER: {
            // `super.x = v` is [[Set]] on the super base with `this` as receiver.
            if (!ra.is_object()) {
                if (!vm_throw_error(vm, vm.heap.type_err_proto, "Cannot set property on non-object super base", ds.act, &ds.curr_pc, &ds.needs_restart)) {
                    return VM_ERROR~;
                }
                return (TVal){};
            }
            void* skey = get_prop_key(vm, rb);
            if (skey == null) {
                if (vm.throw_pending) {
                    vm.throw_pending = false;
                    if (!vm_throw_value(vm, vm.throw_value, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                        return vm_uncaught_error(vm, &vm.throw_value);
                    }
                }
                return (TVal){};
            }
            HObject* super_base = (HObject*)ra.get_heapptr();
            bool sres;
            if (!builtins::js_set_with_receiver(vm, vm.heap, super_base, (HString*)skey, *rc, ds.act.this_binding, &sres)) {
                return vm_proxy_rethrow(vm, ds);
            }
            if (!sres) {
                // Sloppy [[Set]] silently drops failed writes (§10.2.1.2);
                // only strict mode throws.
                if (ds.act.func != null && ((CompiledFunction*)ds.act.func).is_strict()) {
                    if (!vm_throw_error(vm, vm.heap.type_err_proto, "Cannot assign to read only property", ds.act, &ds.curr_pc, &ds.needs_restart)) {
                        return VM_ERROR~;
                    }
                }
            }
            return (TVal){};
        }

        case Opcode.GETPROP_SUPER: {
            // A `super[key]` or `super.prop` read starts its lookup at the super base (ra).
            // but accessor getters are invoked with this = current this_binding.
            // Format: A=result, B=super_base, C=key.
            if (!rb.is_object()) {
                if (!vm_throw_error(vm, vm.heap.type_err_proto, "Cannot read properties of non-object super base", ds.act, &ds.curr_pc, &ds.needs_restart)) {
                    return VM_ERROR~;
                }
                return (TVal){};
            }
            void* gkey = get_prop_key(vm, rc);
            if (gkey == null) {
                if (vm.throw_pending) {
                    vm.throw_pending = false;
                    if (!vm_throw_value(vm, vm.throw_value, ds.act, &ds.curr_pc, &ds.needs_restart)) {
                        return vm_uncaught_error(vm, &vm.throw_value);
                    }
                    return (TVal){};
                }
                vm.heap.set_reg_undefined(ra);
                return (TVal){};
            }
            HObject* super_base = (HObject*)rb.get_heapptr();

            // A proxy anywhere on the super base's prototype chain needs the
            // full [[Get]], which hands this_binding to the get trap as the
            // receiver. get_prop_or_accessor_proto is an ordinary lookup and
            // would call the trap with the holder instead, so `super.prop`
            // would report the wrong receiver. This mirrors what PUTPROP_SUPER
            // already does with js_set_with_receiver.
            bool proxy_on_chain = false;
            for (HObject* pc = super_base; pc != null; pc = pc.prototype) {
                if (pc.is_proxy()) { proxy_on_chain = true; break; }
            }
            if (proxy_on_chain) {
                TVal gout;
                if (!builtins::js_get_with_receiver(vm, vm.heap, super_base, (HString*)gkey,
                                                    ds.act.this_binding, &gout)) {
                    return vm_proxy_rethrow(vm, ds);
                }
                vm.heap.tval_copy_ref(ra, &gout);
                track_heap_store(ds.act, ra, (uint)insn.a);
                return (TVal){};
            }

            hobject::PropLookupResult gres = super_base.get_prop_or_accessor_proto(gkey, true, ds.vm.heap);
            if (ds.ic_base != null && gres.owner != null
                && hobject::plain_property_object(super_base)) {
                ic_fill_read(vm, ds.ic_base + (uint)(ds.curr_pc - 1 - ds.code_base),
                             super_base, gkey, gres.owner);
            }
            if (gres.kind == hobject::PropLookupKind.PROP_ACCESSOR) {
                // Use this_binding as receiver for the getter call.
                TVal this_val = ds.act.this_binding;
                if (invoke_getter(vm, &gres.acc, &this_val, (uint)insn.a,
                                  ds.act, &ds.curr_pc, &ds.needs_restart, ds.regs_base)) {
                    ds.regs_base = ds.act.bottom;
                }
                if (vm.has_error) return VM_ERROR~;
            } else if (gres.kind == hobject::PropLookupKind.PROP_DATA) {
                vm.heap.tval_copy_ref(ra, &gres.data_val);
                track_heap_store(ds.act, ra, (uint)insn.a);
            } else {
                vm.heap.set_reg_undefined(ra);
            }
            return (TVal){};
        }

        case Opcode.DELPROP: {
            // ES2026 §13.5.1: delete operator
            // A = delete B[C], where B = object, C = property key
            // Returns boolean: true if deleted or not found,
            // false if the property exists and is non-configurable.

            // ES2026 §13.5.1.2, ToObject(base), throws a TypeError
            // for null/undefined. This must run BEFORE the value check,
            // because the runtime semantics require ToObject on the base.
            if (rb.is_null() || rb.is_undefined()) {
                if (!vm_throw_error(vm, vm.heap.type_err_proto, "Cannot delete property of null or undefined", ds.act, &ds.curr_pc, &ds.needs_restart)) {
                    return VM_ERROR~;
                }
                return (TVal){};
            }

            vm.heap.set_reg_boolean(ra, true);

            if (rb.is_object()) {
                HObject* hobj = (HObject*)rb.get_heapptr();

                // Proxy exotic: route through [[Delete]].
                if (hobj.is_proxy()) {
                    void* pkey = get_prop_key(vm, rc);
                    if (pkey == null) { return (TVal){}; }
                    bool deleted;
                    if (!builtins::proxy_mop_delete(vm, vm.heap, hobj, (HString*)pkey, &deleted)) {
                        return vm_proxy_rethrow(vm, ds);
                    }
                    vm.heap.set_reg_boolean(ra, deleted);
                    if (!deleted) {
                        // ES2026 §13.5.1.2: a failed [[Delete]] on a
                        // proxy throws in strict, returns false in sloppy.
                        bool is_strict_del = ds.act.func != null
                            && ((CompiledFunction*)ds.act.func).is_strict();
                        if (is_strict_del) {
                            if (!vm_throw_error(vm, vm.heap.type_err_proto, "'deleteProperty' on proxy: trap returned falsish", ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                return VM_ERROR~;
                            }
                        }
                    }
                    return (TVal){};
                }

                // TypedArray (§10.4.5.4 [[Delete]]): a CanonicalNumericIndexString
                // (or numeric) key that is a valid integer index is
                // non-configurable, so delete returns false without deleting.
                // Any other numeric-ish key (out-of-range, negative, "-0",
                // non-canonical) has nothing to delete, so it returns true.
                if (builtins::is_typed_array_class(hobj.get_class())) {
                    bool is_numeric_key = false;
                    bool is_valid_int_idx = false;
                    long idx_long = 0;
                    if (rc.is_fastint() || rc.is_number()) {
                        is_numeric_key = true;
                        idx_long = rc.is_fastint() ? rc.get_fastint() : (long)rc.get_number();
                        is_valid_int_idx = rc.is_fastint() || rc.get_number() == (double)idx_long;
                    } else if (rc.is_string()) {
                        HString* key_hstr = (HString*)rc.get_heapptr();
                        if (key_hstr.is_arridx()) {
                            is_numeric_key = true;
                            is_valid_int_idx = true;
                            idx_long = (long)key_hstr.array_index();
                        } else {
                            double cni_d;
                            if (builtins::is_canonical_numeric_index(vm.heap, key_hstr, &cni_d)) {
                                // Canonical but not a plain array-index string
                                // ("-0", "1.5", "NaN") is never a valid
                                // integer index, so nothing to delete.
                                is_numeric_key = true;
                                is_valid_int_idx = false;
                            }
                        }
                    }
                    if (is_numeric_key) {
                        bool in_range = false;
                        if (is_valid_int_idx) {
                            HObject* buf = (*hobj.extra_ptr()).view.buffer;
                            uint shift = builtins::ta_elem_shift(hobj.get_class());
                            uint elem_count = (buf != null && (*buf.extra_ptr()).ab.resizable)
                                ? builtins::ta_element_count(hobj)
                                : (*hobj.extra_ptr()).view.byte_length >> shift;
                            in_range = idx_long >= 0 && buf != null && (*buf.extra_ptr()).ab.data != null
                                && (ulong)idx_long < (ulong)elem_count;
                        }
                        vm.heap.set_reg_boolean(ra, !in_range);
                        if (in_range) {
                            // ES2026 §13.5.1.2: a failed delete of a valid
                            // TypedArray integer index throws in strict, returns
                            // false in sloppy.
                            bool is_strict_ta = ds.act.func != null
                                && ((CompiledFunction*)ds.act.func).is_strict();
                            if (is_strict_ta) {
                                if (!vm_throw_error(vm, vm.heap.type_err_proto, "Cannot delete property of TypedArray index", ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                    return VM_ERROR~;
                                }
                            }
                        }
                        return (TVal){};
                    }
                }

                void* key = get_prop_key(vm, rc);
                if (key != null && hobj.get_class() == hobject::ObjClass.ARGUMENTS) {
                    // Sloppy mapped arguments (ES2026 §10.4.4.7): a
                    // delete on a mapped index must sever the parameter alias
                    // AND clear the dense slot to undefined, so a subsequent
                    // arguments[i] read no longer returns the parameter value.
                    // Coerce the fastint key the same way the write path does
                    // (get_prop_key interns 0 to "0"), so numeric and string
                    // keys sever identically.
                    HString* dkey = (HString*)key;
                    if (dkey.is_arridx()) {
                        if (mapped_args_delete(vm, hobj, dkey.array_index())) {
                            vm.heap.set_reg_boolean(ra, true);
                            return (TVal){};
                        }
                    }
                    // non-mapped index (out of range, parameter unmapped, or
                    // already non-configurable) falls through to ordinary delete
                }
                if (key != null) {
                    // Module Namespace Exotic [[Delete]] (§10.4.6.10): an
                    // existing own key (export or Symbol.toStringTag) is
                    // non-configurable → false, which throws; an absent key → true.
                    if (hobj.flags.exotic_module_ns) {
                        if (!deferred_ns_force(vm, ds, hobj, (HString*)key)) {
                            return vm_proxy_rethrow(vm, ds);
                        }
                        if (hobj.find_prop_idx(key, ds.vm.heap) >= 0) {
                            vm.heap.set_reg_boolean(ra, false);
                            // ES2026 §10.4.6.10: failed [[Delete]] on a module
                            // namespace throws in strict, returns false in sloppy.
                            bool is_strict_ns = ds.act.func != null
                                && ((CompiledFunction*)ds.act.func).is_strict();
                            if (is_strict_ns) {
                                if (!vm_throw_error(vm, vm.heap.type_err_proto, "Cannot delete property of module namespace object", ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                    return VM_ERROR~;
                                }
                            }
                        } else {
                            vm.heap.set_reg_boolean(ra, true);
                        }
                        return (TVal){};
                    }
                    if (!hobj.es_delete_prop(key, ds.vm.heap)) {
                        vm.heap.set_reg_boolean(ra, false);
                        // ES2026 §13.5.1.2: failed delete throws in strict,
                        // returns false in sloppy.
                        bool is_strict_nc = ds.act.func != null
                            && ((CompiledFunction*)ds.act.func).is_strict();
                        if (is_strict_nc) {
                            if (!vm_throw_error(vm, vm.heap.type_err_proto, "Delete failed: property is non-configurable", ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                return VM_ERROR~;
                            }
                        }
                        return (TVal){};
                    } else {
                        vm.heap.set_reg_boolean(ra, true);
                    }
                }
            } else if (rb.is_lightfunc()) {
                // Handle deletion of virtual properties (name, length, prototype).
                // These are configurable:true per ES2026 §20.2.4.1, so delete returns true.
                // Mark as deleted so subsequent GETPROP/hasOwn check the bitset.
                uint fn_idx = (uint)(usz)rb.get_heapptr();
                HString* key = get_prop_key(vm, rc);
                if (key != null) {
                    int bit = heap::lf_key_to_prop_bit(key);
                    if (bit >= 0) {
                        heap::lf_mark_deleted(&vm.heap.lf_deleted_props[0], fn_idx, (uint)bit);
                    }
                    // Once promoted, the builtin's own properties live on the
                    // promoted object, and the virtual-property bitset says
                    // nothing about them. The read path consults that object
                    // first, so a delete that skipped it would leave the
                    // property visible.
                    HObject* pf = builtins::promoted_lightfunc_obj(vm.heap, *rb);
                    if (pf != null) { pf.delete_prop((void*)key, ds.vm.heap); }
                }
            } else if (rb.is_string()) {
                // String exotic (§10.4.3): ToObject() yields a String object
                // whose char indices in [0, length) and whose "length" are
                // non-configurable own properties, so [[Delete]] returns false.
                // Strict-only engine: that throws (§13.5.1.2 step 5.b). Any
                // other key is absent from the fresh wrapper, so it deletes.
                HString* base_str = (HString*)rb.get_heapptr();
                HString* key = get_prop_key(vm, rc);
                if (key != null && base_str != null) {
                    bool non_configurable = key.is_arridx()
                        ? key.array_index() < base_str.unit_len()
                        : key.equals("length");
                    if (non_configurable) {
                        vm.heap.set_reg_boolean(ra, false);
                        // ES2026 §13.5.1.2: failed delete throws in strict,
                        // returns false in sloppy.
                        bool is_strict_str = ds.act.func != null
                            && ((CompiledFunction*)ds.act.func).is_strict();
                        if (is_strict_str) {
                            if (!vm_throw_error(vm, vm.heap.type_err_proto, "Cannot delete property", ds.act, &ds.curr_pc, &ds.needs_restart)) {
                                return VM_ERROR~;
                            }
                        }
                        return (TVal){};
                    }
                }
            }
            // For other primitives (number, boolean), the spec's ToObject()
            // would box them, but the base here is already a primitive TVal,
            // so property deletion on it returns true (the property simply
            // doesn't exist on the boxed wrapper).
            return (TVal){};
        }

        default:
            return (TVal){};
    }
}
