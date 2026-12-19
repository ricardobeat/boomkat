// Exercise one-work-unit incremental transitions and string ownership.
module gc_incremental;

import boomkat::heap;
import boomkat::hobject;
import boomkat::types;
import boomkat::hstring;
import std::io;
import boomkat::compiler;
import boomkat::lexer;
import boomkat::vm;
import boomkat::bytecode;
import boomkat::env;
import boomkat::builtins;

struct AllocCounter { long live; }

struct RejectionProbe { HObject* next; uint calls; }

struct MicrotaskProbe { Heap* heap; HObject* result; bool survived; }

fn void execute_async_stage(Vm* machine, Heap* h, char[] source) {
    Lexer lex = lexer::lexer_init(source, h, "async-frame-stage.js");
    defer lex.free_arena();
    CompiledFunction* function = compiler::compile(&lex, h)!!;
    machine.execute(function)!!;
}

fn void test_async_retained_stack() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    Vm* machine = vm::vm_create(h)!!;
    defer vm::vm_destroy(machine);
    execute_async_stage(machine, h,
        "var ra, rb, rc; var a = new Promise(r => ra = r);"
        "var b = new Promise(r => rb = r); var c = new Promise(r => rc = r);"
        "function deep(n, s) { var text = s + n; return n ? deep(n - 1, text) + n : text; }"
        "async function worker() { var owned = 'alive'.repeat(400); await a;"
        "deep(70, owned); await b; if (owned !== 'alive'.repeat(400)) throw new Error('lost owner');"
        "await c; return owned; } var result = worker();");
    GeneratorState* gs = h.generator_states;
    assert(gs != null && gs.persistent_async);
    ObjectRoot job_root;
    h.push_object_root(&job_root, (HObject*)gs.async_job);
    defer h.pop_object_root(&job_root);
    uint initial_capacity = gs.async_regs_capacity;
    TVal* outer_stack = machine.valstack;
    h.gc_begin_cycle(true);
    finish_cycle(h);
    execute_async_stage(machine, h, "ra(0);");
    assert(machine.valstack == outer_stack && machine.async_stack_state == null);
    assert(gs.async_regs_capacity > initial_capacity);
    TVal* retained = gs.saved_regs;
    h.gc_begin_cycle(true);
    finish_cycle(h);
    execute_async_stage(machine, h, "rb(0);");
    assert(gs.saved_regs == retained && machine.valstack == outer_stack);
    execute_async_stage(machine, h, "rc(0);");
    assert(gs.state == GEN_COMPLETED);
    assert(machine.async_stack_state == null && machine.valstack == outer_stack);
    h.gc_begin_cycle(true);
    finish_cycle(h);
    check_string_owners(h);
    io::printfn("async-frame: retained registers, independent stack growth and collection passed");
}

fn void test_json_plan_shape_collection() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    HString* key = h.str_intern("json-plan-retained-key");
    HObject* first = h.alloc_object(ObjClass.OBJECT)!!;
    HObject* second = h.alloc_object(ObjClass.OBJECT)!!;
    assert(first.put_prop(key, types::make_undefined(), hobject::PROP_FLAGS_WEC, h));
    assert(second.put_prop(key, types::make_undefined(), hobject::PROP_FLAGS_WEC, h));
    uint shape = first.shape_id;
    JsonShapePlan* plan = builtins::json_shape_plan(h, first);
    assert(plan != null && plan.count == 1 && plan.refs == 1);
    plan.refs++;
    h.shape_sweep_at = 0;
    h.gc_begin_cycle(true);
    finish_cycle(h);
    assert(!h.shape_slot_live(shape) && plan.refs == 1);
    assert(plan.entries[0].key.borrow().equals("json-plan-retained-key"));
    char[] quoted = "\"json-plan-retained-key\":";
    assert(plan.entries[0].quoted_length == quoted.len);
    assert(mem::equals(plan.quoted_keys, quoted.ptr, quoted.len));
    hobject::json_shape_plan_release(plan, h);
}

fn void test_var_ic_rearm_recycled_record() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    HString* key = h.str_intern("captured");
    HObject* bindings = h.alloc_object(ObjClass.OBJECT)!!;
    assert(bindings.put_prop(key, types::make_undefined(), hobject::PROP_FLAGS_WEC, h));
    EnvRecord owner = { .bindings = bindings };
    EnvRecord first = { .parent = &owner, .bindings = h.alloc_object(ObjClass.OBJECT)!! };
    EnvRecord second = { .parent = &owner, .bindings = h.alloc_object(ObjClass.OBJECT)!! };
    VarICEntry vic;
    hobject::var_ic_fill(&vic, &owner, bindings, bindings.shape_id, 0, &first, false, h);
    vm::var_ic_note_rearm(&vic, &first, &owner, h);
    assert(vm::var_ic_rearm(&vic, &second, h));

    // The old head can be swept after the cache moves to the second chain.
    // Reusing its address for a shadowing scope must require a shape check.
    first.bindings = h.alloc_object(ObjClass.OBJECT)!!;
    assert(first.bindings.put_prop(key, types::make_undefined(), hobject::PROP_FLAGS_WEC, h));
    assert(!vm::var_ic_rearm(&vic, &first, h));
}

fn TVal microtask_probe_handler(void* vm_ptr, TVal handler, TVal* arg) {
    MicrotaskProbe* probe = (MicrotaskProbe*)vm_ptr;
    probe.result = probe.heap.alloc_object(ObjClass.OBJECT)!!;
    TVal result;
    result.set_object(probe.result);
    return result;
}

fn void microtask_probe_after(void* heap_ptr, void* vm_ptr, TVal result, TVal downstream) {
    Heap* h = (Heap*)heap_ptr;
    MicrotaskProbe* probe = (MicrotaskProbe*)vm_ptr;
    h.gc_begin_cycle(true);
    finish_cycle(h);
    probe.survived = result.get_heapptr() == (void*)probe.result &&
                     probe.result.flags.obj_class == ObjClass.OBJECT;
}

fn void test_microtask_result_root() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    MicrotaskProbe probe = { .heap = h };
    h.call_handler_fn = &microtask_probe_handler;
    h.microtask_after_fn = &microtask_probe_after;
    HObject* downstream = h.alloc_object(ObjClass.OBJECT)!!;
    TVal undefined_value; undefined_value.set_undefined();
    TVal downstream_value; downstream_value.set_object(downstream);
    h.enqueue_microtask(undefined_value, undefined_value, downstream_value);
    h.drain_microtasks(&probe);
    assert(probe.survived);
}

fn void reentrant_rejection_tracker(void* heap_ptr, void* vm_ptr, TVal promise,
                                    TVal reason, void* udata) {
    Heap* h = (Heap*)heap_ptr;
    RejectionProbe* probe = (RejectionProbe*)udata;
    probe.calls++;
    if (probe.calls == 1) {
        h.track_rejection(probe.next);
        h.gc_begin_cycle(true);
        finish_cycle(h);
        assert(h.unhandled_count == 2);
    }
}

fn void test_reentrant_rejection_report() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    HObject* first = h.alloc_object(ObjClass.PROMISE)!!;
    HObject* second = h.alloc_object(ObjClass.PROMISE)!!;
    (*first.extra_ptr()).promise.state = hobject::PROMISE_REJECTED;
    (*second.extra_ptr()).promise.state = hobject::PROMISE_REJECTED;
    ObjectRoot second_root;
    h.push_object_root(&second_root, second);
    RejectionProbe probe = { .next = second, .calls = 0 };
    h.set_rejection_tracker(&reentrant_rejection_tracker, &probe);
    h.track_rejection(first);
    h.drain_microtasks(null);
    assert(probe.calls == 1 && h.unhandled_count == 1);
    h.drain_microtasks(null);
    assert(probe.calls == 2 && h.unhandled_count == 0);
    h.pop_object_root(&second_root);
}

fn void* tracked_alloc(void* data, usz size) {
    void* ptr = heap::default_alloc(null, size);
    if (ptr != null) ((AllocCounter*)data).live++;
    return ptr;
}

fn void* tracked_realloc(void* data, void* ptr, usz size) {
    void* replacement = heap::default_realloc(null, ptr, size);
    if (ptr == null && replacement != null) ((AllocCounter*)data).live++;
    if (ptr != null && size == 0) ((AllocCounter*)data).live--;
    return replacement;
}

fn void tracked_free(void* data, void* ptr) {
    if (ptr == null) return;
    ((AllocCounter*)data).live--;
    heap::default_free(null, ptr);
}

fn void finish_cycle(Heap* h) {
    uint steps = 0;
    while (h.gc_phase != heap::GcPhase.IDLE && steps++ < 1000000) h.gc_step(1, true);
    assert(h.gc_phase == heap::GcPhase.IDLE);
}

fn void test_root_insert() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    HObject* value = h.alloc_object(ObjClass.OBJECT)!!;
    h.gc_begin_cycle(true);
    uint steps = 0;
    while (h.gc_root_stage <= 1 && steps++ < 1000) h.gc_step(1, true);
    assert(h.gc_phase == heap::GcPhase.MARK);
    ObjectRoot root;
    h.push_object_root(&root, value);
    finish_cycle(h);
    assert(h.live_obj_count == 1);
    h.pop_object_root(&root);
    h.gc_begin_cycle(true);
    finish_cycle(h);
    assert(h.live_obj_count == 0);
}

// Promotion must cover a store made while the owner is still young and the
// child sits ahead of this sweep's allocation cursor.
fn void test_nursery_promotion_store() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    HObject* owner = h.alloc_object(ObjClass.OBJECT)!!;
    ObjectRoot root;
    h.push_object_root(&root, owner);
    defer h.pop_object_root(&root);
    h.gc_begin_cycle(true, GcKind.MINOR);
    while (h.gc_phase == GcPhase.MARK) h.gc_step(1, true);
    HObject* child = h.alloc_object(ObjClass.OBJECT)!!;
    h.set_prototype(owner, child);
    finish_cycle(h);
    assert(owner.gc.old && owner.gc.remembered && !child.gc.old);
    h.gc_begin_cycle(true, GcKind.MINOR);
    finish_cycle(h);
    assert(child.gc.old && owner.prototype == child);
    h.gc_begin_cycle(true, GcKind.MINOR);
    finish_cycle(h);
    h.gc_begin_cycle(true, GcKind.MINOR);
    finish_cycle(h);
    assert(h.marked_obj_count == 0 && h.live_obj_count == 2);
    HObject* replacement = h.alloc_object(ObjClass.OBJECT)!!;
    h.set_prototype(owner, replacement);
    h.gc_begin_cycle(true, GcKind.MINOR);
    finish_cycle(h);
    assert(replacement.gc.old && h.live_obj_count == 3);
    h.gc_begin_cycle(true, GcKind.MAJOR);
    while (h.gc_phase == GcPhase.MARK) h.gc_step(1, true);
    HObject* late = h.alloc_object(ObjClass.OBJECT)!!;
    h.set_prototype(owner, late);
    finish_cycle(h);
    assert(owner.gc.remembered && !late.gc.old);
    h.gc_begin_cycle(true, GcKind.MINOR);
    finish_cycle(h);
    assert(late.gc.old && owner.prototype == late);
}

fn void test_nursery_retired_generators() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    GeneratorState* first = h.alloc_generator_state();
    GeneratorState* second = h.alloc_generator_state();
    assert(first != null && second != null);
    h.retire_generator_state(first);
    h.retire_generator_state(second);
    h.gc_begin_cycle(true, GcKind.MINOR);
    finish_cycle(h);
    assert(h.generator_states == null && h.gc_gen_retired == null);
}

fn void mark_host_payload(void* payload, Heap* h, void* udata) {
    h.mark_hobject(*(HObject**)payload);
}

fn void test_nursery_host_payload() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    long id = h.register_host_class(null, (void*)&mark_host_payload, null, null, null);
    assert(id >= 0);
    HObject* child = null;
    HObject* host = h.alloc_object(ObjClass.HOST)!!;
    (*host.extra_ptr()).host.class_id = (uint)id;
    (*host.extra_ptr()).host.payload = &child;
    ObjectRoot root;
    h.push_object_root(&root, host);
    h.gc_begin_cycle(true, GcKind.MAJOR);
    finish_cycle(h);
    for (uint cycle = 0; cycle < 3; cycle++) {
        child = h.alloc_object(ObjClass.OBJECT)!!;
        h.gc_begin_cycle(true, GcKind.MINOR);
        finish_cycle(h);
        assert(child.gc.old && host.gc.remembered);
    }
    h.pop_object_root(&root);
    h.gc_begin_cycle(true, GcKind.MAJOR);
    finish_cycle(h);
    assert(h.live_obj_count == 0);
}

fn void test_nursery_environment_retention() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    EnvRecord* scope = env::env_create_declarative(h, null)!!;
    HObject* owner = h.alloc_object(ObjClass.ARRAY)!!;
    TVal value; value.set_envref(scope);
    assert(owner.set_array_idx(0, value, h));
    ObjectRoot root;
    h.push_object_root(&root, owner);
    for (uint cycle = 0; cycle < 4; cycle++) {
        h.gc_begin_cycle(true, GcKind.MINOR);
        finish_cycle(h);
        assert(scope.flags.allocated && scope.bindings.gc.old);
    }
    h.pop_object_root(&root);
    h.gc_begin_cycle(true, GcKind.MAJOR);
    finish_cycle(h);
    assert(h.env_live_cells == 0 && h.live_obj_count == 0);
}

fn void test_blocking_native_pins() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    h.native_frame_depth = 1;
    HObject* local = h.alloc_object(ObjClass.OBJECT)!!;
    h.mark_and_sweep(true, true);
    assert(h.gc_phase == GcPhase.IDLE && h.live_obj_count == 1 && !local.gc.old);
    h.leave_native_frame();
    h.gc_begin_cycle(true);
    finish_cycle(h);
    assert(h.live_obj_count == 0);
}

fn bool is_gray(Heap* h, HObject* obj) {
    if (h.gc_scan_object == obj) return true;
    foreach (gray : h.gc_gray.items[:h.gc_gray.len]) if (gray == obj) return true;
    return false;
}

fn void test_black_owner_insert() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    HObject* owner = h.alloc_object(ObjClass.OBJECT)!!;
    HObject* child = h.alloc_object(ObjClass.OBJECT)!!;
    // Larger than a whole-object scan, so the cycle is still marking it in
    // slices after the owner has been scanned.
    HObject* filler = h.alloc_object(ObjClass.ARRAY)!!;
    for (uint i = 0; i < heap::GC_SCAN_WHOLE_MAX * 4; i++) {
        TVal v; v.set_fastint((long)i);
        assert(filler.set_array_idx(i, v, h));
    }
    ObjectRoot filler_root;
    ObjectRoot owner_root;
    h.push_object_root(&filler_root, filler);
    h.push_object_root(&owner_root, owner);
    h.gc_begin_cycle(true);
    // Step until the owner is black: marked, and off the gray stack.
    bool owner_black = false;
    uint steps = 0;
    while (!owner_black && steps++ < 1000) {
        h.gc_step(1, true);
        owner_black = h.gc_is_marked((HeapHeader*)owner) && !is_gray(h, owner);
    }
    assert(owner_black && h.gc_phase == heap::GcPhase.MARK);
    h.set_prototype(owner, child);
    finish_cycle(h);
    assert(owner.prototype == child && h.live_obj_count == 3);
    h.pop_object_root(&owner_root);
    h.pop_object_root(&filler_root);
}

fn void test_partial_object_teardown() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    HObject* dead = h.alloc_object(ObjClass.ARRAY)!!;
    for (uint i = 0; i < 512; i++) {
        TVal v; v.set_fastint((long)i);
        assert(dead.set_array_idx(i, v, h));
    }
    h.gc_begin_cycle(true);
    uint steps = 0;
    while (h.gc_phase != heap::GcPhase.SWEEP && steps++ < 1000) h.gc_step(1, true);
    assert(h.gc_phase == heap::GcPhase.SWEEP);
    while (h.gc_free_object != dead && steps++ < 1000) h.gc_step(1, true);
    assert(h.gc_free_object == dead);
    h.gc_step(1, true);
    assert(h.gc_free_object == dead && h.gc_free_index > 0 && h.gc_free_index < 512);
    finish_cycle(h);
    assert(h.live_obj_count == 0);
}

fn void test_slot_shift_behind_cursor() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    HObject* owner = h.alloc_object(ObjClass.OBJECT)!!;
    HObject* first = h.alloc_object(ObjClass.OBJECT)!!;
    HObject* moved = h.alloc_object(ObjClass.OBJECT)!!;
    HObject* last = h.alloc_object(ObjClass.OBJECT)!!;
    HString* key0 = h.str_intern("shift0");
    HString* key1 = h.str_intern("shift1");
    HString* key2 = h.str_intern("shift2");
    TVal value;
    value.set_object(first);
    assert(owner.put_prop(key0, value, hobject::PROP_FLAGS_WEC, h));
    value.set_object(moved);
    assert(owner.put_prop(key1, value, hobject::PROP_FLAGS_WEC, h));
    value.set_object(last);
    assert(owner.put_prop(key2, value, hobject::PROP_FLAGS_WEC, h));
    // Enough slots that the owner takes the staged scan, not a whole-object pass.
    for (uint i = 0; i < heap::GC_SCAN_WHOLE_MAX; i++) {
        @pool() {
            value.set_fastint((long)i);
            assert(owner.put_prop(h.str_intern(string::tformat("pad%d", i)), value, hobject::PROP_FLAGS_WEC, h));
        };
    }
    ObjectRoot root;
    h.push_object_root(&root, owner);
    h.gc_begin_cycle(true);
    uint steps = 0;
    while (!(h.gc_scan_object == owner && h.gc_scan_stage == 1 && h.gc_scan_index == 1)
        && steps++ < 1000) h.gc_step(1, true);
    assert(h.gc_phase == heap::GcPhase.MARK && steps < 1000);
    assert(owner.delete_prop(key0, h));
    finish_cycle(h);
    assert(owner.prop_count == heap::GC_SCAN_WHOLE_MAX + 2);
    assert(owner.prop_values()[0].get().get_heapptr() == (void*)moved);
    assert(moved.flags.obj_class == ObjClass.OBJECT);
    h.pop_object_root(&root);
}

fn void test_generator_scan_and_release() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    HObject* gen = h.alloc_object(ObjClass.GENERATOR)!!;
    GeneratorState* gs = h.alloc_generator_state();
    assert(gs != null);
    gs.num_regs = 128;
    gs.saved_regs = (TVal*)h.alloc_func(h.heap_udata, (usz)gs.num_regs * TVal::size);
    assert(gs.saved_regs != null);
    for (uint i = 0; i < gs.num_regs; i++) gs.saved_regs[i].set_undefined();
    HObject* held = h.alloc_object(ObjClass.OBJECT)!!;
    gs.saved_regs[127].set_object(held);
    (*gen.extra_ptr()).gen.generator_data = (void*)gs;
    heap::gs_acquire(gs);
    ObjectRoot root;
    h.push_object_root(&root, gen);
    h.gc_begin_cycle(true);
    uint steps = 0;
    while (!(h.gc_scan_generator == gs && h.gc_generator_cursor.index > 0)
        && steps++ < 2000) h.gc_step(1, true);
    assert(h.gc_phase == heap::GcPhase.MARK && steps < 2000);
    finish_cycle(h);
    assert(held.flags.obj_class == ObjClass.OBJECT);
    h.pop_object_root(&root);
    h.gc_begin_cycle(true);
    finish_cycle(h);
    assert(h.generator_states == null);
}

fn void test_host_scope_after_cursor() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    HObject* child = h.alloc_object(ObjClass.OBJECT)!!;
    long depth = h.host_scope_push(1);
    assert(depth >= 0);
    HObject* filler = h.alloc_object(ObjClass.ARRAY)!!;
    HObject* tail = h.alloc_object(ObjClass.ARRAY)!!;
    for (uint i = 0; i < 128; i++) {
        TVal v; v.set_fastint((long)i);
        assert(filler.set_array_idx(i, v, h));
        assert(tail.set_array_idx(i, v, h));
    }
    ObjectRoot filler_root;
    h.push_object_root(&filler_root, filler);
    ObjectRoot tail_root;
    h.push_object_root(&tail_root, tail);
    h.gc_begin_cycle(true);
    uint steps = 0;
    while (steps++ < 2000 && h.gc_root_stage <= 17) {
        h.gc_step(1, true);
    }
    assert(h.gc_root_stage > 17 && h.gc_phase == heap::GcPhase.MARK);
    TVal value; value.set_object(child);
    assert(h.host_scope_set((uint)depth, 0, value));
    finish_cycle(h);
    TVal read; read.set_undefined();
    assert(h.host_scope_get((uint)depth, 0, &read));
    assert(read.get_heapptr() == (void*)child && child.flags.obj_class == ObjClass.OBJECT);
    h.host_scope_pop();
    h.pop_object_root(&tail_root);
    h.pop_object_root(&filler_root);
    h.gc_begin_cycle(true);
    finish_cycle(h);
    assert(h.live_obj_count == 0);
}

fn void test_vm_call_churn_progress() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    Vm* machine = vm::vm_create(h)!!;
    defer vm::vm_destroy(machine);
    char[] source = "function f(n) { if (n === 0) return 1; "
        "try { return f(n - 1); } finally {} } "
        "for (var i = 0; i < 1000; i++) f(3);";
    Lexer lex = lexer::lexer_init(source, h, "gc-call-churn.js");
    defer lex.free_arena();
    CompiledFunction* function = compiler::compile(&lex, h)!!;
    h.gc_begin_cycle(true);
    machine.execute(function)!!;
    assert(h.gc_phase != heap::GcPhase.MARK || h.marked_obj_count > 0);
    finish_cycle(h);
    assert(h.gc_phase == heap::GcPhase.IDLE);
}

fn void test_allocation_only_loop_progress() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    Vm* machine = vm::vm_create(h)!!;
    defer vm::vm_destroy(machine);
    char[] source = "var sink; for (var i = 0; i < 120000; i++) "
        "sink = { value: i };";
    Lexer lex = lexer::lexer_init(source, h, "gc-allocation-loop.js");
    defer lex.free_arena();
    CompiledFunction* function = compiler::compile(&lex, h)!!;
    // The loop has no calls, so only allocation pacing and backward branches
    // can advance the collector while old sink values become unreachable.
    for (uint epoch = 0; epoch < 6; epoch++) {
        machine.execute(function)!!;
        assert(h.live_obj_count < 250000);
    }
}

fn void test_phase_teardown() {
    for (uint mode = 0; mode < 3; mode++) {
        AllocCounter counter;
        Heap* h = heap::create(&tracked_alloc, &tracked_realloc, &tracked_free, &counter, null)!!;
        HObject* dead = h.alloc_object(ObjClass.ARRAY)!!;
        for (uint i = 0; i < 256; i++) {
            TVal v; v.set_fastint((long)i);
            assert(dead.set_array_idx(i, v, h));
        }
        h.gc_begin_cycle(true);
        if (mode == 0) {
            h.gc_step(1, true);
            assert(h.gc_phase == heap::GcPhase.MARK);
        } else {
            uint steps = 0;
            while (h.gc_free_object != dead && steps++ < 2000) h.gc_step(1, true);
            assert(h.gc_free_object == dead);
            h.gc_step(1, true);
            assert(h.gc_free_index > 0 && h.gc_free_index < 256);
        }
        if (mode == 2) {
            h.destroy();
        } else {
            h.reset();
            assert(h.gc_phase == heap::GcPhase.IDLE);
            HObject* survivor = h.alloc_object(ObjClass.OBJECT)!!;
            ObjectRoot root;
            h.push_object_root(&root, survivor);
            h.gc_begin_cycle(true);
            finish_cycle(h);
            assert(h.live_obj_count == 1);
            h.pop_object_root(&root);
            h.destroy();
        }
        assert(counter.live == 0);
    }
}

fn void test_reset_host_roots() {
    AllocCounter counter;
    Heap* h = heap::create(&tracked_alloc, &tracked_realloc, &tracked_free, &counter, null)!!;
    ulong limit = h.mem_limit;
    for (uint cycle = 0; cycle < 3; cycle++) {
        HObject* obj = h.alloc_object(ObjClass.ARRAY)!!;
        TVal value; value.set_object(obj);
        assert(h.addon_handle_push(value) == 0);
        assert(h.host_scope_push(1) == 0);
        assert(h.host_scope_set(0, 0, value));
        uint generation = h.host_scope_generation_at(0);
        assert(h.register_host_class(null, null, null, h.str_intern("ResetProbe"), obj) == 0);
        assert(h.join_visited_push(obj));
        h.gc_begin_cycle(true);
        h.gc_step(1, true);
        assert(h.gc_phase == heap::GcPhase.MARK);

        h.reset();
        assert(h.addon_handle_count == 0 && h.host_vals_len == 0);
        assert(h.host_scope_depth == 0 && h.host_class_count == 0);
        assert(h.join_visited_count == 0 && h.gc_phase == heap::GcPhase.IDLE);
        assert(h.mem_limit == limit);
        assert(h.addon_handles != null && h.host_classes != null);
        assert(h.host_scopes != null && h.host_vals != null && h.join_visited != null);
        assert(!h.addon_handles[0].needs_gc_scan() && !h.host_vals[0].needs_gc_scan());
        TVal result;
        assert(!h.host_scope_get(0, 0, &result));
        assert(h.host_scope_push(1) == 0);
        assert(h.host_scope_generation_at(0) > generation);
        h.host_scope_pop();
        // A fresh collection must not trace handles into the released heap.
        h.gc_begin_cycle(true);
        finish_cycle(h);
        assert(h.live_obj_count == 0);
    }
    h.destroy();
    assert(counter.live == 0);
}

fn void check_literal_string_owners() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    Vm* machine = vm::vm_create(h)!!;
    defer vm::vm_destroy(machine);
    uint before = h.large_string_count;
    char[] source = $embed("fixed_shape_string_owners.js");
    Lexer lex = lexer::lexer_init(source, h, "fixed_shape_string_owners.js");
    defer lex.free_arena();
    CompiledFunction* function = compiler::compile(&lex, h)!!;
    machine.execute(function)!!;
    h.mark_and_sweep(true, true);
    h.finish_sweep(true);
    // The renderer returns discarded objects; their computed labels and
    // concatenation temporaries have no owner after a full collection.
    assert(h.large_string_count <= before + 8);
    io::printfn("string-owners: fixed-shape initializer temporaries stay bounded");
}

fn void test_pacing_work_credit() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    h.gc_begin_cycle(true);
    h.gc_alloc_since_begin = 100000;
    h.gc_alloc_paced = 0;
    h.safepoint_gc(64);
    // Neither the work cap nor the clock cap may pay unperformed work.
    assert(h.gc_alloc_paced <= heap::GC_LOOP_WORK / heap::GC_WORK_PER_ALLOC);
    assert(h.gc_alloc_paced < h.gc_alloc_since_begin);
    finish_cycle(h);
    h.gc_begin_cycle(true);
    while (h.gc_phase == heap::GcPhase.MARK) h.gc_step(1, true);
    assert(h.gc_phase == heap::GcPhase.SWEEP);
    h.native_frame_depth = 1;
    assert(h.gc_step(64, false) == 0);
    h.leave_native_frame();
    finish_cycle(h);
    io::printfn("gc-pacing: capped work and blocked sweeping retain allocation debt");
}

fn void test_native_row_batch_progress() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    HObject* layout = h.alloc_object(ObjClass.OBJECT)!!;
    ObjectRoot layout_root;
    h.push_object_root(&layout_root, layout);
    defer h.pop_object_root(&layout_root);
    for (uint i = 0; i < 9; i++) {
        char[2] name = { 'k', '0' + (char)i };
        assert(layout.put_prop(h.str_intern(name[..]), types::make_undefined(), hobject::PROP_FLAGS_WEC, h));
    }
    layout.get_shape(h).shared = true;
    for (uint batch = 0; batch < 1000; batch++) {
        HObject* rows = h.alloc_object(ObjClass.ARRAY)!!;
        ObjectRoot rows_root;
        h.push_object_root(&rows_root, rows);
        for (uint i = 0; i < 200; i++) {
            HObject* row = h.alloc_shaped_object(layout.shape_id, layout.prototype)!!;
            for (uint slot = 0; slot < 9; slot++) {
                TVal value; value.set_fastint((long)(batch + i + slot));
                h.store_slot_ref(row, &row.prop_values()[slot], &value);
            }
            TVal value; value.set_object(row);
            assert(rows.set_array_idx(i, value, h));
        }
        h.safepoint_gc();
        h.pop_object_root(&rows_root);
        // Native batches supply no backward-branch safepoints to subsidize GC.
        assert(h.live_obj_count < 20000);
    }
    finish_cycle(h);
    io::printfn("gc-pacing: native row batches keep collector progress bounded");
}

// Only immutable string pairs are cached. Transient formatted spans stay
// uncached; cached operands and results remain alive through eviction and reset.
fn void test_short_concat_cache() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    char[1] digits = { '1' };
    HString* first = h.alloc_concat_string_parts(hstring::narrow_units("value-"), hstring::narrow_units(digits[..]), 7);
    ((HeapHeader*)first).incref();
    digits[0] = '2';
    HString* second = h.alloc_concat_string_parts(hstring::narrow_units("value-"), hstring::narrow_units(digits[..]), 7);
    ((HeapHeader*)second).incref();
    assert(first.equals("value-1") && second.equals("value-2"));
    assert(first.refcount == 1 && second.refcount == 1);
    foreach (entry : h.concat_cache) assert(entry.result == null);
    h.decref((HeapHeader*)first);
    h.decref((HeapHeader*)second);
    // A string whose count falls to zero is queued, and freed by the flush.
    h.zct_flush(true);
    assert(h.large_string_count == 0);

    HString* left = h.alloc_concat_string(hstring::narrow_units("left"), 4);
    HString* right = h.alloc_concat_string(hstring::narrow_units("right"), 5);
    HString* pair = h.alloc_concat_string_parts(left.units(), right.units(), 9, left, right);
    assert(pair.equals("leftright") && left.refcount == 1 && right.refcount == 1);
    assert(h.cached_concat_string(left, right) == pair);
    assert(h.alloc_concat_string_parts(left.units(), right.units(), 9, left, right) == pair);
    // Replacing this slot must retain an old result used as the new operand.
    HString* tail = h.alloc_concat_string(hstring::narrow_units("0123456789abcdef"), 16);
    HString* extended = h.alloc_concat_string_parts(pair.units(), tail.units(), 25, pair, tail);
    assert(extended.equals("leftright0123456789abcdef") && pair.refcount == 1);
    h.clear_concat_cache();
    h.zct_flush(true);
    assert(h.large_string_count == 0);

    HString* same = h.alloc_concat_string(hstring::narrow_units("same"), 4);
    assert(h.alloc_concat_string_parts(same.units(), same.units(), 8, same, same).equals("samesame"));
    assert(same.refcount == 2);
    h.clear_concat_cache();
    h.zct_flush(true);
    assert(h.large_string_count == 0);
    HString* reset_left = h.alloc_concat_string(hstring::narrow_units("reset"), 5);
    HString* reset_right = h.alloc_concat_string(hstring::narrow_units("cache"), 5);
    h.alloc_concat_string_parts(reset_left.units(), reset_right.units(), 10, reset_left, reset_right);
    h.reset();
    assert(h.large_string_count == 0);
    foreach (entry : h.concat_cache) assert(entry.result == null && entry.left == null && entry.right == null);
    io::printn("concat-cache: transient spans, immutable pairs, eviction and reset passed");
}

fn void test_compact_literal_growth() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    Vm* machine = vm::vm_create(h)!!;
    defer vm::vm_destroy(machine);
    execute_async_stage(machine, h,
        "var held = []; for (var i = 0; i < 1000; i++)"
        "held.push({left: 'value-' + i, right: i});");
    h.gc_begin_cycle(true);
    finish_cycle(h);
    execute_async_stage(machine, h,
        "for (var i = 0; i < held.length; i++) { var o = held[i];"
        "o.third = {index: i}; o.fourth = 'extra-' + i; delete o.right;"
        "if (o.left !== 'value-' + i || o.third.index !== i) throw new Error('growth'); }");
    h.gc_begin_cycle(true);
    finish_cycle(h);
    execute_async_stage(machine, h,
        "for (var i = 0; i < held.length; i++)"
        "if (held[i].fourth !== 'extra-' + i) throw new Error('retention');");
    io::printn("compact-literals: property growth and string ownership survive collection");
}

fn int main() {
    test_compact_literal_growth();
    test_short_concat_cache();
    test_json_plan_shape_collection();
    test_var_ic_rearm_recycled_record();
    check_literal_string_owners();
    test_microtask_result_root();
    test_reentrant_rejection_report();
    test_root_insert();
    test_nursery_promotion_store();
    test_nursery_environment_retention();
    test_nursery_retired_generators();
    test_nursery_host_payload();
    test_blocking_native_pins();
    test_black_owner_insert();
    test_slot_shift_behind_cursor();
    test_generator_scan_and_release();
    test_host_scope_after_cursor();
    test_vm_call_churn_progress();
    test_allocation_only_loop_progress();
    test_pacing_work_credit();
    test_native_row_batch_progress();
    test_phase_teardown();
    test_reset_host_roots();
    test_partial_object_teardown();
    {
        Heap* h = heap::create(null, null, null, null, null)!!;
        defer h.destroy();
        ObjectRoot scoped;
        HObject* local = h.alloc_object(ObjClass.OBJECT)!!;
        h.push_object_root(&scoped, local);
        defer h.pop_object_root(&scoped);
        h.gc_begin_cycle(true);
        finish_cycle(h);
        assert(h.live_obj_count == 1);
        check_string_owners(h);
    }
    check_register_string_owners();
    check_tail_argument_owners();
    check_collection_clear_owners();
    test_async_retained_stack();
    io::printfn("gc-incremental: root insertion, object barrier, bounded teardown and strings passed");
    return 0;
}


// Ownership remains balanced across shape copies and same-value replacement.
fn void check_string_owners(Heap* h) {
    HString* key = h.str_intern("owned-shape-key");
    uint table_refs = key.refcount;
    {
        HObject* obj = h.alloc_object(ObjClass.OBJECT)!!;
        ObjectRoot scoped;
        h.push_object_root(&scoped, obj);
        defer h.pop_object_root(&scoped);
        assert(obj.put_prop(key, types::make_undefined(), hobject::PROP_FLAGS_WEC, h));
        uint shared_refs = key.refcount;
        assert(shared_refs > table_refs);
        obj.make_shape_private(h);
        assert(key.refcount == shared_refs + 1);
        // Replacing a private shape acquires and releases one independent copy.
        obj.make_shape_private(h);
        assert(key.refcount == shared_refs + 1);
        assert(obj.delete_prop(key, h));
        assert(key.refcount == shared_refs);
    }
    // The first few named slots live in the object header. Reclamation must
    // release their string owners even without an external property block.
    HString* inline_string = hstring::hstring_alloc(h, hstring::narrow_units("inline-owned"), 0)!!;
    TVal inline_value;
    inline_value.set_string(inline_string);
    HObject* inline_obj = h.alloc_object(ObjClass.OBJECT)!!;
    HString* inline_key = h.str_intern("inline-key");
    assert(inline_obj.put_prop(inline_key, inline_value, hobject::PROP_FLAGS_WEC, h));
    assert(!inline_obj.has_prop_block() && inline_string.refcount == 2);
    h.gc_begin_cycle(true);
    finish_cycle(h);
    assert(inline_string.refcount == 1);
    h.decref_tval(&inline_value);
    inline_value.set_undefined();
    // No intern-table owner: the slot is this string's sole reference.
    HString* value = hstring::hstring_alloc(h, hstring::narrow_units("same-string"), 0)!!;
    TVal slot;
    slot.set_string(value);
    assert(value.refcount == 1);
    h.set_reg_string(&slot, value);
    assert(value.refcount == 1);
    assert(value.equals("same-string"));
    h.decref_tval(&slot);
    slot.set_undefined();
    io::printfn("string-owners: private shapes and aliased replacement passed");
}

// Primitive register overwrites must release strings during execution.
fn void check_register_string_owners() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    Vm* machine = vm::vm_create(h)!!;
    defer vm::vm_destroy(machine);
    char[] source = "var callback = String.prototype.repeat.bind('x', 2048); "
        "for (var i = 0; i < 1000; i++) { "
        "var value = 'a'.replace(/a/, callback); "
        "if (value.length !== 2048) throw new Error('length'); "
        "var parsed = JSON.parse('[\"' + 'j'.repeat(2048) + '\"]'); "
        "if (parsed[0].length !== 2048) throw new Error('JSON length'); }";
    Lexer lex = lexer::lexer_init(source, h, "string-owners.js");
    defer lex.free_arena();
    CompiledFunction* function = compiler::compile(&lex, h)!!;
    machine.execute(function)!!;
    h.mark_and_sweep(true, true);
    h.finish_sweep(true);
    uint retained = 0;
    for (uint i = 0; i < h.large_string_count; i++) {
        if (h.large_strings[i].length == 2048) retained++;
    }
    // The globals retain one replacement string and one parsed string.
    assert(retained <= 2);
    io::printfn("string-owners: callback results and register reuse stay bounded");
}

// Tail-call frame slides transfer argument references without retaining copies.
fn void check_tail_argument_owners() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    Vm* machine = vm::vm_create(h)!!;
    defer vm::vm_destroy(machine);
    execute_async_stage(machine, h,
        "function take(s) { return s.length; }"
        "function fresh() { return take('x'.repeat(2048)); }"
        "function forward(s, n) { return n ? forward(s, n - 1) : take(s); }"
        "for (var i = 0; i < 1000; i++) {"
        "if (fresh() !== 2048 || forward('y'.repeat(2048), 10) !== 2048)"
        "throw new Error('tail argument'); }");
    h.mark_and_sweep(true, true);
    h.finish_sweep(true);
    uint retained = 0;
    for (uint i = 0; i < h.large_string_count; i++) {
        if (h.large_strings[i].length == 2048) retained++;
    }
    assert(retained <= 2);
    io::printfn("tail-arguments: fresh and forwarded strings stay bounded");
}

// Collection clearing releases both string keys and string values.
fn void check_collection_clear_owners() {
    Heap* h = heap::create(null, null, null, null, null)!!;
    defer h.destroy();
    Vm* machine = vm::vm_create(h)!!;
    defer vm::vm_destroy(machine);
    execute_async_stage(machine, h,
        "var m = new Map(), s = new Set();"
        "function cycle(i) { var key = 'k'.repeat(2048) + i;"
        "m.set(key, key); s.add(key);"
        "if (i % 2) { m.delete(key); s.delete(key); }"
        "m.clear(); s.clear(); m.clear(); s.clear();"
        "if (key.length < 2048 || m.size !== 0 || s.size !== 0) throw new Error('clear'); }"
        "for (var i = 0; i < 1000; i++) cycle(i);");
    h.mark_and_sweep(true, true);
    h.finish_sweep(true);
    uint retained = 0;
    for (uint i = 0; i < h.large_string_count; i++) {
        if (h.large_strings[i].length >= 2048) retained++;
    }
    assert(retained == 0);
    io::printfn("collection-clear: string keys and values stay bounded");
}
