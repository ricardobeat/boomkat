module boomkat::heap;

import boomkat::ast::vec;
import boomkat::types;
import boomkat::gcprofile;
import boomkat::hstring;
import boomkat::hobject;
import boomkat::bytecode;
import boomkat::re_bindings;
import boomkat::esm;
import boomkat::builtins;
import boomkat::lexer;
import boomkat::vm;
import boomkat::jit;
import std::io;
import std::collections::map;
import boomkat::pagepool;
import boomkat::agent;
import std::time;
import std::core::mem::allocators;

// ============================================================================
// Heap management: allocator, GC bookkeeping, string table
// ============================================================================

// --- Allocator callback signatures ---

alias AllocFunc   = fn void*(void* udata, usz size);
alias ReallocFunc = fn void*(void* udata, void* ptr, usz size);
alias FreeFunc    = fn void(void* udata, void* ptr);
alias FatalFunc   = fn void(void* udata, char* msg);

// Calls a JS handler function from a builtin, passing one argument.
// The VM pointer is opaque here to keep heap independent of the vm module.
alias VmCallHandlerFn = fn TVal(void* vm, TVal handler, TVal* arg);
// Marks activation-record env bindings during the GC mark phase.
alias MarkActivationsFn = fn void(void* vm, void* heap);
alias MarkActivationsSliceFn = fn bool(void* vm, void* heap, uint* cursor, uint budget);

// Walks a Catcher chain head, which the heap holds only as an opaque `void*`
// (Catcher lives in the vm module, which depends on this one). A suspended
// generator's chain needs marking during GC and freeing at teardown, and the
// heap can do neither without knowing the layout. Set by vm_create.
alias CatcherChainFn = fn void(void* heap, void* cat_head, int mode);

// Mark the chain's values for the GC and leave the chain intact.
const int CATCHER_CHAIN_MARK             = 0;
// Release the owned values and free every node.
const int CATCHER_CHAIN_FREE             = 1;
// Free every node without releasing what it points at, for heap teardown,
// where the referents are already gone.
const int CATCHER_CHAIN_FREE_NODES_ONLY  = 2;

// Runs after a microtask handler completes, with the handler's return value
// and the downstream promise to resolve.
alias MicrotaskAfterFn = fn void(void* heap, void* vm, TVal result, TVal downstream);
// Settles whatever other agents or timers have made ready for this heap.
// Returns true if it settled anything.
alias AgentPollFn = fn bool(void* heap, void* vm);

// Host notification for a promise that was rejected with nothing watching it.
// Called once per such promise at the end of drain_microtasks, with the
// rejection reason. `udata` is whatever the host passed to
// Heap.set_rejection_tracker.
alias RejectionTrackerFn = fn void(void* heap, void* vm, TVal promise, TVal reason, void* udata);

// HostPromiseRejectionTracker transitions. Callbacks must not execute JS.
alias PromiseRejectionFn = fn void(void* heap, TVal promise, TVal reason, bool handled, void* udata);

// Calls a JS function with an argument array and an explicit `this`.
// The VM owns the returned value until its next callback result. A caller
// retaining it across another call acquires its own reference.
alias VmCallFn = fn TVal(void* vm, TVal func, TVal* args, uint nargs, TVal this_val);

// Invokes a JS function as a constructor and returns the resulting `this`.
// `new_target` is the value seen as `new.target` inside the constructor,
// which is the subclass for super() calls.
alias VmConstructFn = fn TVal(void* vm, TVal func, TVal* args, uint nargs, TVal new_target);

// Proxy MOP bridges, set by vm_create. They let the hobject prototype-chain
// walkers route through Proxy traps without depending on the builtins layer.
// On error the callee sets heap.has_error/error_value and returns false.
alias ProxyGetFn = fn bool(void* vm, void* heap, void* proxy, void* key, TVal receiver, TVal* out);

// Force a Deferred Module Namespace Exotic Object's module to evaluate
// (import defer). Installed by the VM so hobject's prototype-chain
// walk can trigger deferral without depending on the module subsystem, the
// same arrangement as ProxyGetFn above. Returns false when evaluation threw.
alias ForceDeferredNsFn = fn bool(void* heap, void* vm, void* ns);
alias ProxyHasFn = fn bool(void* vm, void* heap, void* proxy, void* key, bool* out);

// --- Faults ---

faultdef HEAP_ALLOC_FAULT;

// --- Constants ---

const uint  INITIAL_STR_TABLE_SIZE  = 256;
// The string table grows once more than this many tenths of its slots are used.
const uint  STR_TABLE_MAX_LOAD_TENTHS = 7;
const long  GC_INITIAL_TRIGGER      = 1;
// Allocations allowed between cycles per object the last cycle left live: the
// heap may grow to about three times its live set before the next cycle starts.
// A major cycle re-marks the whole live set, so with a factor of 1 a program
// holding a large set pays for it every time it allocates as much again.
// Measured on the Octane minis (bench/mini), factor 1 -> 2: Splay 222 -> 151ms,
// PdfJS 561 -> 506ms, the rest unchanged, peak RSS +3..8%.
const long  GC_TRIGGER_GROW_FACTOR  = 2;
// Divisor applied to the last cycle's mark work when it sets the next cycle's
// allocation budget.
//
// The budget wants to track marking cost (see the trigger reset), but using
// that cost raw collects far too rarely and holds a lot of floating garbage.
// Dividing it trades a little of each back. Measured on `for (const x of arr)`
// over a 200k array (best of 5) with peak RSS from the 400k case:
//
//     divisor   1      82ms   137MB
//     divisor   4      81ms    90MB
//     divisor   8      79ms    82MB
//     divisor  16      75ms    78MB   <- both fastest and near-leanest
//     divisor  32      86ms    76MB
//     divisor  64      98ms    77MB
//
// 16 is the best of those for a loop over one array. A whole program also
// pays for scanning every compiled function's constants in each major cycle,
// and that cost grows with the code loaded: in the full Octane bundle RayTrace
// ran 30% below its standalone score at 16. At 2 the whole-bundle composite
// rose 2-5% (RayTrace +35%, PdfJS +10..40%, Splay within 3%) for +2% peak RSS.
const long  GC_MARK_WORK_DIVISOR    = 2;
const uint  GC_CALL_INTERVAL        = 8;
const uint  MEGA_CACHE_SIZE         = 512;
const uint  ABSENT_CACHE_SIZE       = 1024;
// Initial capacity for Array.prototype.join's in-progress set, allocated on
// first use (most programs never nest a join) and grown as needed.
const uint  JOIN_VISITED_INITIAL_CAP = 16;
const usz   STRS_CACHE_SIZE         = 256;
const usz   UNIT_STR_CACHE_SIZE     = 256;
const usz   CONCAT_CACHE_SIZE       = 16;
const usz   CONCAT_CACHE_MAX_LENGTH = 256;

struct ConcatCacheEntry {
    HString* result;
    HString* left;
    HString* right;
}

fn void ConcatCacheEntry.release(&self, Heap* h) {
    if (self.result != null) h.decref((HeapHeader*)self.result);
    if (self.left != null) h.decref((HeapHeader*)self.left);
    if (self.right != null) h.decref((HeapHeader*)self.right);
    *self = {};
}

// Marks an embedder-owned root set that is not an HObject. Called during
// mark_roots with the pointer stored in Heap.capi_roots.
alias CapiMarkFn = fn void(void*);
alias CapiMarkSliceFn = fn bool(void* roots, void* heap, uint* cursor, uint budget);

enum GcPhase : char { IDLE, MARK, SWEEP }
enum GcKind : char { MAJOR, MINOR }

struct EnvSweepCursor {
    void* block;
    uint index;
    bool started;
}
// The C ABI's interrupt callback, invoked by the VM at safepoints. Returns
// non-zero to abort the running script. Lives here rather than in the capi
// module so vm_execute can call it without importing capi (which imports vm).
alias BkInterruptFn = fn int(void* runtime, void* opaque);
// How many backward jumps between GC checks. Spacing them out stops loops
// from thrashing the collector; the stress build checks at almost every one.
const uint  BWD_GC_INTERVAL @feat(!GC_STRESS) = 1024;
const uint  BWD_GC_INTERVAL @feat(GC_STRESS)  = 4;
// How many back-edge safepoints between interrupt handler calls. Under
// threaded dispatch most back-edges run inside the burst and never reach the
// switch, which is where the poll site lives, so the effective cadence there
// is this many times BWD_GC_INTERVAL. A power of two; reset after every
// handler call and at each top-level eval, so a near-zero budget from a prior
// run cannot trigger an immediate unprompted callback.
const uint  INTERRUPT_BUDGET_INIT  = 16;
// Strings longer than this are never interned. They are very rarely property
// keys, and interned copies pile up in the table until the next GC, which
// gives O(n^2) memory growth in loops like `s += chunk`.
const uint  MAX_INTERN_LENGTH       = 256;

// Lightfunc deleted-property bitset sizing.
// Each builtin index occupies 3 bits: name, length, and prototype deleted flags.
const uint LF_DELETED_WORDS   = 32;                          // ulong words in lf_deleted_props
const uint LF_MAX_TRACKED     = (LF_DELETED_WORDS * 64) / 3; // 682, the highest trackable builtin index
// Sentinel marking a deleted string table entry, so open addressing can probe past it.
const HString* STR_TABLE_TOMBSTONE = (HString*)1;

// --- LongjmpState ---

enum LjType : char {
    UNKNOWN,
    THROW,
    YIELD,
    RESUME,
    BREAK,
    CONTINUE,
    RETURN,
    NORMAL,
}

struct LongjmpState {
    LjType   lj_type;
    TVal     value1;
    TVal     value2;
    bool     iserror;
}

// --- GeneratorState (ECMA-262 Generator objects) ---

enum GeneratorStateType : char {
    GEN_SUSPENDED_START,
    GEN_SUSPENDED_YIELD,
    GEN_EXECUTING,
    GEN_COMPLETED,
    // Async generators only. Set while the AsyncGeneratorAwaitReturn steps for a
    // `.return()` request run, which holds off draining further requests.
    GEN_AWAITING_RETURN,
}

// One entry in an async generator's request queue (ECMA-262
// AsyncGeneratorRequest). Concurrent next/return/throw calls each push a
// request and get their own promise. The queue drains FIFO.
struct AsyncGenRequest {
    ResumeKind        completion_kind; // NEXT, RETURN, or THROW
    TVal              value;           // completion value, or the thrown value
    void*             capability;      // HObject* of the promise to settle, opaque to avoid a module cycle
    AsyncGenRequest*  next;            // FIFO link; null at the tail
}

// How a generator was resumed, which tells the YIELD opcode what to do when
// execution reaches a yield point.
enum ResumeKind : char {
    NEXT,     /// .next(): yield returns an IteratorResult as usual
    THROW,    /// .throw(): inject an exception at the yield point
    RETURN,   /// .return(): inject a return at the yield point
}

// How an async-generator body last suspended. The AWAIT and YIELD opcodes
// record this so async_gen_drain knows what to do with the value coming back
// from the body. YIELD and RETURN settle the current request. AWAIT means the
// body suspended on an internal `await`, so a microtask re-drives it and the
// current request's promise stays untouched.
enum GenSuspendKind : char {
    AG_SUSPEND_NONE,   /// idle, or this is not an async-gen resume
    AG_SUSPEND_AWAIT,  /// body suspended at an internal `await`, invisible to the caller
    AG_SUSPEND_YIELD,  /// body reached a `yield`, so settle the current request with {v, false}
}

// ============================================================================
// For-in enumeration state
// ============================================================================

// Runtime state for a for-in loop iteration. Created by INITFOR.
//
// OWNERSHIP: the state is owned by the *activation that created it*, via the
// intrusive `parent` chain rooted at `Activation.forin`, exactly like the
// Catcher chain hanging off `Activation.cat`. The `iter_state` register that
// INITFOR writes holds a BORROWED pointer, read by NEXTFOR to advance the
// enumeration; it is never the owner.
//
// The register cannot be the owner because a for-in has many abrupt exits
// (break, labeled break, return, throw, labeled continue to an outer loop)
// and the compiler frees the register after the loop, so a state left behind
// by an early exit becomes unreachable. Making the *frame* the owner means
// no exit edge has to remember anything: every one of them either re-runs
// INITFOR (which releases the state its own output register still names) or
// pops the activation (which drains the whole chain). See free_forin_chain.
//
// `keys` holds a flat array of interned HString* pointers collected from
// the object and its prototype chain (omitting duplicates). The array and
// the struct itself are plain-malloc'd; forin_state_free releases both.
//
// `target` is the original for-in target (a borrowed pointer to the
// heap-allocated HObject). The activation or suspended generator traces it,
// even when the loop body does not reference it. NEXTFOR re-checks property
// existence at yield time per EnumerateObjectProperties, so a property deleted
// before its turn is skipped.
//
// The snapshot owns each key until enumeration finishes, including virtual
// Proxy keys and keys deleted while the loop is suspended.
struct CheckpointEntry {
    hstring::StringRef key;
    TVal value;
}

struct ForInState {
    hstring::StringRef* keys; /// Owned enumeration snapshot
    HObject* target;     /// Borrowed pointer to the for-in target (NOT owned)
    ForInState* parent;  /// Next state on the owning activation's chain
    uint count;          /// Number of keys in the array
    uint index;          /// Current position (next key to return)
}

// Saved execution context for a generator.
//
// Calling a generator function saves the initial execution state here and
// returns a generator object. Later calls to .next(), .throw(), or .return()
// resume the body from this state.
struct GeneratorState {
    // All live states form a heap-owned intrusive list. Marking uses a separate
    // queue link so the registry remains stable through a collection.
    GeneratorState* gc_next;
    GeneratorState* gc_prev;
    GeneratorState* gc_gray_next;
    bool gc_gray_queued;
    bool gc_mark_epoch;
    GeneratorStateType state;
    void* func;               // CompiledFunction*, opaque to avoid a circular dependency
    void* func_obj;           // HObject* of the generator function itself, opaque.
                              // Read at GEN_START, after param-init, to resolve the
                              // instance's [[Prototype]] (OrdinaryCreateFromConstructor). A default
                              // parameter's side effect can mutate functionObject.prototype
                              // right up to that point, so the read has to happen late.
    void* gen_obj;            // HObject* of the generator instance this state backs, opaque.
                              // The instance owns the state, so the state cannot mark it as
                              // a child. This back-pointer roots the instance while it has
                              // in-flight async work. See Heap.mark_roots.
    TVal* saved_regs;         // malloc'd array of register values
    uint num_regs;
    uint async_regs_capacity;
    bool persistent_async;
    void* async_job;          // HObject* native continuation reused across awaits
    void* saved_pc;           // Instruction* (opaque)
    void* var_env;            // EnvRecord* (opaque)
    void* lex_env;            // EnvRecord* (opaque)
    void* cat;                // Catcher* chain head, opaque; saved across yields
    // ForInState* chain head, opaque and saved across yields exactly like
    // `cat`. A generator can suspend in the middle of a for-in, and the
    // suspend pops the activation, so ownership of the frame's live for-in
    // states moves here. Otherwise the pop would free states that saved_regs
    // still points at, and resuming would read freed memory. Resume moves them
    // back, and gs_release frees them if the generator never resumes.
    void* forin;
    TVal this_binding;
    TVal resume_value;        // value passed by .next()
    ResumeKind resume_kind;   // how the generator was resumed
    TVal throw_value;         // exception to inject (when resume_kind == THROW)
    TVal return_value;        // value to return (when resume_kind == RETURN)
    // yield* delegation state
    void* delegated_iter;     // HObject* of the iterator being delegated to
    // Async yield* delegation sub-state (ECMA-262 yield* in async generators). The
    // YIELD_STAR_ASYNC opcode is a resumable state machine: every spec Await is a
    // real suspension that re-enters the same opcode, so the delegation's program
    // counter lives here. See AsyncYieldStarStep in vm_generators.c3.
    // AYS_INACTIVE (0) means no async yield* is in progress on this gs.
    uint ays_step;
    TVal ays_received;        // value to forward into the next inner call
    TVal ays_next_method;     // cached delegate [[NextMethod]]. ECMA-262 GetIterator reads
                              // iterator.next once, and every iteration reuses it.
    // async state
    void* async_promise;      // HObject* of the async function's outer Promise; null for generators
    // Async-generator state (ECMA-262 AsyncGenerator objects). True for `async function*` bodies.
    // The request queue holds pending next/return/throw calls and drains FIFO.
    bool  is_async_gen;
    AsyncGenRequest* agr_head; // FIFO queue head (current in-flight request)
    AsyncGenRequest* agr_tail; // FIFO queue tail
    // The promise of the request being serviced right now, dequeued from
    // agr_head when the resume starts. This is a GC root only: the settle
    // allocates an IteratorResult and triggers reactions, so the promise must
    // stay marked all the way through that. It cannot double as the
    // re-entrancy guard, which has to be released *before* the settle.
    void* ag_root_promise;     // HObject* of the promise the in-flight request settles
    // The in-flight request's completion value. It lives here, rather than only
    // in the caller's copy of the dequeued struct, so the mark phase can see it
    // for as long as the request is being serviced.
    TVal ag_current_value;
    // True while a body resume is outstanding: the body suspended on an
    // internal await, or a `.return()` value is being awaited. This is the
    // re-entrancy guard only, so async_gen_drain refuses to start a second
    // request. It is cleared before a settle runs its reactions, since a
    // reaction may legitimately queue and drain a new request.
    bool ag_body_in_flight;
    // Cached callable wrapper that re-enters this suspended body (see
    // builtins::async_resume_wrapper). Resuming drops native_frame_depth to 0,
    // re-enabling temproot clearing, so a bare local would be swept mid-call.
    // Held here, it is a real root that mark_generator_state marks.
    void* resume_wrapper;     // HObject*, opaque
    // How the async-gen body last suspended (ECMA-262 AsyncGenerator objects). AWAIT means the body
    // suspended on an internal await, so the drain leaves the current request
    // alone and a microtask resume re-drives it. YIELD, RETURN, and THROW settle it.
    GenSuspendKind ag_suspend_kind;
    // Yield-through state. When a yield fires inside a non-generator inner
    // function, such as a default expression thunk, the resume value goes into a
    // specific register of the generator's frame. 0xFFFF means unused.
    uint pending_resume_reg;
    // How many HObjects currently hold this GeneratorState: the generator
    // instance, plus every `is_async_state` reaction closure that parks the
    // pointer in func.var_env. Maintained by gs_acquire and gs_release.
    uint ref_count;
}

// Register one more HObject holder of `gs`. Every store of a GeneratorState*
// into an HObject (gen.generator_data or an is_async_state func.var_env) must
// be paired with this, and with a gs_release when that HObject is torn down.
fn void gs_acquire(GeneratorState* gs) {
    if (gs != null) { gs.ref_count++; }
}

// Drop one HObject's hold on `gs`, freeing the state and its saved registers
// once the last holder is gone.
//
// The count is the only ownership signal. Sweep tears down every dying node in
// one pass, so deciding ownership by reading a gs field would race siblings in
// that same pass: the first free recycles the struct, and the next holder reads
// whatever landed there.
//
// `heap_ptr` is always required, including during full-heap teardown, which
// still frees through the heap's own allocator. With an embedder allocator,
// freeing to libc instead would be a cross-allocator free.
//
// `run_decref` is false during teardown, where the heap is already coming apart.
fn void gs_release(GeneratorState* gs, void* heap_ptr, bool run_decref) {
    if (gs == null) { return; }
    if (gs.ref_count > 0) { gs.ref_count--; }
    if (gs.ref_count != 0) { return; }
    if (heap_ptr == null) {
        // No heap at all (defensive): nothing sensible to free through.
        return;
    }
    Heap* h = (Heap*)heap_ptr;
    if (run_decref && !h.tearing_down) {
        h.retire_generator_state(gs);
        return;
    }
    // Normal retirement releases saved registers, this_binding, the current
    // async-generator completion, and queued request completions in slices.
    // Teardown frees their storage directly after string allocations are
    // handled as a group.
    if (run_decref) {
        if (gs.saved_regs != null) {
            for (uint i = 0; i < gs.num_regs; i++) {
                h.decref_tval(&gs.saved_regs[i]);
            }
        }
        h.decref_tval(&gs.this_binding);
        h.decref_tval(&gs.return_value);
        if (gs.persistent_async) {
            h.decref_tval(&gs.resume_value);
            h.decref_tval(&gs.throw_value);
        }
    }
    if (gs.saved_regs != null) { h.free_scanned((void*)gs.saved_regs, (usz)max(gs.num_regs, gs.async_regs_capacity) * TVal::size); }
    // A generator abandoned mid-for-in (never resumed to exhaustion, then
    // collected) still owns the states its body was enumerating, which were
    // MOVED here when the body suspended. Nothing else can reach them now, so
    // this is their last chance to be freed. The target's temporary pin belongs
    // to the safepoint lifetime and may also protect native locals.
    ForInState* fi = (ForInState*)gs.forin;
    while (fi != null) {
        ForInState* fi_parent = fi.parent;
        hstring::free_string_refs(h, fi.keys[:fi.count]);
        h.free_scanned((void*)fi, (usz)ForInState::size);
        fi = fi_parent;
    }
    gs.forin = null;
    // Same last-chance reasoning for the catcher chain: a generator abandoned
    // while suspended inside a try (`var it = g(); it.next();` and no more) has
    // no activation left to run a frame pop, so nothing else will ever free the
    // Catchers its body allocated, nor the exception a parked finally still
    // holds in thrown_val. gs.cat is only non-null while the body is suspended
    // (chains_restore_from_gen clears it on resume, handing ownership back to
    // the activation), so this cannot double-free a chain a pop already took.
    // In teardown mode (run_decref false) the thrown_val targets are already
    // gone, exactly as for the for-in targets above, so the nodes are freed
    // without releasing what they point at.
    if (gs.cat != null && h.catcher_chain_fn != null) {
        h.catcher_chain_fn(h, gs.cat, run_decref ? CATCHER_CHAIN_FREE : CATCHER_CHAIN_FREE_NODES_ONLY);
    }
    gs.cat = null;
    AsyncGenRequest* req = gs.agr_head;
    while (req != null) {
        AsyncGenRequest* next = req.next;
        h.free_scanned(req, AsyncGenRequest::size);
        req = next;
    }
    gs.agr_head = null;
    gs.agr_tail = null;
    h.free_generator_state(gs);
}

// One parked Atomics.waitAsync waiter. `node` is the entry in the process-wide
// waiter table (agent.c3), null once the entry is free; `promise` is the
// pending Promise that settles with "ok" or "timed-out" and is rooted until
// then.
struct AtomicsWaiter {
    hobject::HObject* promise;
    void*             node;
}

// One registered host function.
//
// `handler` is the host trampoline; it is called with the BuiltinContext the
// VM already staged, so no argument copying happens at the boundary itself.
// `udata` is opaque and passed through untouched. `name` is an interned
// HString backing Function.prototype.name, and `arity` backs .length.
// Called during the mark phase for each live instance of the class. Must mark
// every JS value the payload holds, via Heap.mark_tval / Heap.mark_hobject.
alias HostClassMarkFn = fn void(void* payload, Heap* heap, void* udata);

// Called when an instance is collected. Frees whatever the payload owns; must
// not allocate on the JS heap or resurrect objects.
alias HostClassFinalizeFn = fn void(void* payload, void* udata);

// A class registered at runtime by an embedder or add-on. Instances are
// ObjClass.HOST objects whose extra.host.class_id indexes Heap.host_classes.
//
// `gc_mark` is the load-bearing field: without it, JS values held inside a
// payload are invisible to the collector and get freed underneath the module.
// Both callbacks may be null for a payload that holds no JS values and needs
// no teardown.
//
// `proto` is the prototype instances get, and is a GC root: the heap marks it
// for every registered class, so a module does not need engine-side storage
// for its prototypes.
struct HostClassEntry {
    void* finalizer;     // HostClassFinalizeFn
    void* gc_mark;       // HostClassMarkFn
    void* udata;
    hstring::StringRef name;
    HObject* proto;      // prototype for instances; marked as a root
    HObject* ctor;       // constructor of a C API class, or null; marked as a root
    uint     parent;     // parent class id + 1, or 0
    uint     flags;      // HOST_CLASS_*
    void*    exotic;     // the C API's copy of the class's exotic hooks, or null; freed with the table
}

// Finalizers of this class run from Heap.run_deferred_finalizers, not at free.
const uint HOST_CLASS_DEFER_FINALIZE = 1;
// Defined through the C API's bk_define_class, so visible to its brand checks.
const uint HOST_CLASS_C_API = 0x100;
// Instances of a class with exotic hooks are callable.
const uint HOST_CLASS_EXOTIC_CALL = 0x200;

// A finalizer call held back by HOST_CLASS_DEFER_FINALIZE.
struct DeferredFinal {
    void* finalizer;     // HostClassFinalizeFn
    void* payload;
    void* udata;
}

// Called once with an external ArrayBuffer's data when the buffer is detached
// or freed. Mirrors bk_finalizer.
alias ExternalReleaseFn = fn void(void* data, void* opaque);

// The release record of an external ArrayBuffer. A free record links to the
// next free index through `next_free`.
struct ExternalBuffer {
    ExternalReleaseFn release;
    void* data;
    void* opaque;
    uint  next_free;
}

const uint EXTERNAL_NONE = 0xFFFF_FFFF;

struct HostFnEntry {
    void* handler;
    void* udata;
    hstring::StringRef name;
    int   arity;
    bool  constructable;
    uint  class_id;      // host class id + 1 whose instances `new` allocates, or 0
}

// One host-call scope: the values a single host callback can address.
//
// `values` is a real JS Array allocated through alloc_object, so it carries a
// temproot flag and its elements are marked transitively. That is what keeps
// arguments alive without spending a GC-root entry, and
// without referencing ctx.regs — a nested bk_call can realloc the valstack
// and leave a register pointer dangling (see vm_calls.c3:1331).
//
// `generation` is bumped every time a scope is popped, so a handle used after
// its callback returned fails the check and reads no freed memory.
struct HostScope {
    uint base;
    uint count;
    uint generation;
    // Embedding calls made while this is the innermost scope store their
    // results here instead of in the registry.
    bool local;
    // Opened by the host (bk_scope_open) rather than pushed for a host call.
    bool opened;
}

// --- Heap struct ---

// Size classes for the small-block pools on the Heap. Property blocks and
// string bodies both draw from them, so the classes cover the property-table
// sizes (8-byte slots growing at 1.5x: 64, 96, 144, 216, ...) and the string
// sizes that dominate real programs (a 40-byte header plus a short payload).
// Requests above the largest class go through the heap allocator, where the
// per-block overhead is a rounding error.
const usz POOL_CLASS_COUNT = 16;
const usz[POOL_CLASS_COUNT] POOL_CLASS_SIZES = {
    48, 64, 96, 128, 192, 256, 384, 512, 768, 1024, 1536, 2048, 3072, 4096, 6144, 8192
};

// The pool that holds a request of `size` bytes, or -1 when it exceeds the
// largest class and must go to the heap allocator.
fn int pool_class_index(usz size) @inline {
$if $feat(POOL_BYPASS):
    // Debug builds send every block to the heap allocator rather than a size
    // class. A pooled block is recycled through its pool's freelist and never
    // reaches free(), so AddressSanitizer cannot poison it and a
    // use-after-free reads memory that is still mapped -- returning whatever
    // the pool has since handed out at that address. Reporting -1 for every
    // size takes the allocator path that alloc, pool_alloc and pool_free
    // already share for oversized blocks, so each block becomes a real
    // alloc/free pair and ASan reports the offending read where it happens.
    //
    // Doing it here rather than at the three call sites keeps alloc and free
    // agreeing on the classification, which is what makes the switch safe: a
    // block allocated with bypass on must never be freed with it off.
    return -1;
$else
    for (usz i = 0; i < POOL_CLASS_COUNT; i++) {
        if (size <= POOL_CLASS_SIZES[i]) return (int)i;
    }
    return -1;
$endif
}

// One link of an allocation-free stack of native scoped environment roots. A
// C3 local that holds the only reference to an EnvRecord across a GC-capable
// call pushes one of these; the GC traces the stack on every collection so a
// detached scope's bindings stay alive until the local goes out of scope.
struct EnvRoot {
    EnvRoot* previous;
    void*    env;  // EnvRecord* (opaque)
}

// A native local can keep an object alive across arbitrary VM re-entry,
// including quiescent collections that expire allocation pins.
struct ObjectRoot {
    ObjectRoot* previous;
    HObject* object;
}

// A native local can own a temporary JS value across a reentrant callback.
struct ValueRoot {
    ValueRoot* previous;
    TVal value;
}

// Slot indices of the properties RegExp.prototype must still hold, in the order
// `regexp_guard_arm` checks them, valid while Heap.regexp_pristine is set.
struct RegExpGuard {
    ushort[builtins::REGEXP_GUARD_SLOTS] slots;
}

const uint SLICE_CACHE_SIZE = 256;
// Slices longer than this skip the cache; a compare costs more than it saves.
const uint SLICE_CACHE_MAX_LEN = 48;

fn uint slice_cache_index(char* p, uint len) @inline {
    uint h = len * 0x9E37_79B1 ^ (uint)p[0] * 0x85EB_CA6B ^ (uint)p[len >> 1] * 0xC2B2_AE35 ^ (uint)p[len - 1] * 0x27D4_EB2F;
    return (h ^ (h >> 15)) & (SLICE_CACHE_SIZE - 1);
}

struct PromiseSpeciesGuard {
    uint epoch;
    uint proto_shape;
    uint ctor_shape;
    uint constructor_slot;
    uint species_slot;
    bool valid;
}

// Active intrinsics stay inline in Heap so property and allocation paths keep direct loads.
struct RealmState {
    // HostEnsureCanCompileStrings refuses eval and Function construction.
    bool no_eval;
    // The realm's code runs as an agent that cannot suspend (Atomics.wait).
    bool no_block;
    HString* intl_fallback_symbol; // ECMA-402 legacy constructor key
    lexer::JsxOptions jsx;
    HObject* int8array_proto @tag("constructor", "Int8Array");
    HObject* uint8clampedarray_proto @tag("constructor", "Uint8ClampedArray");
    HObject* int16array_proto @tag("constructor", "Int16Array");
    HObject* uint16array_proto @tag("constructor", "Uint16Array");
    HObject* int32array_proto @tag("constructor", "Int32Array");
    HObject* uint32array_proto @tag("constructor", "Uint32Array");
    HObject* float16array_proto @tag("constructor", "Float16Array");
    HObject* float32array_proto @tag("constructor", "Float32Array");
    HObject* float64array_proto @tag("constructor", "Float64Array");
    HObject* bigint64array_proto @tag("constructor", "BigInt64Array");
    HObject* biguint64array_proto @tag("constructor", "BigUint64Array");
    HObject* intl_numberformat_proto @tag("constructor", "Intl.NumberFormat");
    HObject* intl_pluralrules_proto @tag("constructor", "Intl.PluralRules");
    HObject* intl_datetimeformat_proto @tag("constructor", "Intl.DateTimeFormat");
    HObject* intl_relativetimeformat_proto @tag("constructor", "Intl.RelativeTimeFormat");
    HObject* intl_locale_proto @tag("constructor", "Intl.Locale");
    HObject* intl_listformat_proto @tag("constructor", "Intl.ListFormat");
    HObject* intl_displaynames_proto @tag("constructor", "Intl.DisplayNames");
    HObject* intl_durationformat_proto @tag("constructor", "Intl.DurationFormat");
    HObject* intl_collator_proto @tag("constructor", "Intl.Collator");
    HObject* intl_segmenter_proto @tag("constructor", "Intl.Segmenter");
    HObject* intl_segments_proto @tag("constructor", "Intl.Segments");
    HObject* intl_segmentiterator_proto @tag("constructor", "Intl.SegmentIterator");
    // Built-in error prototypes (for builtin constructor dispatch)
    HObject* err_proto;
    HObject* type_err_proto;
    HObject* range_err_proto;
    HObject* ref_err_proto;
    HObject* syntax_err_proto;
    HObject* eval_err_proto;
    HObject* uri_err_proto;
    HObject* aggregate_err_proto;
    HObject* suppressed_err_proto;

    // Object.prototype.__proto__ accessors. register_object_constructor creates
    // them before Function.prototype exists, then register_function_constructor
    // back-patches their [[Prototype]] once `function_proto` is allocated, so
    // they can resolve Function.prototype.apply, .call, .bind and .toString.
    HObject* object_proto___proto___getter;
    HObject* object_proto___proto___setter;

    // %ThrowTypeError%, the per-realm intrinsic both AddRestrictedFunctionProperties
    // (Function.prototype caller/arguments) and the strict arguments object's
    // callee accessor share. Built once in register_function_constructor and
    // frozen there, as ECMA-262 requires.
    HObject* throw_type_error;
    // %Array.prototype.values%, the function every arguments object carries as
    // its @@iterator (ECMA-262 arguments objects) whatever the
    // program later does to Array.prototype. A root, since the program can
    // delete the property that otherwise keeps it alive.
    HObject* array_values_fn;

    // Built-in constructor prototypes
    HObject* object_proto;
    HObject* bool_proto;
    HObject* string_proto;
    HObject* number_proto;
    HObject* array_proto;
    // Array.prototype while neither it nor its [[Prototype]], Object.prototype,
    // has held an array-index property, otherwise null. A store to a new index
    // of an array with this prototype defines it on the array without walking
    // the chain (HObject.index_store_unshadowed). Cleared, for good, where
    // either object gains dense capacity or a named index key, and when
    // Array.prototype's [[Prototype]] changes.
    HObject* index_clean_proto;
    HObject* function_proto;
    HObject* date_proto;
    HObject* regexp_proto;
    HObject* map_proto;
    HObject* set_proto;
    HObject* weakmap_proto;
    HObject* weakset_proto;
    HObject* weakref_proto;
    HObject* finalization_registry_proto;
    HObject* disposable_stack_proto;
    HObject* async_disposable_stack_proto;
    HObject* symbol_proto;
    HObject* bigint_proto;
    HObject* promise_proto;
    // Promise constructor, cached lazily and rooted through this field.
    HObject* promise_ctor;
    // %Function% (ECMA-262 Function constructor). Kept so the later GeneratorFunction,
    // AsyncFunction, and AsyncGeneratorFunction passes can point their
    // [[Prototype]] at it, since the spec makes those subclasses of Function.
    HObject* function_ctor;
    HObject* generator_proto;
    HObject* generator_func_proto; // GeneratorFunction.prototype
    HObject* async_func_proto;     // AsyncFunction.prototype
    // %AbstractModuleSource% and its prototype (source phase imports).
    // Created only by the test262 host setup, which is the only thing that
    // exposes them ($262.AbstractModuleSource); null in an ordinary engine.
    HObject* abstract_module_source_ctor;
    HObject* abstract_module_source_proto;
    // The one [[IsHTMLDDA]] object (document.all stand-in), exposed to
    // tests as $262.IsHTMLDDA. A realm-wide singleton because the slot's
    // semantics are defined per object, so nothing else may carry it; created
    // by __isHTMLDDA(), null until then.
    HObject* htmldda_obj;
    // The concrete module-source prototype sitting between a Module Source
    // object and %AbstractModuleSource%.prototype, standing in for what a real
    // source representation (WebAssembly.Module.prototype) would provide.
    HObject* module_source_proto;
    HObject* iterator_proto;   // %IteratorPrototype%
    HObject* iterator_ctor;    // %Iterator% constructor, for Iterator.from's OrdinaryHasInstance check
    HObject* iterator_helper_proto; // %IteratorHelperPrototype%
    HObject* wrap_for_valid_iterator_proto; // %WrapForValidIteratorPrototype%
    HObject* async_from_sync_iter_proto; // %AsyncFromSyncIteratorPrototype%
    HObject* async_iterator_proto;       // %AsyncIteratorPrototype%, has @@asyncIterator
    HObject* async_generator_proto;      // %AsyncGeneratorPrototype%, next/return/throw
    HObject* async_generator_func_proto; // %AsyncGeneratorFunction.prototype% = %AsyncGenerator%
    HObject* array_iterator_proto; // %ArrayIteratorPrototype%
    HObject* map_iterator_proto;   // %MapIteratorPrototype%
    HObject* set_iterator_proto;   // %SetIteratorPrototype%
    HObject* string_iterator_proto; // %StringIteratorPrototype%
    HObject* regexp_string_iterator_proto; // %RegExpStringIteratorPrototype%
    HObject* typedarray_proto; // Shared %TypedArray%.prototype
    HObject* typedarray_intrinsic; // %TypedArray% abstract constructor
    HObject* uint8array_proto @tag("constructor", "Uint8Array"); // %Uint8Array%.prototype (for fromBase64/fromHex result protos)
    HObject* arraybuffer_proto; // ArrayBuffer.prototype
    HObject* sharedarraybuffer_proto; // SharedArrayBuffer.prototype
    HObject* dataview_proto; // DataView.prototype
    // The Temporal prototypes, cached to avoid global environment lookups in constructor calls.
    HObject* temporal_duration_proto;
    HObject* temporal_plain_date_proto;
    HObject* temporal_plain_time_proto;
    HObject* temporal_plain_datetime_proto;
    HObject* temporal_plain_yearmonth_proto;
    HObject* temporal_plain_monthday_proto;
    HObject* temporal_instant_proto;
    HObject* temporal_zoneddatetime_proto;

    // Primary lightfunc identities and foreign realm builtin objects share this cache.
    HObject** promoted_builtins;
    uint      promoted_builtin_capacity;
    uint  iter_result_shape;     /// Shape of `{value, done}` iterator results, 0 until the first is built
    uint                fn_shape;
    uint                fn_bare_shape;
    uint                fn_proto_shape;
    uint[5]             args_shapes;
    RegExpGuard         regexp_guard;
    // Every guarded property of RegExp.prototype is still its intrinsic. Set
    // by builtins::regexp_guard_arm, which marks the objects the guard reads as
    // watched; a write to a watched object clears it.
    bool                regexp_pristine;
    // The argument block and capture buffer generated code calls a compiled
    // regexp body with, and the interrupt that body polls. A body neither
    // allocates nor runs script, and its poll keeps the block across the host's
    // callback (poll_interrupt_reentrant), so one block serves every call.
    re_bindings::ReCall      regexp_call;
    int[2 * re_bindings::RE_CALL_GROUPS] regexp_caps;
    re_bindings::ReInterrupt regexp_poll;
    // The shape of a RegExp match array without `d`: index, input, groups and
    // length, whatever its capture count. The epoch is the shape-recycle epoch
    // it was read in; 0 until one has been built.
    uint                match_shape;
    uint                match_shape_epoch;
    // The shape of a fresh RegExp, whose only property is lastIndex, and the
    // shape-recycle epoch it was read in; 0 until one has been built.
    uint                regexp_shape;
    uint                regexp_shape_epoch;
    // Recent interned results of str_slice, found by a few bytes of content so
    // a repeated substring skips the hash and the string table. Entries are weak
    // like the table's: str_table_remove drops one, reset clears them all.
    hstring::HString*[SLICE_CACHE_SIZE] slice_cache;
    PromiseSpeciesGuard promise_species_guard;
    CheckpointEntry* checkpoint_entries;
    uint      checkpoint_count;
    uint      checkpoint_cap;
    void*       module_cache;       // growable ModuleDef** array
    uint        module_cache_count;
    uint        module_cache_cap;
    // Name -> module, so a lookup need not scan module_cache. Keyed by
    // (normalized name, attribute type); see esm::ModuleKey.
    HashMap{esm::ModuleKey, esm::ModuleDef*} module_index;
    // Fallback base for relative dynamic imports from functions without a filename.
    char[]      current_module_name;
}

// Realm records and their globals live until the shared heap closes.
struct Realm {
    Realm* next;
    RealmState state;
    void* global_env;
    void* global_lex_env;
}

struct Heap {
    inline RealmState realm_state;
    // The two bytes every native call and return reads, kept ahead of the
    // large tables so that they sit within a short displacement.
    bool  gc_pending;            /// The next safepoint has collector work: a collection or a sweep step
    GcPhase gc_phase;
    // Only primary-realm lightfuncs need virtual-property deletion bits.
    ulong[LF_DELETED_WORDS] lf_deleted_props;
    // Allocator callbacks
    AllocFunc    alloc_func;
    ReallocFunc  realloc_func;
    FreeFunc     free_func;
    void*        heap_udata;
    FatalFunc    fatal_func;

    // Flags
    uint flags;

    // Marking and teardown iterate these vectors. A sweep compacts each swept
    // vector in place: the survivors before gc_sweep_write, the unvisited
    // nodes from gc_sweep_read on. The young vector is swapped for its empty
    // partner first, so sweep-time allocations cannot enter the snapshot; its
    // survivors are spliced onto the old vector when it is done.
    Vec{HeapHeader*} objects_young;
    Vec{HeapHeader*} objects_old;
    Vec{HeapHeader*} gc_sweep_young;
    Vec{HeapHeader*}* gc_sweep_vec;
    sz gc_sweep_read;
    sz gc_sweep_write;
    // Pooled objects are swept a page at a time (pagepool::ObjectPool): the
    // page's bitmaps first, then the teardown of its dead objects.
    usz gc_sweep_pool;
    pagepool::ObjPage* gc_sweep_page;
    usz gc_sweep_word;
    pagepool::Bitmap gc_sweep_dead;
    uint gc_pool_live;            /// Live pooled objects after the last sweep of each page
    uint gc_major_epoch;          /// Advances with every major; see ObjPage.mark_epoch
    usz gc_alloc_bitmap;          /// ObjPage offset of the bitmap a new object is marked in

    // String interning table (open-addressing)
    HString**    str_table;
    uint         str_table_size;
    uint         str_table_used;
    // Tombstones end no probe chain, so a miss walks past every one of them.
    // Insert counts them against the load factor and rebuilds the table in
    // place once they crowd it.
    uint         str_table_tombstones;

    // Weak registry for non-interned strings. The one-based header slot lets
    // removal swap in the final entry without scanning the live strings.
    HString**    large_strings;
    uint         large_string_count;
    uint         large_string_capacity;

    // Zero-count table: strings whose count fell to the level of their table
    // reference, freed by Heap.zct_flush once no frame or temp root holds them.
    HString**    zct;
    uint         zct_count;
    uint         zct_capacity;
    uint         zct_threshold;      /// Entry count that schedules the next flush
    ulong        zct_bytes_threshold; /// Queued bytes that schedule the next flush
    ulong        zct_bytes;          /// Allocation bytes of the queued strings
    void**       zct_set;            /// Scratch pointer set the frame scan probes
    uint         zct_set_mask;
    bool         zct_flushing;       /// A flush is freeing; nested flushes return

    ConcatCacheEntry[CONCAT_CACHE_SIZE] concat_cache;
    AccumBirth[ACCUM_BIRTH_SIZE] accum_births;

    // Built-in strings cache (indexed by string constant IDs)
    void*[STRS_CACHE_SIZE]  strs;

    // GC state
    long  gc_trigger_counter;
    bool  gc_full_requested;     /// Host request completed at the next quiescent safepoint
    bool  gc_requested;          /// A collection is due; see request_gc
    GcKind gc_kind;
    uint gc_minors;
    uint gc_old_count;
    uint gc_major_old_count;
    ulong gc_major_mark_work;
    uint gc_young_kept;          /// Young objects the current major cycle promoted
    uint gc_young_dead;          /// Young objects the current major cycle freed
    bool gc_major_churn;         /// The last major cycle freed most of the young objects it swept
    ulong gc_aux_alloc_bytes;
    // Old objects that may hold young references, appended by the barrier and
    // the sweep. A minor cycle takes the whole set as gc_remembered_scan and
    // walks it from gc_remembered_pos while new entries go to a fresh set.
    ObjStack gc_remembered;
    ObjStack gc_remembered_scan;
    usz gc_remembered_pos;
    // Young nodes stored into a constant or an inline cache since the last
    // cycle marked roots. A minor cycle marks these instead of scanning every
    // compiled function, whose other slots hold only old nodes.
    ObjStack gc_young_roots;
    GeneratorState* gc_root_generator_cursor;
    EnvSweepCursor gc_aux_env_cursor;
    bool gc_blocking;
    bool gc_keep_temproots;
    // A joint cycle (see Heap.joint_begin) holds marking before weak pruning
    // and sweeping while an embedder's collector shades more values.
    bool gc_joint_hold;
    bool gc_joint_active;
    GcGeneratorCursor gc_generator_cursor;
    // Released catcher blocks awaiting reuse, linked through their first word.
    // See catcher_release.
    void*             catcher_pool;
    uint              catcher_pool_len;
    GeneratorState* gc_gen_retired;
    GcGeneratorReleaseCursor gc_generator_release_cursor;
    bool gc_mark_epoch;
    // Advances with every cycle, modulo 256; a node is marked when GcBits.mark
    // equals it. At most GC_MAX_MINORS minors separate two majors, so a stale
    // mark never comes round to a major's epoch. A word, for generated code.
    uint gc_epoch;
    bool gc_oracle_running;
    bool gc_in_step;
    uint gc_root_stage;
    uint gc_root_index;
    uint gc_root_subindex;
    uint gc_new_compiled_index;
    uint gc_new_compiled_subindex;
    bool gc_new_compiled_pending;
    uint gc_weak_func_index;
    uint gc_weak_entry_index;
    uint gc_sweep_stage;
    uint gc_string_index;
    uint gc_large_string_index;
    bool gc_roots_done;
    bool gc_weak_done;
    uint gc_mark_schedule_stage;
    ulong gc_alloc_since_begin;
    ulong gc_alloc_paced;        /// Allocations whose proportional collector work has been paid
    EnvSweepCursor gc_env_sweep_cursor;
    HObject* gc_free_object;
    usz gc_free_index;
    ObjectRoot* gc_root_object_cursor;
    EnvRoot* gc_root_env_cursor;
    ValueRoot* gc_root_value_cursor;
    uint gc_vm_root_cursor;
    uint gc_capi_root_cursor;
    ObjStack gc_gray;              /// Marked objects whose edges are not yet scanned
    HObject* gc_scan_object;
    uint gc_scan_stage;
    usz gc_scan_index;
    void* gc_env_gray_head;
    void* gc_env_gray_tail;
    GeneratorState* gc_gen_gray_head;
    GeneratorState* gc_gen_gray_tail;
    GeneratorState* gc_scan_generator;
    uint gc_gen_scan_stage;
    uint gc_gen_scan_index;
    bool  sweep_active;
    uint  marked_obj_count;      /// Objects marked this cycle, counted in gray_push
    bool  gc_quiescent_pending;  /// A collection retained native temporary roots
    uint  bwd_gc_budget;         /// Countdown to the next backward-jump GC safepoint
    uint  gc_call_budget;        /// Countdown to the next call/return GC safepoint
    // Nesting depth of native builtin frames on the C3 stack. Non-zero means a
    // builtin may hold a fresh object in a raw local that no GC root can see,
    // so temproot flags must survive a safepoint collection. See mark_and_sweep.
    uint  native_frame_depth;
    uint  live_obj_count;
    // TVals visited by the last mark phase.
    //
    // live_obj_count counts allocation nodes. Marking cost is not
    // that number: an array's elements live inside its props block rather than
    // as separate nodes, so a 200k-element array marks 226k values while
    // contributing ~1 to live_obj_count. Budgeting against the node count
    // therefore let mark cost grow with the array while the allocations
    // permitted between cycles stayed flat -- the product being quadratic. See
    // mark_work_last use in the trigger reset.
    ulong mark_work_last;

    // Host function registry. A host function is an ordinary FUNCTION object
    // whose builtin_fn_index is HOST_FN_BASE + slot, so every existing call
    // site treats it as a builtin and dispatch_builtin's out-of-range branch
    // routes it here. See builtins::HOST_FN_BASE.
    //
    // Not a GC root and does not need to be: the only heap pointer stored is
    // an interned HString for the name, which the intern table already keeps
    // alive for the heap's lifetime. No TVal lives here, so the 64-root
    // budget is untouched.
    HostFnEntry* host_fns;
    uint         host_fn_count;
    uint         host_fn_capacity;
    HostClassEntry* host_classes;
    uint            host_class_count;
    uint            host_class_capacity;
    DeferredFinal*  deferred_finals;
    uint            deferred_final_count;
    uint            deferred_final_capacity;
    WeakEntry*      weak_entries;
    uint            weak_count;
    uint            weak_capacity;
    uint            weak_free;              // WEAK_NONE when no entry is free
    HashMap{usz, uint} weak_index;          // target address -> entry
    ExternalBuffer* external_buffers;
    uint            external_buffer_count;
    uint            external_buffer_capacity;
    uint            external_buffer_free;   // EXTERNAL_NONE when no record is free
    // Values handed to add-ons for the duration of one call, and the call
    // results a builtin's argument conversions keep for the same span. A GC
    // root, so a handle keeps its value alive without the add-on doing
    // anything; rewound per call rather than released individually.
    TVal*           addon_handles;
    uint            addon_handle_count;
    uint            addon_handle_capacity;

    // Stack of live host-call scopes; index host_scope_depth-1 is the
    // innermost. Scopes nest exactly as the C3 call stack does, so a
    // host -> JS -> host chain pushes one per level.
    HostScope* host_scopes;
    uint       host_scope_depth;
    uint       host_scope_capacity;
    // The values of every live scope, back to back; each holds a reference.
    TVal*      host_vals;
    uint       host_vals_len;
    uint       host_vals_capacity;
    // Monotonic counter stamped into each handle. Never reset, so a handle
    // from a popped scope can never collide with a live one.
    uint       host_scope_generation;
    // Host function frames on the native stack. Scopes the host opens itself
    // do not count.
    uint       host_call_depth;
    // Monotonic compile-time id for class private-slot binding names
    // ("#priv:<id>:foo"), one per class body. Per-runtime: every compiler
    // context in one runtime shares it, so sibling classes across the
    // parent/arrow context split stay distinct, and separate runtimes never
    // race on it.
    uint       priv_class_id;

    // Explicit full collection sweeps strings only when its caller guarantees
    // that no native frame borrows a raw HString pointer.
    bool  string_sweep_safe;

    // Intrusive gray queue count, used by the full verification traversal.
    uint   gray_count;

    // Arrays currently being rendered by Array.prototype.join, innermost last.
    // The set spans nested join calls rather than living in one invocation's
    // frame, because a cycle re-enters join through a separate call (directly,
    // or via a user toString that joins the outer array again). An array found
    // already on the stack contributes the empty string instead of recursing,
    // which is what V8 does and is the only thing standing between a cyclic
    // array and unbounded recursion. Grown on demand.
    void** join_visited;
    uint   join_visited_count;
    uint   join_visited_capacity;

    // Current execution thread (HThread*)
    void* curr_thread;

    // Longjmp state for error handling
    LongjmpState lj;

    // Set by the VM on an unhandled throw, cleared before each top-level call.
    // Builtins that call back into JS, such as JSON, check it after call_fn.
    bool has_error;
    TVal error_value;

    // Simple xorshift32 PRNG state
    uint rnd_state;

    // Fixed hash seed (set at heap creation, never changes)
    uint hash_seed;

    Realm* realm;
    Realm* realms;
    Realm* gc_root_realm_cursor;

    // Generator resume state (set by .next()/.throw()/.return() builtins,
    // read by the VM CALL handler and YIELD/RET opcodes).
    GeneratorState* resume_gen;
    TVal yield_value;          /// Value yielded by YIELD opcode
    bool did_yield;            /// True when YIELD was just executed
    // Set by AWAIT when it suspends an async-generator body on an internal
    // await (ECMA-262 AsyncGenerator objects). The drain then leaves the current
    // request's promise alone and a microtask ASYNC_GEN resume re-drives the
    // body. The drain clears this before each body resume.
    bool ag_did_await;

    // Initial generator call state. The initial-call path in vm_calls sets these
    // before eagerly running the frame, and the GEN_START handler clears them.
    // They stay non-null while a generator body runs its parameter
    // initialization, up to the first GEN_START.
    GeneratorState* gen_initial_gs;     /// GeneratorState pre-allocated for this call
    void*           gen_initial_obj;    /// HObject* of the generator object being initialized
    TVal*           gen_initial_retval; /// Where the generator object goes in the caller's frame

    // Stack for generator functions whose parameter initialization calls other
    // generator functions, such as `*outer([[,] = innerGen()])`. Each entry saves
    // the outer gen_initial_* state before an inner call overwrites it, and
    // GEN_START pops one entry per generator finishing its initial-call phase.
    GeneratorState*[8] gen_init_stack_gs;
    void*[8]           gen_init_stack_obj;
    TVal*[8]           gen_init_stack_retval;
    uint               gen_init_stack_depth;

    // Symbol.for and Symbol.keyFor registry, as two parallel arrays.
    HString** symbol_registry_keys;
    HString** symbol_registry_syms;
    uint      symbol_registry_count;
    uint      symbol_registry_cap;


    void*     env_freelist;     /// EnvRecord* freelist, chained through .parent
    void*     env_pool_blocks;  /// EnvPoolBlock* list, walked at cleanup

    // Environment pool accounting. Environments are never reclaimed in normal
    // execution, so live_cells tracks every record created since reset rather
    // than the reachable set; block_count and bytes_reserved measure what the
    // pool holds back from the allocator. After reclamation, a bounded live scope
    // graph must have bounded live_cells and bytes_reserved after a quiescent GC.
    uint      env_alloc_count;      /// Total records handed out since reset
    uint      env_live_cells;       /// Records allocated and not yet returned
    uint      env_block_count;      /// Pool blocks currently reserved
    usz       env_bytes_reserved;   /// Bytes held by env_pool_blocks
    usz       env_peak_bytes_reserved; /// High-water mark for env_bytes_reserved
    // Current environment-marking epoch, flipped at the start of each accepted
    // collection. A cell whose EnvRecord.flags.mark_epoch equals this value was
    // traced by the current cycle.
    bool      env_mark_epoch;
    // Stack of native scoped environment roots. Each link protects one
    // EnvRecord held only in a C3 local; the GC traces it as a root.
    EnvRoot*  env_roots;
    ObjectRoot* object_roots;
    ValueRoot* value_roots;
    // Countdown of environment allocations until the next collection request.
    // Decremented per allocation (a freelist hit still creates potential
    // garbage); expiry sets gc_pending. Reset after each completed cycle.
    long      env_alloc_budget;

    // Every CompiledFunction the compiler allocates. Freed in Heap.destroy.
    void**    compiled_funcs;
    uint      compiled_func_cap;
    uint      compiled_func_count;

    // Registered GC roots: HeapHeader* that are always reachable. Every
    // module env's bindings object registers here, so whole-library import
    // graphs (60+ modules) run past any fixed size; a capped array silently
    // dropped registrations and the sweep collected live module envs.
    Vec{void*} gc_roots;

    GeneratorState* generator_states;

    // The C ABI's value registry is a plain array rather than an HObject, so
    // the mark phase cannot reach it transitively. capi_mark, when set, is
    // called with capi_roots during mark_roots to mark every host-held value.
    void*               capi_roots;

    // The C ABI Runtime that owns this heap, or null when the heap was not
    // created through the embedding core. A host function receives a call context, which
    // carries a heap, so this is how it reaches its runtime without a global
    // naming "the one runtime". Distinct from capi_roots, which happens to hold
    // the same pointer but means "what the GC should walk for host-held values".
    void*               capi_runtime;
    CapiMarkFn          capi_mark;
    CapiMarkSliceFn     capi_mark_slice;

    bool                jit_enabled @if($feat(SLJIT));
    bool                jit_stress @if($feat(SLJIT));
    jit::JitStats       jit_stats @if($feat(SLJIT));
    // The constant key of the store site whose native miss path is running,
    // for vm::jit_put_site: a site whose cache never filled has no key of its own.
    void*               jit_site_key @if($feat(SLJIT));
    jit::OptPolicy      opt @if($feat(SLJIT));

    // Only this field is shared with watchdog threads. All accesses are atomic;
    // the host keeps the heap alive until every watchdog has stopped.
    uint                interrupt_requested;
    // Poll callbacks run on the engine thread and must not re-enter JS.
    void*               capi_interrupt_fn;
    void*               capi_interrupt_opaque;
    uint                interrupt_budget;
    // Set when interrupt_budget runs down to zero; the switch site clears it
    // and calls the handler. The threaded burst charges the budget too and
    // bails on this flag, so back-edges consumed inside a burst still reach
    // the poll without underflowing (charge resets the budget at zero).
    bool                interrupt_due;
    // The resident-memory budget in bytes, checked after each GC cycle;
    // 0 disables it. Defaults to MEM_LIMIT_PERCENT of physical memory.
    ulong               mem_limit;
    // Object allocations left before alloc_object checks the limit. A heap
    // whose objects all stay live spaces its GC cycles out geometrically, so
    // the per-cycle check alone would let it double past the limit.
    uint                mem_check_budget;
    // Set while an "interrupted" error is unwinding. vm_throw_value skips
    // catch catchers while it is set, so script cannot swallow the abort;
    // finally blocks still run. Cleared only at the host boundary when the
    // BK_ERR_INTERRUPT status is handed out.
    bool                uncatchable_throw;
    // Byte accounting (gc_control.c3). With `accounting`, the allocator
    // fields hold the wrappers and these hold the embedder's callbacks.
    bool                accounting;
    bool                heap_limit_hit;
    AllocFunc           user_alloc;
    ReallocFunc         user_realloc;
    FreeFunc            user_free;
    void*               user_udata;
    ulong               heap_bytes;
    ulong               heap_limit;
    // Counts the pool pages into heap_bytes; installed on every pool when
    // accounting is on.
    pagepool::PageMeter page_meter;
    // heap_bytes past which a full collection is requested before the limit.
    ulong               heap_limit_gc_at;
    long                external_bytes;
    uint                gc_cycles;
    // Nesting depth of bk_gc_inhibit; a collection requested meanwhile waits.
    uint                gc_inhibit;
    bool                gc_inhibited_request;

    // Valstack window the GC scans for roots. valstack_base is refreshed on VM
    // create and resize. valstack_top_ptr points at vm.valstack_top so the GC
    // reads the live value and push/pop need no synchronization.
    //
    // [valstack_base, valstack_limit) is the current register segment: a slot
    // in it never holds a string count (see Heap.in_register_segment), and the
    // VM keeps both bounds in step everywhere vm.valstack changes.
    TVal*      valstack_base;
    TVal*      valstack_limit;
    TVal**     valstack_top_ptr;

    // GC re-entrancy guard
    bool                gc_running;

    // VM callbacks, all set by vm_create.
    VmCallHandlerFn     call_handler_fn;
    VmCallFn            call_fn;
    VmConstructFn       construct_fn;
    // Proxy trap bridges and the owning VM. See ProxyGetFn and ProxyHasFn.
    ProxyGetFn          proxy_get_fn;
    ForceDeferredNsFn   force_deferred_ns_fn;
    ProxyHasFn          proxy_has_fn;
    void*               vm_ptr;
    // Marks activation-record env bindings during GC.
    MarkActivationsFn   mark_activations_fn;
    MarkActivationsSliceFn mark_activations_slice_fn;
    MarkActivationsFn   scan_activation_slots_fn;  /// Frame scan for Heap.zct_flush
    // Marks or frees a suspended generator's Catcher chain. See CatcherChainFn.
    CatcherChainFn      catcher_chain_fn;

    // Well-known symbols. Each is created on first use and rooted by its field.
    HString*            iterator_symbol;
    HString*            tostringtag_symbol;
    HString*            toprimitive_symbol;
    HString*            concatspreadable_symbol;
    HString*            hasinstance_symbol;
    HString*            match_symbol;
    HString*            search_symbol;
    HString*            replace_symbol;
    HString*            split_symbol;
    HString*            species_symbol;
    HString*            unscopables_symbol;
    HString*            matchall_symbol;
    HString*            asynciterator_symbol;
    HString*            dispose_symbol;
    HString*            asyncdispose_symbol;

    // Resolves downstream promises once a microtask handler finishes. Set by builtins init.
    MicrotaskAfterFn    microtask_after_fn;

    // Microtask queue, filled by promise_trigger_reactions and drained after
    // each top-level script execution and after vm_call_fn_impl returns. Every
    // entry occupies 3 TVal slots: handler, arg, and the downstream promise to
    // resolve with the handler's return value, undefined, or a boolean for a terminal host job.
    // Jobs [microtask_head, microtask_count) are pending; the drain releases the
    // slots before the head, and a full queue slides the pending jobs down.
    TVal*     microtask_queue;
    uint      microtask_head;
    uint      microtask_count;
    uint      microtask_capacity;
    bool      microtask_draining;  // re-entrancy guard
    bool      host_managed_jobs;
    bool      host_job_error; // terminal host callback threw at the last checkpoint

    // Promises rejected with [[PromiseIsHandled]] still false. Recording one
    // here is provisional: a handler attached later in the same tick clears its
    // is_handled flag and the entry is skipped, which is why the decision can
    // only be made once the drain has run to completion.
    //
    // Entries are TVals so the GC marks them and so the list holds a reference,
    // keeping a rejected promise nobody else references alive long enough to be
    // reported.
    TVal*                unhandled_rejections;
    uint                 unhandled_count;
    uint                 unhandled_capacity;
    bool                 reporting_rejections;
    // Synchronous reject/handle transitions for the host event loop.
    PromiseRejectionFn   promise_rejection_fn;
    void*                promise_rejection_udata;
    // End-of-drain reporting used by the CLI.
    RejectionTrackerFn   rejection_tracker_fn;
    void*                rejection_tracker_udata;

    // Shapes (hidden classes) backing the inline caches.
    hobject::Shape**    shapes;    // each element points to one shape allocation
    uint                shape_count;
    uint                shape_capacity;
    // The validity of every variable inline cache, which stores the value it saw
    // and compares it instead of loading the generation of each shape it names.
    // It advances when retired shape ids become reusable (purge_retired_shapes),
    // when a bound object's values move (HObject.layout_moved), and before eval
    // adds a binding (invalidate_var_ic_entries).
    uint                shape_recycle_epoch;
    // The generation of the variable caches' store fast paths (VarICEntry.store_gen): a watch on a
    // binding such a cache may name advances it (jit::opt_watch_disarm_stores) instead of clearing
    // the caches that store there, which then renew on their next store. Never zero.
    char                var_store_gen;
    // Advanced only by mutations to prototype objects observed by read caches.
    ulong               prototype_epoch;
    // The collection, counted from one, whose sweep has moved the epoch for the observed objects it frees.
    uint                observed_death_cycle;
    // Advanced when an object optimized code holds as a constant dies (GcBits.folded), before its
    // address can name another object.
    uint                folded_epoch;
    // Set when a variable inline cache is filled, cleared when
    // invalidate_var_ic_entries retires them all, so the declarations an eval
    // makes back to back advance the epoch once.
    bool                var_ic_filled;
    // Head of the reclaimed-slot list, or SHAPE_FREE_END when empty. A slot
    // here held a private shape whose object died, or a transition shape the
    // shape sweep found unused, so it has no live referent. The link is
    // threaded through the shapes array itself: a free slot holds
    // SHAPE_FREE_TAG | next_free cast to a pointer.
    uint                shape_free_head;
    // Slots released since the last purge_retired_shapes, linked the same way.
    // A property cache entry may still name one, so the id is not reused
    // until the purge has cleared those entries.
    uint                shape_retired_head;
    uint                shape_retired_count;
    // Retired slots that make the next purge due: a purge reads every cache
    // entry, so it waits for a share of that many.
    uint                shape_purge_due;
    // Transition count at which the next major cycle sweeps unused shapes.
    uint                shape_sweep_at;
    // Source of shape generations. A generation is a value taken from this
    // clock, so a recycled id never re-presents an (id, generation) pair that a
    // live inline cache still matches, nor does a storage move.
    uint                shape_gen_clock;
    // Generation the next shape stored in the just-allocated slot starts at:
    // zero for a slot never used before, a fresh clock value for a recycled one.
    // Set by alloc_shape_slot.
    uint                shape_reuse_gen;

    // Counter making generated symbol descriptions unique within this heap.
    // Symbols are per-heap, so this is too: a process-wide counter would let
    // one runtime's allocations shift another's symbol names.
    uint                symbol_counter;

    // Set for the duration of destroy() and reset(), which free every object
    // directly. Object teardown reads it to skip its string decref loop:
    // releasing strings while the teardown runs would corrupt the string table
    // it is walking, and every string is about to be freed regardless.
    bool                tearing_down;

    // Maps (parent_shape_id, key_pointer) to child_shape_id, so objects that add
    // properties in the same order share one Shape.
    TransitionEntry*    trans_table;
    uint                trans_mask;   // the table holds mask+1 entries
    uint                trans_count;
    // The root shapes (Heap.root_shape), by class for a class word with no exotic bit, else in
    // `exotic_roots`; 0 for none yet. They are pinned.
    uint[64]            class_roots;
    ShapeRootEntry[ROOT_EXOTIC_MAX] exotic_roots;
    uint                exotic_root_count;

    // Megamorphic property cache mapping (shape_id, key) to (proto, prop_idx,
    // value), shared by all call sites to skip repeated prototype-chain walks.
    // A lossy single-slot hash table: a collision evicts the old entry. It is
    // allocated separately to keep the hot Heap struct small.
    hobject::MegamorphicEntry* mega_cache;

    // (prototype, key) pairs proven absent along the whole prototype chain,
    // valid while prototype_epoch has not moved: absent-property stores whose
    // receivers share one shape but not one prototype (a base constructor
    // run for many subclasses) pass the chain test through it. Allocated
    // apart from the Heap struct like mega_cache.
    hobject::AbsentChainEntry* absent_cache;

    // Pinned HString* for the integer keys 0 to 255, filled in on first use.
    // Pinning (HeapHeader.set_pinned) keeps them alive through RC and GC sweep
    // and makes incref and decref no-ops.
    HString*[256] small_int_strs;

    // Pinned one-unit Latin-1 strings, interned lazily for character-producing
    // operations that repeatedly request the same code unit (Heap.unit_str).
    HString*[UNIT_STR_CACHE_SIZE] unit_strs;

    // Pooled HObject headers, avoiding a malloc per object. The size classes
    // match alloc_size_for_class():
    //   plain: classes with no payload of their own, so no HObjectExtra
    //   array: ARGUMENTS and collection payloads
    //   dense array: ARRAY header and length, without inline named slots
    //   inline arrays: exact blocks for each short literal capacity
    //   gs:    GETTER_SETTER accessor cells, which have no inline props
    //   small: every class whose payload fits the promise payload, from the
    //          boxed primitives up through ARRAYBUFFER and PROMISE
    //   func:  FUNCTION and PROXY, sized for the function payload
    //   big:   the two payloads that exceed the small block: ITERATOR_HELPER
    //          and the Temporal classes
    long gc_trace_allocs;
    pagepool::ObjectPool obj_pool_plain;
    pagepool::ObjectPool obj_pool_compact;
    pagepool::ObjectPool[hobject::SHAPED_INLINE_POOL_COUNT] obj_pool_shaped;
    pagepool::ObjectPool obj_pool_array;
    pagepool::ObjectPool obj_pool_dense_array;
    pagepool::ObjectPool[hobject::ARRAY_INLINE_MAX_CAPACITY] obj_pool_inline_arrays;
    pagepool::ObjectPool obj_pool_gs;
    pagepool::ObjectPool obj_pool_small;
    pagepool::ObjectPool obj_pool_func;
    pagepool::ObjectPool obj_pool_big;
    // The object pools above, in one table for the sweep's cursor.
    pagepool::ObjectPool*[OBJ_POOL_COUNT] obj_pools;

    // One PagePool per POOL_CLASS_SIZES entry, shared by property blocks
    // and string bodies. Both are small, high-churn allocations; keeping them
    // inside page-granular pool pages removes the per-block malloc header and
    // the arena fragmentation that repeated grow/free of prop blocks leaves
    // behind. pool_alloc/pool_free select the class, so no block stores one.
    pagepool::PagePool[POOL_CLASS_COUNT] small_pools;

    // Module host hooks and source definitions are runtime configuration.
    void*       module_hooks;       // ModuleHostHooks*, the pluggable host callbacks
    // Host-defined module sources (esm::DefinedModule array), consulted before
    // the filesystem when a specifier is resolved and read.
    void*       defined_modules;
    uint        defined_module_count;
    uint        defined_module_cap;

    // Parked Atomics.waitAsync waiters: one slot per pending Promise, with
    // free slots left in place. Entries act as GC roots. The slots are indexed
    // by the waiter table's nodes, so a settled slot is reused, not compacted.
    AtomicsWaiter* async_waiters;
    uint      async_waiter_count;      // high-water mark of used slots
    uint      async_waiter_capacity;
    // This agent's mailbox (agent::Port*), created the first time the heap
    // waits on shared memory. Null for a heap that never does, which is what
    // keeps the drain loop's poll to a single comparison.
    void*          agent_port;
    AgentPollFn    agent_poll_fn;
    // AgentCanSuspend(): when set, Atomics.wait throws instead of blocking.
    bool           agent_no_block;
    // Host hook for the job queue turning non-empty: fn(runtime, opaque).
    JobHookFn      job_hook;
    void*          job_hook_runtime;
    void*          job_hook_opaque;
    // builtins::HostExoticOps, installed by the C API; serves proxies whose
    // host_hooks is set.
    void*          host_exotic_ops;
    // Results of the last host exotic hook (value, getter, setter), owned
    // until the next hook call like a call_fn result.
    TVal[3]        host_exotic_hold;
    // Dynamic import jobs waiting on asynchronous host module loads, newest
    // first, linked through a hidden slot of each job.
    HObject*       module_waiters;
}

alias JobHookFn = fn void(void* runtime, void* opaque);

// ============================================================================
// Built-in string cache, pre-interned at heap creation
// ============================================================================

// Indices into Heap.strs[] for frequently-used interned strings.
// Eliminates repeated hash+lookup for these strings on every property
// access, typeof, and error path.
enum BuiltinStr : uint {
    UNDEFINED,   // "undefined"
    OBJECT,      // "object"
    BOOLEAN,     // "boolean"
    NUMBER,      // "number"
    STRING,      // "string"
    FUNCTION,    // "function"
    TRUE,        // "true"
    FALSE,       // "false"
    NULL_STR,    // "null"
    MESSAGE,     // "message"
    PROTOTYPE,   // "prototype"
    CONSTRUCTOR, // "constructor"
    LENGTH,      // "length"
    VALUE,       // "value"
    DONE,        // "done"
    ARGUMENTS,   // "arguments"
    SYMBOL,      // "symbol"
    NAME,        // "name"
    EMPTY,       // ""
    NAN_STR,     // "NaN"
    POSITIVE_INFINITY, // "Infinity"
    NEGATIVE_INFINITY, // "-Infinity"
    TO_STRING,   // "toString"
    VALUE_OF,    // "valueOf"
    OBJECT_OBJECT, // "[object Object]"
    FUNCTION_STR,  // "[function]"
    STACK,         // "stack"
    CALLEE,        // "callee"
    BIGINT,        // "bigint"
    // Keys the RegExp builtins rebuild on every exec, match, replace and split.
    LAST_INDEX,    // "lastIndex"
    EXEC,          // "exec"
    INDEX,         // "index"
    INPUT,         // "input"
    GROUPS,        // "groups"
    SOURCE,        // "source"
    FLAGS,         // "flags"
    GLOBAL,        // "global"
    IGNORE_CASE,   // "ignoreCase"
    MULTILINE,     // "multiline"
    DOT_ALL,       // "dotAll"
    UNICODE,       // "unicode"
    UNICODE_SETS,  // "unicodeSets"
    STICKY,        // "sticky"
    HAS_INDICES,   // "hasIndices"
    INDICES,       // "indices"
    // The iterator protocol's method names, read on every step.
    NEXT,          // "next"
    RETURN,        // "return"
    THROW,         // "throw"
    // Promise reaction records and the Promise Resolution Procedure.
    ON_FULFILLED,  // "onFulfilled"
    ON_REJECTED,   // "onRejected"
    DOWNSTREAM,    // "downstream"
    THEN,          // "then"
    RESOLVE,       // "resolve"
    REJECT,        // "reject"
    // Hidden slots: interned as hidden symbols, so no script string can equal
    // one. `CAP_RESOLVE` is the first, and every entry after it is hidden.
    CAP_RESOLVE,      // "cap_resolve_tv"
    CAP_REJECT,       // "cap_reject_tv"
    CAP_PROMISE,      // "cap_promise_tv"
    REACTION_NEXT,    // "promise_reaction_next"
    HIDDEN_PROMISE,   // "promise"
    CAP_CELL,         // "cap_cell"
    ALREADY_RESOLVED, // "alreadyResolved"
    HOST_FN_DATA,     // "host_fn_data"
}

// The literal for each `BuiltinStr`, in enum order. `init_builtin_strs`
// interns entry `i` into `Heap.strs[i]`, so the two must stay aligned.
const String[] BUILTIN_STR_LITERALS = {
    "undefined", "object", "boolean", "number", "string", "function",
    "true", "false", "null", "message", "prototype", "constructor",
    "length", "value", "done", "arguments", "symbol", "name", "",
    "NaN", "Infinity", "-Infinity",
    "toString", "valueOf", "[object Object]", "[function]",
    "stack", "callee", "bigint",
    "lastIndex", "exec", "index", "input", "groups",
    "source", "flags", "global", "ignoreCase", "multiline", "dotAll",
    "unicode", "unicodeSets", "sticky", "hasIndices", "indices",
    "next", "return", "throw",
    "onFulfilled", "onRejected", "downstream",
    "then", "resolve", "reject",
    "cap_resolve_tv", "cap_reject_tv", "cap_promise_tv",
    "promise_reaction_next", "promise", "cap_cell", "alreadyResolved",
    "host_fn_data",
};

$assert BUILTIN_STR_LITERALS.len == BuiltinStr::len :
    "BUILTIN_STR_LITERALS must have one literal per BuiltinStr, in enum order";
$assert BUILTIN_STR_LITERALS.len <= STRS_CACHE_SIZE : "Heap.strs is too small for BUILTIN_STR_LITERALS";

// ============================================================================
// Default allocator functions
// ============================================================================
//
// heap::create installs these when passed null callbacks. They keep the
// (void* udata, ...) function-pointer shape so embedders can supply their own
// malloc/realloc/free, and route through the C3 thread allocator `mem`, which
// defaults to the libc-backed LIBC_ALLOCATOR. The `_try ?? null` form returns
// null on OOM, which the heap's GC-retry paths rely on; bare mem::malloc panics.

fn void* default_alloc(void* udata, usz size) {
    if (size == 0) { return null; }
    return alloc::malloc_try(mem, (sz)size) ?? null;
}

fn void* default_realloc(void* udata, void* ptr, usz size) {
    if (size == 0) {
        mem::free(ptr);
        return null;
    }
    return alloc::realloc_try(mem, ptr, (sz)size) ?? null;
}

fn void default_free(void* udata, void* ptr) {
    mem::free(ptr);
}

extern fn ulong boomkat_rss_bytes();
extern fn ulong boomkat_total_memory();

const ulong MEM_LIMIT_PERCENT = 80;

// MEM_LIMIT_PERCENT of physical memory, or 0 (no limit) where the platform
// cannot report its size.
fn ulong default_mem_limit() => boomkat_total_memory() / 100 * MEM_LIMIT_PERCENT;

// Blocks this large check the memory limit before they are allocated: one
// doubling array store can otherwise carry the process far past the limit
// between two GC cycles. A copy of that size dwarfs the RSS read.
const usz MEM_LIMIT_LARGE_BLOCK = 1 << 20;
const uint MEM_CHECK_INTERVAL = 1 << 16;

// Call the fatal handler when resident memory plus `incoming` bytes passes
// the limit.
fn void Heap.check_mem_limit(&self, usz incoming) {
    if (self.mem_limit != 0 && boomkat_rss_bytes() + incoming > self.mem_limit) {
        self.fatal("memory limit exceeded");
    }
}

// Hand an unrecoverable error to the fatal handler with the opaque the host
// registered, which accounting moves out of heap_udata.
fn void Heap.fatal(&self, char* msg) {
    self.fatal_func(self.accounting ? self.user_udata : self.heap_udata, msg);
}

fn void default_fatal(void* udata, char* msg) {
    io::eprintfn("BOOMKAT FATAL: %s", (ZString)msg);
    abort("boomkat fatal error");
}

// ============================================================================
// Scanned-state allocation
// ============================================================================

// Allocate a zeroed node for state the collector walks: a try handler's saved
// values, a for-in enumeration, a suspended generator's registers.
//
// C3 zero-initialises a declared struct value, but this heap hands back raw
// allocator memory, so a recycled block arrives holding the previous owner's
// bytes. A TVal field no writer has reached yet would then be scanned as a live
// pointer, and the marker stamps the reachable bit into whatever now lives at
// that address. A zeroed field is a double, which the mark phase ignores, so an
// uninitialised field costs a missing root rather than a corrupt heap.
macro void* alloc_scanned($Type, Heap* h) {
    void* raw = h.alloc_func(h.heap_udata, (usz)$Type::size);
    if (raw == null) { return null; }
    mem::clear(raw, (sz)((usz)$Type::size));
    return raw;
}

// Same, for a struct whose every field is written before the marker can reach
// it. A SCAN_POISON build fills the block with the poison TVal instead of
// zeroing, so a field a later edit forgets to write is reported at the marking
// site rather than silently read as `undefined`. Structs that rely on zero to
// mean "unset" (a suspended generator's delegation state, its this_binding)
// must keep using alloc_scanned: poison there is a false positive, not a
// finding.
macro void* alloc_scanned_checked($Type, Heap* h) {
    void* raw = alloc_scanned($Type, h);
    if (raw == null) { return null; }
    $if $feat(SCAN_POISON):
        h.poison_block(raw, (usz)$Type::size);
    $endif
    return raw;
}

// Free scanned state, poisoning its bytes first so a recycled block cannot hand
// the next owner a plausible-looking TVal. The fill is SCAN_POISON-only; every
// other build relies on alloc_scanned zeroing the block instead.
fn void Heap.free_scanned(&self, void* ptr, usz bytes) {
    self.gc_before_scanned_free(ptr);
    if (ptr == null) { return; }
    $if $feat(SCAN_POISON):
        self.poison_block(ptr, bytes);
    $endif
    self.free_func(self.heap_udata, ptr);
}

fn GeneratorState* Heap.alloc_generator_state(&self) {
    GeneratorState* gs = (GeneratorState*)alloc_scanned(GeneratorState, self);
    if (gs == null) return null;
    self.account_auxiliary_allocation(GeneratorState::size);
    gs.gc_mark_epoch = self.gc_phase == GcPhase.MARK
                     ? !self.gc_mark_epoch : self.gc_mark_epoch;
    gs.gc_next = self.generator_states;
    if (self.generator_states != null) self.generator_states.gc_prev = gs;
    self.generator_states = gs;
    return gs;
}

fn void Heap.free_generator_state(&self, GeneratorState* gs) {
    assert(!gs.gc_gray_queued || self.tearing_down);
    if (self.gc_root_generator_cursor == gs) self.gc_root_generator_cursor = gs.gc_next;
    if (gs.gc_prev != null) {
        gs.gc_prev.gc_next = gs.gc_next;
    } else {
        self.generator_states = gs.gc_next;
    }
    if (gs.gc_next != null) gs.gc_next.gc_prev = gs.gc_prev;
    self.free_scanned((void*)gs, (usz)GeneratorState::size);
}

// Overwrite `bytes` at `ptr` with the poison TVal, zeroing any tail too short to
// hold one. Only SCAN_POISON builds call this.
fn void Heap.poison_block(&self, void* ptr, usz bytes) @feat(SCAN_POISON) {
    TVal* slot = (TVal*)ptr;
    usz whole = bytes / TVal::size;
    for (usz i = 0; i < whole; i++) { slot[i].set_poison(); }
    usz tail = bytes % TVal::size;
    if (tail != 0) { mem::clear((char*)ptr + whole * TVal::size, (sz)tail); }
}

// ============================================================================
// Heap creation / destruction
// ============================================================================

/**
 * Allocate and initialise a Heap.
 *
 * A null allocator callback falls back to the libc default above. Returns a
 * fault if allocation fails.
 */
fn Heap*? create(
    AllocFunc    a,
    ReallocFunc  r,
    FreeFunc     f,
    void*        udata,
    FatalFunc    fatal,
    ulong        heap_limit = 0
) {
    // Resolve defaults
    AllocFunc   afn   = a     != null ? a     : &default_alloc;
    ReallocFunc rfn   = r     != null ? r     : &default_realloc;
    FreeFunc    ffn   = f     != null ? f     : &default_free;
    FatalFunc   fatfn = fatal != null ? fatal : &default_fatal;

    // Allocate the Heap struct itself through the chosen allocator
    void* raw = afn(udata, Heap::size);
    if (raw == null) {
        return HEAP_ALLOC_FAULT~;
    }

    Heap* h = (Heap*)raw;

    // Zero-fill the whole struct
    mem::clear(raw, (sz)(Heap::size));

    // Store allocator pointers
    h.alloc_func   = afn;
    h.realloc_func = rfn;
    h.free_func    = ffn;
    h.heap_udata   = udata;
    h.fatal_func   = fatfn;
    h.heap_limit   = HEAP_UNLIMITED;
    if (heap_limit != 0) h.enable_accounting(heap_limit);

    // GC tunables
    h.gc_trigger_counter    = GC_INITIAL_TRIGGER;
    h.gc_pending            = false;
    h.gc_quiescent_pending  = false;
    h.zct_threshold         = ZCT_MIN_THRESHOLD;
    h.zct_bytes_threshold   = ZCT_BYTES_THRESHOLD;
    h.bwd_gc_budget         = BWD_GC_INTERVAL;
    h.gc_call_budget        = GC_CALL_INTERVAL;
    h.env_alloc_budget      = 1024;
    mem::@atomic_store(h.interrupt_requested, 0u);
    h.capi_interrupt_fn     = null;
    h.capi_interrupt_opaque = null;
    h.interrupt_budget      = INTERRUPT_BUDGET_INIT;
    h.mem_limit             = default_mem_limit();
    h.mem_check_budget      = MEM_CHECK_INTERVAL;
    h.interrupt_due         = false;
    h.uncatchable_throw     = false;
    h.native_frame_depth    = 0;
    h.host_fns              = null;
    h.host_fn_count         = 0;
    h.host_fn_capacity      = 0;
    h.host_classes          = null;
    h.host_exotic_ops       = null;
    h.module_waiters        = null;
    h.host_class_count      = 0;
    h.host_class_capacity   = 0;
    h.deferred_finals       = null;
    h.deferred_final_count  = 0;
    h.deferred_final_capacity = 0;
    h.weak_entries          = null;
    h.weak_count            = 0;
    h.weak_capacity         = 0;
    h.weak_free             = WEAK_NONE;
    h.weak_index            = {};
    h.external_buffers      = null;
    h.external_buffer_count = 0;
    h.external_buffer_capacity = 0;
    h.external_buffer_free  = EXTERNAL_NONE;
    h.addon_handles         = null;
    h.addon_handle_count    = 0;
    h.addon_handle_capacity = 0;
    h.promoted_builtins     = null;
    h.promoted_builtin_capacity = 0;
    h.host_scopes           = null;
    h.host_vals             = null;
    h.host_vals_len         = 0;
    h.host_vals_capacity    = 0;
    h.host_scope_depth      = 0;
    h.host_scope_capacity   = 0;
    h.host_scope_generation = 0;

    h.gray_count     = 0;

    // xorshift32 requires a non-zero seed.
    h.rnd_state = 0xDEAD_BEEF;

    // Fixed for the heap's lifetime.
    h.hash_seed = h.rnd_state;

    // Allocate the initial string table
    usz tbl_bytes = str_table_bytes(INITIAL_STR_TABLE_SIZE);
    void* tbl_raw = h.alloc_func(h.heap_udata, tbl_bytes);
    if (tbl_raw == null) {
        ffn(udata, raw);
        return HEAP_ALLOC_FAULT~;
    }
    mem::clear(tbl_raw, (sz)(tbl_bytes));

    h.str_table      = (HString**)tbl_raw;
    h.str_table_size = INITIAL_STR_TABLE_SIZE;
    h.str_table_used = 0;
    h.str_table_tombstones = 0;

    // The pools must exist before the first string does: pre-interning the
    // well-known strings below allocates through the size-class pools.
    h.init_pools();

    // Pre-intern well-known strings
    h.init_builtin_strs();

    // Initialize shape system
    h.init_shapes();

    // Allocated apart from the Heap struct to keep that struct compact.
    h.mega_cache = (hobject::MegamorphicEntry*)alloc::malloc_try(mem, (sz)(MEGA_CACHE_SIZE * hobject::MegamorphicEntry::size)) ?? null;
    if (h.mega_cache != null) {
        mem::clear(h.mega_cache, (sz)(MEGA_CACHE_SIZE * hobject::MegamorphicEntry::size));
    }

    h.absent_cache = (hobject::AbsentChainEntry*)alloc::malloc_try(mem, (sz)(ABSENT_CACHE_SIZE * hobject::AbsentChainEntry::size)) ?? null;
    if (h.absent_cache != null) {
        mem::clear(h.absent_cache, (sz)(ABSENT_CACHE_SIZE * hobject::AbsentChainEntry::size));
    }

    // 16 entries of (handler, arg, downstream), so 48 TVal slots.
    h.microtask_capacity = 16;
    h.microtask_queue = (TVal*)h.alloc_func(h.heap_udata, TVal::size * 48);
    if (h.microtask_queue != null) {
        mem::clear(h.microtask_queue, (sz)(TVal::size * 48));
    }
    h.microtask_count = 0;
    h.microtask_draining = false;
    // Allocated on the first unhandled rejection: most programs never have one.
    h.unhandled_rejections    = null;
    h.unhandled_count         = 0;
    h.unhandled_capacity      = 0;
    h.promise_rejection_fn    = null;
    h.promise_rejection_udata = null;
    h.rejection_tracker_fn    = null;
    h.rejection_tracker_udata = null;
    h.async_waiters = null;
    h.async_waiter_count = 0;
    h.async_waiter_capacity = 0;
    h.agent_port = null;
    h.job_hook = null;
    h.job_hook_runtime = null;
    h.job_hook_opaque = null;
    h.agent_poll_fn = null;
    h.agent_no_block = false;

    return h;
}

// The pre-interned, pinned HString for a builtin literal. Using this instead of
// re-interning the literal skips a hash and a string-table probe, and yields the
// same pointer the table holds, so pointer-identity equality is unaffected.
fn HString* Heap.str(&self, BuiltinStr which) @inline {
    return (HString*)self.strs[which.ordinal];
}

// Pre-intern frequently-used strings into Heap.strs[], once at heap creation.
// Each string is allocated only if the table does not already hold it, so
// repeat calls are harmless.
fn void Heap.init_builtin_strs(&self) {
    foreach (i, lit : BUILTIN_STR_LITERALS) {
        HString* s = i >= (sz)BuiltinStr.CAP_RESOLVE.ordinal
            ? self.str_intern_hidden((char[])lit) : self.str_intern((char[])lit);
        self.strs[i] = s;
        // Pinning keeps these alive through refcounting and sweep, and makes
        // every incref and decref against them a no-op. See HeapHeader.set_pinned.
        if (s != null) { ((HeapHeader*)s).set_pinned(); }
    }
}

// Convert an integer to an interned HString*. Values from 0 to 255 come from
// the small-integer cache; anything else is formatted and interned.
//
// As with Heap.str_intern, the result is a borrowed reference: use it directly
// as a property key, or incref it to anchor it in a TVal or register. Cached
// entries are pinned like the builtin strings above, so incref and decref
// against them do nothing and they never need releasing.
fn HString* Heap.int_to_hstring(&self, long val) {
    if (val >= 0 && val <= 255) {
        usz idx = (usz)val;
        if (self.small_int_strs[idx] != null) {
            return self.small_int_strs[idx];
        }
        char[4] buf;
        int len = hstring::int_to_buf(val, &buf, 4);
        if (len <= 0) return null;
        HString* s = self.str_intern(buf[:len]);
        if (s == null) return null;
        ((HeapHeader*)s).set_pinned();
        self.small_int_strs[idx] = s;
        return s;
    }
    char[24] buf;
    int len = hstring::int_to_buf(val, &buf, 24);
    if (len <= 0) return null;
    return self.str_intern(buf[:len]);
}

// The interned string of an integer when one exists, without creating it. A
// property key is always interned, so a key that was never interned cannot
// name a property, and a probe for it need not intern it.
fn HString* Heap.find_int_hstring(&self, long val) {
    if (val >= 0 && val <= 255 && self.small_int_strs[(usz)val] != null) return self.small_int_strs[(usz)val];
    char[24] buf;
    int len = hstring::int_to_buf(val, &buf, 24);
    if (len <= 0) return null;
    Units digits = hstring::narrow_units(buf[:len]);
    return self.str_table_lookup(digits, self.hash_units(digits));
}

// ============================================================================
// Shape (hidden class) system
// ============================================================================

const uint SHAPE_INITIAL_CAP   = 64;
// The one value that is never a valid shape ID. It means "not a shape" in
// every context: no parent shape, no transition found, and no slot available.
// alloc_shape_slot() refuses to hand it out, so no live shape can equal it.
const uint SHAPE_NONE          = 0xFFFF_FFFF;
const uint SHAPE_TRANS_INITIAL = 16;   // must be a power of 2
const uint SHAPE_TRANS_LOAD    = 70;   // percent load that triggers a grow
// Property count from which an object on a shape no second object has reached
// moves to a dictionary shape. See transition_shape_new_flags.
const uint SHAPE_SOLITARY_MIN_PROPS = 64;
const uint SHAPE_COMPUTED_MIN_PROPS = 32;
// The shape sweep waits for at least this many transitions, then for the table
// to double past what the previous sweep kept, so a program whose shapes have
// settled never pays for one.
const uint SHAPE_SWEEP_MIN_TRANSITIONS = 4096;

// Set on a shapes[] entry that is a free-list link rather than a shape
// pointer. The top address bit is never set on a real allocation.
const uptr SHAPE_FREE_TAG      = (uptr)1 << (uptr)(uptr::size * 8 - 1);
// Marks the end of the free-slot list. Slot 0 holds the root shape, which is
// never freed, so it can stand for "no next".
const uint SHAPE_FREE_END       = 0;
// Released shape ids accumulate to this many before a purge makes them
// reusable, so one pass over the property caches recycles a batch.
const uint SHAPE_RETIRED_BATCH  = 256;

struct TransitionEntry {
    uint parent_id;
    hstring::StringRef key;
    uint shape_id;
    // Raw PropFlags byte this transition installs. It is part of the dedup key:
    // objects that reach the same parent and add the same key with the same
    // flags share a shape, while differing flags need their own shape so
    // readers see the right attributes.
    char flags;
}

fn void Heap.init_transition_table(&self) {
    self.trans_mask = SHAPE_TRANS_INITIAL - 1;
    self.trans_count = 0;
    usz bytes = (usz)SHAPE_TRANS_INITIAL * TransitionEntry::size;
    self.trans_table = (TransitionEntry*)self.alloc_func(self.heap_udata, bytes);
    mem::set(self.trans_table, 0xFF, (sz)(bytes));
}

fn uint hash_transition(uint parent_id, void* key, char flags) @inline {
    uint h = parent_id;
    h ^= (uint)((usz)key);
    h ^= (uint)flags;
    h = ((h >> 16) ^ h) * 0x45D9_F3B;
    h = ((h >> 16) ^ h) * 0x45D9_F3B;
    h = (h >> 16) ^ h;
    return h;
}

fn uint Heap.lookup_transition(&self, uint parent_id, void* key, char flags) {
    uint h = hash_transition(parent_id, key, flags);
    uint mask = self.trans_mask;
    uint slot = h & mask;
    TransitionEntry* table = self.trans_table;
    for (uint i = 0; i <= mask; i++) {
        TransitionEntry* e = &table[slot];
        if (e.parent_id == SHAPE_NONE) return SHAPE_NONE;
        if (e.parent_id == parent_id && e.key.borrow() == key && e.flags == flags) return e.shape_id;
        slot = (slot + 1) & mask;
    }
    return SHAPE_NONE;
}

macro bool shape_bit(ulong* bits, uint id) => (bits[id >> 6] & (1UL << (id & 63))) != 0;

// Rehash the transition table into `cap` slots. With `live` set, an entry whose
// child shape is unmarked there is dropped and its key released.
fn bool Heap.transition_table_rebuild(&self, uint cap, ulong* live) {
    usz bytes = (usz)cap * TransitionEntry::size;
    TransitionEntry* table = (TransitionEntry*)self.alloc_func(self.heap_udata, bytes);
    if (table == null) return false;
    mem::set(table, 0xFF, (sz)bytes);
    uint mask = cap - 1;
    for (uint i = 0; i <= self.trans_mask; i++) {
        TransitionEntry* e = &self.trans_table[i];
        if (e.parent_id == SHAPE_NONE) continue;
        if (live != null && !shape_bit(live, e.shape_id)) {
            e.key.release(self);
            continue;
        }
        uint slot = hash_transition(e.parent_id, e.key.borrow(), e.flags) & mask;
        while (table[slot].parent_id != SHAPE_NONE) slot = (slot + 1) & mask;
        table[slot] = *e;
    }
    self.free_func(self.heap_udata, self.trans_table);
    self.trans_table = table;
    self.trans_mask = mask;
    return true;
}

fn void Heap.insert_transition(&self, uint parent_id, void* key, char flags, uint shape_id) {
    if ((self.trans_count + 1) * 100 > (self.trans_mask + 1) * SHAPE_TRANS_LOAD) {
        self.transition_table_rebuild((self.trans_mask + 1) * 2, null);
    }
    uint h = hash_transition(parent_id, key, flags);
    uint mask = self.trans_mask;
    uint slot = h & mask;
    TransitionEntry* table = self.trans_table;
    while (table[slot].parent_id != SHAPE_NONE) slot = (slot + 1) & mask;
    table[slot].parent_id = parent_id;
    table[slot].key = hstring::string_ref((HString*)key);
    table[slot].flags = flags;
    table[slot].shape_id = shape_id;
    self.trans_count++;
}

struct ShapeRootEntry {
    uint class_word;
    uint shape_id;
}

// How many root shapes the class words with an exotic bit may have.
const uint ROOT_EXOTIC_MAX = 32;

// The root shapes go with the shape table; the one for ordinary objects is made up front, so
// NEWOBJ and inline allocation can read it (Heap.plain_root_shape).
fn void Heap.init_root_table(&self) {
    self.class_roots = {};
    self.exotic_roots = {};
    self.exotic_root_count = 0;
    self.root_shape(hobject::PLAIN_CLASS_WORD);
}

/**
 * The root shape of objects whose class word (hobject::root_class_word) is
 * `class_word`: a shape with no properties that every shape of such objects
 * descends from. An object at shape 0 that gains a property moves to a child of
 * this shape, never to a child of shape 0, so a nonzero shape names its
 * object's class. Built on first use; SHAPE_NONE when it cannot be.
 */
fn uint Heap.root_shape(&self, uint class_word) @inline {
    if ((class_word & ~(0x3Fu << 16)) == 0) {
        uint id = self.class_roots[class_word >> 16];
        if (id != 0) return id;
    }
    return self.find_root_shape(class_word);
}

fn uint Heap.find_root_shape(&self, uint class_word) @noinline {
    bool exotic = (class_word & ~(0x3Fu << 16)) != 0;
    if (exotic) {
        for (uint i = 0; i < self.exotic_root_count; i++) {
            if (self.exotic_roots[i].class_word == class_word) return self.exotic_roots[i].shape_id;
        }
        if (self.exotic_root_count == ROOT_EXOTIC_MAX) return SHAPE_NONE;
    }
    // Its parent id is shape 0, which keeps it out of the private shapes, whose parent is
    // PRIVATE_SHAPE_PARENT, and no shape but a root has shape 0 for a parent.
    hobject::Shape* sh = hobject::shape_create(0, 0, 0, null, self);
    if (sh == null) return SHAPE_NONE;
    sh.root_class = class_word;
    sh.rooted = true;
    sh.shared = true;
    // Allocation sites and compiled code name a root with no object on it.
    sh.pinned = true;
    uint id = self.alloc_shape_slot();
    if (id == SHAPE_NONE) {
        hobject::shape_free(sh, self);
        return SHAPE_NONE;
    }
    self.store_new_shape(id, sh);
    if (exotic) {
        self.exotic_roots[self.exotic_root_count++] = { .class_word = class_word, .shape_id = id };
    } else {
        self.class_roots[class_word >> 16] = id;
    }
    return id;
}

// The root shape of an ordinary object.
fn uint Heap.plain_root_shape(&self) @inline {
    return self.class_roots[hobject::ObjClass.OBJECT.ordinal];
}

// The root shape for `obj`'s class word.
fn uint Heap.object_root_shape(&self, HObject* obj) @inline {
    return self.root_shape(hobject::root_class_word(obj));
}

/**
 * The shape holding `shape_id`'s keys with their flags, in order, rooted at
 * `class_word`: `shape_id` itself when it already is. Slot indexes follow key
 * order, so an object moved to the result keeps its values where they are.
 * SHAPE_NONE when it cannot be built.
 */
fn uint Heap.replay_shape(&self, uint shape_id, uint class_word, uint dictionary_min = SHAPE_SOLITARY_MIN_PROPS) {
    hobject::Shape* src = self.get_shape(shape_id);
    if (src == null) return SHAPE_NONE;
    if (shape_id != 0 && src.rooted && src.root_class == class_word) return shape_id;
    uint id = self.root_shape(class_word);
    uint count = src.offset + src.own_count;
    if (id == SHAPE_NONE || count == 0) return id;
    usz bytes = (usz)count * (void*::size + hobject::PropFlags::size);
    void** keys = (void**)self.alloc_func(self.heap_udata, bytes);
    if (keys == null) return SHAPE_NONE;
    defer self.free_func(self.heap_udata, keys);
    hobject::PropFlags* flags = (hobject::PropFlags*)(keys + count);
    for (hobject::Shape* walk = src; walk != null; walk = walk.parent_shape) {
        hobject::ShapeProperty* sp = walk.props();
        for (uint j = 0; j < walk.own_count; j++) {
            keys[walk.offset + j] = sp[j].key.borrow();
            flags[walk.offset + j] = sp[j].flags;
        }
    }
    for (uint i = 0; i < count; i++) {
        uint next = self.transition_shape_new_flags(id, keys[i], flags[i], dictionary_min);
        if (next == SHAPE_NONE) {
            self.free_shape_slot(id);
            return SHAPE_NONE;
        }
        id = next;
    }
    return id;
}

fn void Heap.init_shapes(&self) {
    self.shape_capacity = SHAPE_INITIAL_CAP;
    self.shape_count    = 1;  // slot 0 holds the root shape
    self.fn_shape = 0;
    self.fn_bare_shape = 0;
    self.fn_proto_shape = 0;
    self.args_shapes = {};
    self.shape_recycle_epoch = 0;
    self.var_store_gen = 1;
    self.regexp_guard = {};
    self.regexp_pristine = false;
    self.regexp_poll = { &regexp_interrupt, self };
    self.regexp_call = { .caps = &self.regexp_caps, .interrupt = &self.regexp_poll };
    self.match_shape = 0;
    self.regexp_shape = 0;
    self.slice_cache = {};
    self.promise_species_guard = {};
    self.shape_free_head = SHAPE_FREE_END;
    self.shape_retired_head = SHAPE_FREE_END;
    self.shape_retired_count = 0;
    self.shape_purge_due = SHAPE_RETIRED_BATCH;
    self.shape_sweep_at = SHAPE_SWEEP_MIN_TRANSITIONS;
    self.shape_gen_clock = 0;
    usz bytes = (usz)SHAPE_INITIAL_CAP * (void*::size);
    self.shapes = (hobject::Shape**)self.alloc_func(self.heap_udata, bytes);
    mem::clear(self.shapes, (sz)(bytes));
    // Root shape: no properties, smallest hash (mask 0, so 2 slots).
    self.shapes[0] = hobject::shape_create(0, 0, SHAPE_NONE, null, self);
    self.init_transition_table();
    self.init_root_table();
}

// Reserve a slot in the shapes array and return its ID. The caller is
// responsible for storing the shape at shapes[id]. Returns SHAPE_NONE when no
// slot could be reserved, in which case no slot is consumed. The array grows on
// demand, so the only bound is what the allocator will hand out.
fn uint Heap.alloc_shape_slot(&self) {
    // Reuse a reclaimed slot before growing. Without this the pool is a pure
    // bump allocator and a delete/insert loop exhausts the id space.
    //
    // Inline caches key on (shape_id, shape.generation), so a recycled id must
    // never come back with a generation an existing cache entry still matches:
    // that entry would then read properties at the previous shape's offsets.
    // Every generation after the first comes from one clock, so the pair is
    // never reused.
    if (self.shape_free_head == SHAPE_FREE_END && self.shape_retired_count >= self.shape_purge_due) {
        self.purge_retired_shapes();
    }
    if (self.shape_free_head != SHAPE_FREE_END) {
        uint id = self.shape_free_head;
        self.shape_free_head = (uint)((uptr)self.shapes[id] & ~SHAPE_FREE_TAG);
        self.shape_reuse_gen = ++self.shape_gen_clock;
        self.shapes[id] = null;
        return id;
    }
    self.shape_reuse_gen = 0;
    // SHAPE_NONE is reserved so that no live shape ever compares equal to it.
    if (self.shape_count >= SHAPE_NONE) return SHAPE_NONE;
    if (self.shape_count >= self.shape_capacity) {
        uint new_cap = self.shape_capacity * 2;
        void* new_raw = self.realloc_func(self.heap_udata, self.shapes, (usz)new_cap * (void*::size));
        if (new_raw == null) return SHAPE_NONE;
        // Zero new slots
        usz old_bytes = (usz)self.shape_capacity * (void*::size);
        mem::clear((char*)new_raw + old_bytes, (sz)((usz)new_cap * (void*::size) - old_bytes));
        self.shapes = (hobject::Shape**)new_raw;
        self.shape_capacity = new_cap;
    }
    uint id = self.shape_count;
    self.shape_count++;
    return id;
}

// Store a freshly created shape in a slot just returned by alloc_shape_slot,
// stamping the generation that keeps recycled ids from colliding with live
// inline-cache entries.
fn void Heap.store_new_shape(&self, uint id, hobject::Shape* sh) {
    sh.generation = self.shape_reuse_gen;
    self.shapes[id] = sh;
}

// True when shapes[id] holds a real shape rather than a free-list link.
// Free slots store SHAPE_FREE_TAG | next_free; the tag is bit 63 (bit 31 on a
// 32-bit host), which no live allocation carries, so teardown can skip those
// entries instead of freeing an integer as a pointer.
fn bool Heap.shape_slot_live(&self, uint id) {
    hobject::Shape* sh = self.shapes[id];
    if (sh == null) return false;
    return ((uptr)sh & SHAPE_FREE_TAG) == 0;
}

// Release a slot holding a *private* shape, freeing the shape and retiring the
// id (see purge_retired_shapes).
//
// Only private shapes may be passed here. A private shape has
// parent == PRIVATE_SHAPE_PARENT, is absent from the transition table, and is
// referenced by exactly one object -- the one replacing it right now. Freeing
// a transition-table shape instead would be a use-after-free, since other
// objects and cached transitions still point at it, so that case is rejected
// rather than trusted to the caller.
//
fn void Heap.free_shape_slot(&self, uint id) {
    if (id == 0 || id >= self.shape_count) return;
    if (!self.shape_slot_live(id)) return;
    hobject::Shape* sh = self.shapes[id];
    if (sh.parent != hobject::PRIVATE_SHAPE_PARENT) return;   // shared: not ours to free
    self.release_shape_slot(id);
}

fn void Heap.release_shape_slot(&self, uint id) {
    hobject::shape_free(self.shapes[id], self);
    self.retire_shape_slot(id);
}

// Take `id` out of use until purge_retired_shapes has cleared the caches that
// name it. The shape it held is the caller's to free or to keep under another id.
fn void Heap.retire_shape_slot(&self, uint id) {
    self.shapes[id] = (hobject::Shape*)(SHAPE_FREE_TAG | (uptr)self.shape_retired_head);
    self.shape_retired_head = id;
    self.shape_retired_count++;
}

// The objects of the prototype-read set of `ic` (hobject::ICProtoSet).
fn void Heap.mark_ic_protos(&self, hobject::ICEntry* ic) @inline {
    if (ic.chain == null || ic.chain.protos == null) return;
    hobject::ICProtoSet* set = ic.chain.protos;
    for (uint i = 0; i < set.count; i++) {
        self.mark_hobject(set.cases[i].first);
        self.mark_hobject(set.cases[i].owner);
    }
}

// Clear every property cache entry that names a released shape id, then make
// the released ids reusable. A read entry stays valid while its receiver's
// shape_id matches, so an id must not come back while an entry still names it.
// Every function with caches is in compiled_funcs, which the collector also
// relies on to root the prototypes the entries cache.
fn void Heap.purge_retired_shapes(&self) @noinline {
    uint read = 0;
    for (uint fi = 0; fi < self.compiled_func_count; fi++) {
        bytecode::CompiledFunction* cf = (bytecode::CompiledFunction*)self.compiled_funcs[fi];
        if (cf == null || cf.ic_entries == null) continue;
        read += cf.ic_count;
        hobject::ICEntry* entries = (hobject::ICEntry*)cf.ic_entries;
        for (uint i = 0; i < cf.ic_count; i++) {
            // A prototype-read set naming a released receiver shape is dropped as a whole.
            if (entries[i].key.borrow() != null && entries[i].chain != null && entries[i].chain.protos != null) {
                hobject::ICProtoSet* set = entries[i].chain.protos;
                for (uint k = 0; k < set.count; k++) {
                    uint id = set.cases[k].shape;
                    if (id >= self.shape_count || !self.shape_slot_live(id)) set.count = 0;
                }
            }
            if (!self.ic_names_live_shapes(&entries[i])) {
                entries[i].shape_id = SHAPE_NONE;
                entries[i].chain_len = 0;
                // With chain_len 0, has_proto would make ic_cached_proto read protos[-1].
                entries[i].has_proto = false;
            }
        }
    }
    $if $feat(SLJIT): jit::opt_purge_shapes(self); $endif
    // A variable cache compares the shape ids it holds with no generation, so the epoch it was
    // filled under ends with the ids it may name, once per batch rather than once per reuse.
    self.shape_recycle_epoch++;
    $if $feat(OP_PROFILE): hobject::opprof_epoch[0]++; $endif
    while (self.shape_retired_head != SHAPE_FREE_END) {
        uint id = self.shape_retired_head;
        self.shape_retired_head = (uint)((uptr)self.shapes[id] & ~SHAPE_FREE_TAG);
        self.shapes[id] = (hobject::Shape*)(SHAPE_FREE_TAG | (uptr)self.shape_free_head);
        self.shape_free_head = id;
    }
    self.shape_retired_count = 0;
    self.shape_purge_due = read / 4 > SHAPE_RETIRED_BATCH ? read / 4 : SHAPE_RETIRED_BATCH;
}

// False when `ic` names a shape id that is not live: its receiver's, or one
// in its prototype snapshot. An empty entry names nothing.
fn bool Heap.ic_names_live_shapes(&self, hobject::ICEntry* ic) @inline {
    if (ic.shape_id == SHAPE_NONE || ic.key.borrow() == null) return true;
    if (ic.shape_id >= self.shape_count || !self.shape_slot_live(ic.shape_id)) return false;
    if (ic.chain == null || ic.chain_len == hobject::IC_CHAIN_EPOCH) return true;
    bool poly = ic.chain_len == hobject::IC_CHAIN_POLY;
    uint count = poly ? ic.chain.poly.count : (uint)ic.chain_len;
    for (uint i = 0; i < count; i++) {
        uint id = poly ? ic.chain.poly.shapes[i] : ic.chain.snapshot.shapes[i];
        if (id >= self.shape_count || !self.shape_slot_live(id)) return false;
    }
    return true;
}


// Mark `id` and every ancestor in `live`, stopping at the first one already
// marked: its ancestors were marked with it.
fn void Heap.mark_shape_chain(&self, ulong* live, uint id) {
    while (id < self.shape_count && self.shape_slot_live(id) && !shape_bit(live, id)) {
        live[id >> 6] |= 1UL << (id & 63);
        uint parent = self.shapes[id].parent;
        if (parent == hobject::PRIVATE_SHAPE_PARENT || parent == SHAPE_NONE) return;
        id = parent;
    }
}

fn void Heap.mark_object_shapes(&self, ulong* live) {
    HeapObjectCursor objects;
    for (HeapHeader* cur = self.next_object(&objects); cur != null; cur = self.next_object(&objects)) {
        if (cur.is_object()) self.mark_shape_chain(live, ((HObject*)cur).shape_id);
    }
}

/**
 * Free the transition-table shapes that no live object uses, directly or as an
 * ancestor, and drop their transitions.
 *
 * Without this a shared parent gains a child shape and a transition for every
 * distinct key ever added to it, so an object keyed by request data (a URL, a
 * header name) grows the table for the life of the heap and pins every key
 * string with it.
 *
 * Runs in a major cycle's sweep, after object teardown, so the object lists
 * hold exactly the live objects. A native frame may hold a shape id in a raw
 * local, so the caller must also guarantee none is active. Freed ids are
 * retired, and bumping shape_recycle_epoch invalidates every cache that
 * recorded one, including a PUTPROP cache's absent_next_shape.
 */
fn void Heap.sweep_shapes(&self, bool force = false) {
    if (!force && self.trans_count < self.shape_sweep_at) return;
    usz words = ((usz)self.shape_count + 63) / 64;
    ulong* live = (ulong*)self.alloc_func(self.heap_udata, words * ulong::size);
    if (live == null) return;
    defer self.free_func(self.heap_udata, live);
    mem::clear(live, (sz)(words * ulong::size));

    self.mark_shape_chain(live, 0);
    for (uint id = 1; id < self.shape_count; id++) {
        if (self.shape_slot_live(id) && self.shapes[id].pinned) self.mark_shape_chain(live, id);
    }
    self.mark_object_shapes(live);

    // A transition survives exactly when its child does, since a live child
    // keeps its parent live. The new table is allocated before any shape is
    // freed: keeping the old one would leave entries naming freed ids.
    uint kept = 0;
    for (uint i = 0; i <= self.trans_mask; i++) {
        TransitionEntry* e = &self.trans_table[i];
        if (e.parent_id != SHAPE_NONE && shape_bit(live, e.shape_id)) kept++;
    }
    self.shape_sweep_at = max(kept * 2, SHAPE_SWEEP_MIN_TRANSITIONS);
    if (kept == self.trans_count) return;

    uint cap = SHAPE_TRANS_INITIAL;
    while ((ulong)(kept + 1) * 100 > (ulong)cap * SHAPE_TRANS_LOAD) cap *= 2;
    if (!self.transition_table_rebuild(cap, live)) return;
    self.trans_count = kept;

    // Private shapes are not in the transition table and die with their object.
    for (uint id = 1; id < self.shape_count; id++) {
        if (!self.shape_slot_live(id) || shape_bit(live, id)) continue;
        if (self.shapes[id].parent != hobject::PRIVATE_SHAPE_PARENT) self.release_shape_slot(id);
    }
    self.shape_recycle_epoch++;
    $if $feat(OP_PROFILE): hobject::opprof_epoch[1]++; $endif
}

// Transition to a new shape that includes the given property key, using the
// default WEC data-property flags.  Thin wrapper over
// transition_shape_new_flags() for the overwhelmingly common case.
fn uint Heap.transition_shape_new(&self, uint cur_shape_id, void* key) {
    return self.transition_shape_new_flags(cur_shape_id, key, hobject::PROP_FLAGS_WEC);
}

// Transition to a shape that adds `key` with `flags`.
//
// The key must be absent from the object; callers confirm that with
// find_prop_idx() first, which lets this skip the O(N) chain walk.
//
// The transition table is keyed on (parent shape, key, flags), so two objects
// that reach the same parent and add the same key with the same flags converge
// on one shape. That holds for non-default flags too, such as every instance of
// a class installing the same private field. Differing flags for the same key
// produce separate shapes.
//
// An object with SHAPE_SOLITARY_MIN_PROPS properties on a shape no other
// object has reached is being used as a dictionary: nothing will follow its
// path, so a shape per property would only cost memory and cache. It moves to
// a dictionary shape of its own that takes further keys in place. A second
// object built the same way gets a dictionary of its own too, which costs
// nothing but sharing.
//
// Returns SHAPE_NONE when no shape could be produced. The caller must treat
// that as a hard failure: continuing with the unchanged shape would store a
// value the shape does not describe, which reads back as a missing property.
fn uint Heap.transition_shape_new_flags(&self, uint cur_shape_id, void* key, hobject::PropFlags flags,
                                         uint dictionary_min = SHAPE_SOLITARY_MIN_PROPS) {
    if (cur_shape_id >= self.shape_count || !self.shape_slot_live(cur_shape_id)) {
        return cur_shape_id;
    }

    hobject::Shape* cur = self.shapes[cur_shape_id];
    char raw_flags = (char)flags;

    if (cur.dict) {
        hobject::Shape* grown = hobject::shape_dict_push(cur, key, flags, self);
        if (grown == null) return SHAPE_NONE;
        self.shapes[cur_shape_id] = grown;
        return cur_shape_id;
    }

    // Another object may already have taken this transition. Reaching one that
    // exists is exactly the second user arriving, so the shape is now shared
    // and a hash table built for it will serve every later arrival too.
    // The root shape's parent id is SHAPE_NONE, which reads as private.
    uint count = cur.offset + cur.own_count;
    bool is_private = cur_shape_id != 0 && cur.parent == hobject::PRIVATE_SHAPE_PARENT;
    if (is_private || (!cur.shared && count >= dictionary_min)) {
        return self.extend_unshared(cur_shape_id, key, flags, dictionary_min);
    }

    uint existing = self.lookup_transition(cur_shape_id, key, raw_flags);
    if (existing != SHAPE_NONE) {
        if (self.shape_slot_live(existing)) self.shapes[existing].shared = true;
        return existing;
    }

    hobject::Shape* ns = hobject::shape_extend(cur, cur_shape_id, key, flags, self);
    if (ns == null) return SHAPE_NONE;

    uint new_id = self.alloc_shape_slot();
    if (new_id == SHAPE_NONE) {
        hobject::shape_free(ns, (void*)self);
        return SHAPE_NONE;
    }

    self.store_new_shape(new_id, ns);
    self.insert_transition(cur_shape_id, key, raw_flags, new_id);
    return new_id;
}

// Give an object that no other object can follow a flat shape of its own with
// `key` added: one it already has (a delete or a flag edit made it private), or
// one that has outgrown the transition table. The shape of a dictionary, one
// holding SHAPE_SOLITARY_MIN_PROPS or more properties, has spare room and takes
// later keys in place. A smaller shape is exactly sized and replaced per key.
// Either way it stays out of the transition table, so nothing outlives the
// object that a freed shape id could confuse. Returns the new shape id, or
// SHAPE_NONE when it cannot be built.
fn uint Heap.extend_unshared(&self, uint cur_shape_id, void* key, hobject::PropFlags flags,
                              uint dictionary_min = SHAPE_SOLITARY_MIN_PROPS) {
    hobject::Shape* cur = self.shapes[cur_shape_id];
    uint count = cur.offset + cur.own_count;
    bool dict = count >= dictionary_min;
    hobject::Shape* flat = hobject::shape_flatten(cur, dict ? count * 2 : count + 1, self);
    if (flat == null) return SHAPE_NONE;
    flat.dict = dict;
    $if $feat(OP_PROFILE): hobject::opprof_shape_site[2]++; $endif
    hobject::shape_dict_push(flat, key, flags, self);

    uint new_id = self.alloc_shape_slot();
    if (new_id == SHAPE_NONE) {
        hobject::shape_free(flat, (void*)self);
        return SHAPE_NONE;
    }
    self.store_new_shape(new_id, flat);
    // Nothing else names a private shape, and the call does nothing for a
    // transition-table shape.
    self.free_shape_slot(cur_shape_id);
    return new_id;
}

fn void Heap.bump_shape_gen(&self, uint shape_id) {
    if (shape_id < self.shape_count && self.shape_slot_live(shape_id)) {
        self.shapes[shape_id].generation = ++self.shape_gen_clock;
    }
}

// Get a shape pointer by ID. Returns null if invalid or reclaimed.
fn hobject::Shape* Heap.get_shape(&self, uint shape_id) {
    if (shape_id >= self.shape_count) return null;
    if (!self.shape_slot_live((uint)shape_id)) return null;
    return self.shapes[shape_id];
}

/**
 * Free every tracked CompiledFunction and its sub-arrays, leaving the
 * `compiled_funcs` array itself alone. For teardown only, called by destroy()
 * and reset(): decref is unnecessary because the str_table sweep releases the
 * interned strings.
 */
fn void Heap.free_compiled_func(&self, bytecode::CompiledFunction* cf) {
    if (cf == null) return;
    if (cf.code != null) { self.free_func(self.heap_udata, cf.code); }
    if (cf.await_live != null) { self.free_func(self.heap_udata, cf.await_live); }
    if (cf.capture_names != null) { self.free_func(self.heap_udata, cf.capture_names); }
    if (cf.capture_cells != null) { self.free_func(self.heap_udata, cf.capture_cells); }
    if (cf.capture_hints != null) { self.free_func(self.heap_udata, cf.capture_hints); }
    if (cf.formal_names != null) { self.free_func(self.heap_udata, cf.formal_names); }
    if (cf.constants != null) { self.free_func(self.heap_udata, cf.constants); }
    if (cf.inner_funcs != null) { self.free_func(self.heap_udata, cf.inner_funcs); }
    if (cf.source_map != null) { self.free_func(self.heap_udata, cf.source_map); }
    if (cf.ic_entries != null) {
        hobject::ICEntry* entries = (hobject::ICEntry*)cf.ic_entries;
        for (uint ii = 0; ii < cf.ic_count; ii++) {
            if (entries[ii].chain != null) {
                if (entries[ii].chain.protos != null) self.pool_free(entries[ii].chain.protos, hobject::ICProtoSet::size);
                self.pool_free(entries[ii].chain, hobject::ICChain::size);
            }
        }
        self.free_func(self.heap_udata, cf.ic_entries);
    }
    if (cf.var_ic_entries != null) { self.free_func(self.heap_udata, cf.var_ic_entries); }
    if (cf.regexp_cache != null) {
        for (uint ri = 0; ri < cf.regexp_cache_count; ri++) {
            bytecode::RegExpLiteral* lit = &cf.regexp_cache[ri];
            if (lit.program == null) continue;
            re_bindings::re_free(lit.program);
            if (!self.tearing_down) self.decref((HeapHeader*)lit.source);
        }
        self.free_func(self.heap_udata, cf.regexp_cache);
    }
    // Private-name snapshot from compiler/context.c3 finish(), tracked when
    // a function used direct eval and inherited names from a parent class.
    if (cf.eval_private_names != null) { self.free_func(self.heap_udata, cf.eval_private_names); }
    // Direct-eval call-site offsets from compiler/context.c3 finish().
    if (cf.direct_eval_offsets != null) { self.free_func(self.heap_udata, cf.direct_eval_offsets); }
    if (cf.eval_var_idxs != null) { self.free_func(self.heap_udata, cf.eval_var_idxs); }
    // The function's name, source filename, and retained source text,
    // copied out of the compiler's scratch buffers so they outlive the
    // compile. All three come from `mem` rather than the heap allocator.
    if (cf.name_ptr != null) { mem::free(cf.name_ptr); cf.name_ptr = null; }
    if (cf.filename_ptr != null) { mem::free(cf.filename_ptr); cf.filename_ptr = null; }
    cf.release_source();
    self.free_func(self.heap_udata, cf);
}

fn void Heap.free_compiled_funcs(&self) {
    $if $feat(SLJIT): jit::opt_reap(self); $endif
    for (uint i = 0; i < self.compiled_func_count; i++) {
        bytecode::CompiledFunction* cf = (bytecode::CompiledFunction*)self.compiled_funcs[i];
        if (cf == null) continue;
        $if $feat(SLJIT): jit::baseline_free(self, cf); $endif
        self.free_compiled_func(cf);
    }
}

/**
 * Release every managed object, then free the heap struct itself.
 */
fn void Heap.destroy(&self) {
    agent::heap_release(self);
    self.clear_concat_cache();
    self.free_realms();
    self.gc_gray.free();
    self.gc_remembered.free();
    self.gc_remembered_scan.free();
    self.gc_young_roots.free();
    $if $feat(GC_PROFILE):
        ulong[5] refcounts;
        ulong retained_bytes;
        for (uint i = 0; i < self.large_string_count; i++) {
            HString* string = self.large_strings[i];
            uint bucket = string.refcount < 4 ? string.refcount : 4;
            refcounts[bucket]++;
            retained_bytes += (ulong)string.alloc_size();
        }
        io::eprintfn("# GC_STRING_REFS zero=%d one=%d two=%d three=%d four_plus=%d bytes=%d",
                     refcounts[0], refcounts[1], refcounts[2], refcounts[3], refcounts[4], retained_bytes);
    $endif
    // Teardown frees everything directly, so object teardown must skip its
    // string decref loop: mixing decref with the str_table backshift-delete
    // would corrupt the table for the sweep below.
    self.tearing_down = true;
    // Queued strings are freed through the table and the registry below.
    self.zct_count = 0;
    self.zct_bytes = 0;
    if (self.zct != null) {
        self.free_func(self.heap_udata, self.zct);
        self.zct = null;
        self.zct_capacity = 0;
    }
    if (self.zct_set != null) {
        self.free_func(self.heap_udata, self.zct_set);
        self.zct_set = null;
        self.zct_set_mask = 0;
    }
    self.free_sweep_pending();

    HeapObjectCursor objects;
    for (HeapHeader* cur = self.next_object(&objects); cur != null;
         cur = self.next_object(&objects)) {
        if (cur.is_object()) {
            hobject::hobject_free((HObject*)cur, (void*)self, true);
        } else {
            self.free_func(self.heap_udata, cur);
        }
    }
    for (uint i = 0; i < OBJECT_LIST_COUNT; i++) self.object_list(i).free();
    self.gc_sweep_vec = null;
    while (self.generator_states != null) {
        GeneratorState* gs = self.generator_states;
        gs.ref_count = 1;
        gs_release(gs, self, false);
    }

    hobject::env_pool_teardown(self);

    if (self.compiled_funcs != null) {
        self.free_compiled_funcs();
        self.free_func(self.heap_udata, self.compiled_funcs);
        self.compiled_funcs = null;
    }
    $if $feat(SLJIT): jit::opt_free_watches(self); $endif

    // The entries hold no owned allocations: `name` is an interned HString
    // freed by the string-table sweep below, and `udata` belongs to the host.
    if (self.host_fns != null) {
        self.free_func(self.heap_udata, (void*)self.host_fns);
        self.host_fns = null;
        self.host_fn_count = 0;
        self.host_fn_capacity = 0;
    }
    self.run_deferred_finalizers();
    if (self.deferred_finals != null) {
        self.free_func(self.heap_udata, self.deferred_finals);
        self.deferred_finals = null;
        self.deferred_final_capacity = 0;
    }
    self.weak_destroy();
    if (self.external_buffers != null) {
        self.free_func(self.heap_udata, self.external_buffers);
        self.external_buffers = null;
        self.external_buffer_count = 0;
        self.external_buffer_capacity = 0;
        self.external_buffer_free = EXTERNAL_NONE;
    }
    if (self.host_classes != null) {
        for (uint i = 0; i < self.host_class_count; i++) {
            if (self.host_classes[i].exotic != null) self.free_func(self.heap_udata, self.host_classes[i].exotic);
        }
        self.free_func(self.heap_udata, self.host_classes);
        self.host_classes = null;
        self.host_class_count = 0;
        self.host_class_capacity = 0;
    }
    if (self.addon_handles != null) {
        self.free_func(self.heap_udata, self.addon_handles);
        self.addon_handles = null;
        self.addon_handle_count = 0;
        self.addon_handle_capacity = 0;
    }

    // Only the index array is ours; the promoted objects themselves are
    // ordinary heap objects already released by the sweep above.
    if (self.promoted_builtins != null) {
        self.free_func(self.heap_udata, (void*)self.promoted_builtins);
        self.promoted_builtins = null;
        self.promoted_builtin_capacity = 0;
    }

    // The scope array objects themselves are ordinary heap objects, already
    // freed by the sweep above; only the stack that pointed at them is ours.
    if (self.host_vals != null) {
        self.free_func(self.heap_udata, (void*)self.host_vals);
        self.host_vals = null;
    }
    if (self.host_scopes != null) {
        self.free_func(self.heap_udata, (void*)self.host_scopes);
        self.host_scopes = null;
        self.host_scope_depth = 0;
        self.host_scope_capacity = 0;
    }

    // Interned HStrings are refcounted in normal operation; teardown frees them
    // directly through the table.
    if (self.str_table != null) {
        for (uint i = 0; i < self.str_table_size; i++) {
            hstring::HString* s = self.str_table[i];
            if (s != null && s != STR_TABLE_TOMBSTONE) {
                self.free_string(s);
                self.str_table[i] = null;
            }
        }
        self.free_func(self.heap_udata, self.str_table);
        self.str_table = null;
    }
    self.free_symbol_registry();

    // The large-string registry and everything it tracks.
    for (uint i = 0; i < self.large_string_count; i++) {
        self.free_string(self.large_strings[i]);
    }
    self.large_string_count = 0;
    if (self.large_strings != null) {
        self.free_func(self.heap_udata, self.large_strings);
        self.large_strings = null;
        self.large_string_capacity = 0;
    }

    if (self.microtask_queue != null) {
        self.free_func(self.heap_udata, self.microtask_queue);
        self.microtask_queue = null;
    }

    if (self.unhandled_rejections != null) {
        self.free_func(self.heap_udata, self.unhandled_rejections);
        self.unhandled_rejections = null;
        self.unhandled_capacity = 0;
    }
    self.unhandled_count = 0;


    if (self.join_visited != null) {
        self.free_func(self.heap_udata, self.join_visited);
        self.join_visited = null;
        self.join_visited_count = 0;
        self.join_visited_capacity = 0;
    }

    if (self.trans_table != null) {
        self.free_func(self.heap_udata, self.trans_table);
        self.trans_table = null;
    }
    if (self.shapes != null) {
        for (uint i = 0; i < self.shape_count; i++) {
            if (self.shape_slot_live(i)) {
                hobject::shape_free(self.shapes[i], (void*)self);
            }
        }
        self.free_func(self.heap_udata, self.shapes);
        self.shapes = null;
    }

    if (self.checkpoint_entries != null) {
        self.free_func(self.heap_udata, self.checkpoint_entries);
        self.checkpoint_entries = null;
    }

    // Free megamorphic property cache
    if (self.mega_cache != null) {
        mem::free(self.mega_cache);
        self.mega_cache = null;
    }

    if (self.absent_cache != null) {
        mem::free(self.absent_cache);
        self.absent_cache = null;
    }

    // Free module cache
    self.drain_catcher_pool();
    self.free_module_cache();
    esm::free_defined_modules(self);

    // Releases every pool page back to libc.
    self.free_pools();

    self.gc_roots.free();

    // The struct came from the embedder's allocator before any wrapping.
    FreeFunc    ffn   = self.accounting ? self.user_free : self.free_func;
    void*       udata = self.accounting ? self.user_udata : self.heap_udata;
    ffn(udata, self);
}

// Teardown-only: frees the registry arrays after the string-table sweep has
// already released the interned keys and symbols without decrefing them.
fn void Heap.free_symbol_registry(&self) {
    if (self.symbol_registry_keys != null) {
        self.free_func(self.heap_udata, self.symbol_registry_keys);
        self.symbol_registry_keys = null;
    }
    if (self.symbol_registry_syms != null) {
        self.free_func(self.heap_udata, self.symbol_registry_syms);
        self.symbol_registry_syms = null;
    }
    self.symbol_registry_count = 0;
    self.symbol_registry_cap   = 0;
}

fn void Heap.drain_catcher_pool(&self) {
    void* block = self.catcher_pool;
    while (block != null) {
        void* next = *(void**)block;
        self.free_func(self.heap_udata, block);
        block = next;
    }
    self.catcher_pool = null;
    self.catcher_pool_len = 0;
}

/**
 * Return the heap to a clean state, keeping the heap struct itself. Frees the
 * GC objects, compiled functions, interned strings, symbol registry, and
 * checkpoint data, then reinitialises the string table and builtin string cache
 * in place, reusing backing arrays where it can.
 *
 * The heap can then host a fresh VM holding nothing from the previous run.
 * Repeated create/destroy cycles fragment the allocator and grow RSS, which
 * this avoids for batch runs.
 */
fn void Heap.reset(&self) {
    self.clear_concat_cache();
    self.free_realms();
    self.realm = null;
    self.realms = null;
    self.gc_root_realm_cursor = null;
    assert(self.env_roots == null && self.object_roots == null && self.value_roots == null);
    assert(self.gc_inhibit == 0);
    // Decref the strings held by live objects before teardown mode starts.
    // Strings driven to zero here unregister themselves, leaving the registry
    // drain below only those still referenced.
    HeapObjectCursor string_owners;
    for (HeapHeader* cur = self.next_object(&string_owners); cur != null;
         cur = self.next_object(&string_owners)) {
        if (cur.is_object()) {
            hobject::HObject* obj = (hobject::HObject*)cur;
            hobject::PropValue* pvs = obj.prop_values();
            for (uint i = 0; i < obj.prop_count; i++) {
                if (pvs[i].get().is_string()) { self.decref_slot(&pvs[i]); }
            }
            hobject::PropValue* arr = obj.array_part();
            if (arr != null) {
                uint used = obj.array_used;
                for (uint i = 0; i < used; i++) {
                    if (arr[i].get().is_string()) { self.decref_slot(&arr[i]); }
                }
            }
        }
    }
    // Strings can also still be on the valstack after an aborted or thrown run.
    if (self.valstack_base != null && self.valstack_top_ptr != null) {
        types::TVal* top = *self.valstack_top_ptr;
        types::TVal* base = self.valstack_base;
        while (base < top) {
            if (base.is_string()) { self.decref_tval(base); }
            base++;
        }
    }

    // Same teardown mode as destroy(): object teardown skips its string decref loop.
    self.tearing_down = true;
    self.free_sweep_pending();

    HeapObjectCursor objects;
    for (HeapHeader* cur = self.next_object(&objects); cur != null;
         cur = self.next_object(&objects)) {
        if (cur.is_object()) {
            hobject::hobject_free((HObject*)cur, (void*)self, true);
        } else {
            self.free_func(self.heap_udata, cur);
        }
    }
    for (uint i = 0; i < OBJECT_LIST_COUNT; i++) self.object_list(i).clear();
    self.gc_sweep_vec = null;
    self.gc_sweep_page = null;
    self.gc_sweep_pool = 0;
    self.gc_sweep_word = 0;
    self.gc_sweep_read = 0;
    self.gc_sweep_write = 0;
    self.gc_sweep_dead = {};
    // The object pages still hold the live bits of the objects freed above.
    foreach (pool : self.obj_pools) pool.free();
    self.run_deferred_finalizers();
    self.weak_destroy();
    self.external_buffer_count = 0;
    self.external_buffer_free = EXTERNAL_NONE;
    while (self.generator_states != null) {
        GeneratorState* gs = self.generator_states;
        gs.ref_count = 1;
        gs_release(gs, self, false);
    }

    self.free_compiled_funcs();
    self.compiled_func_count = 0;  // the array itself stays allocated for reuse

    // Queued strings are freed through the registry and the table below.
    self.zct_count = 0;
    self.zct_bytes = 0;
    self.zct_threshold = ZCT_MIN_THRESHOLD;
    self.zct_bytes_threshold = ZCT_BYTES_THRESHOLD;

    // Large strings are in neither str_table nor the object vectors, so the registry
    // is the only list that can reach them. Skipping this pass would leave them
    // ownerless and accumulating across batch runs.
    for (uint i = 0; i < self.large_string_count; i++) {
        self.free_string(self.large_strings[i]);
    }
    self.large_string_count = 0;

    if (self.str_table != null) {
        for (uint i = 0; i < self.str_table_size; i++) {
            hstring::HString* s = self.str_table[i];
            if (s != null && s != STR_TABLE_TOMBSTONE) {
                self.free_string(s);
                self.str_table[i] = null;
            }
        }
        // Shrink a table that grew far past its starting size.
        // Allocate the replacement before releasing the old table so an OOM
        // keeps the existing table usable instead of writing freed memory below.
        if (self.str_table_size > INITIAL_STR_TABLE_SIZE * 8) {
            usz tbl_bytes = str_table_bytes(INITIAL_STR_TABLE_SIZE);
            void* new_tbl = self.alloc_func(self.heap_udata, tbl_bytes);
            if (new_tbl != null) {
                self.free_func(self.heap_udata, self.str_table);
                mem::clear(new_tbl, (sz)(tbl_bytes));
                self.str_table      = (HString**)new_tbl;
                self.str_table_size = INITIAL_STR_TABLE_SIZE;
            }
        }
        mem::clear(self.str_tags(), (sz)(self.str_table_size * uint::size));
        self.str_table_used = 0;
        self.str_table_tombstones = 0;
    }

    self.free_symbol_registry();

    // Env nodes hold TVal bindings pointing into the heap that was just freed,
    // so a stale freelist node reused in the next run would make tval_copy_ref
    // decref through dangling memory.
    hobject::env_pool_teardown(self);

    if (self.checkpoint_entries != null) {
        self.free_func(self.heap_udata, self.checkpoint_entries);
        self.checkpoint_entries = null;
    }
    self.checkpoint_count = 0;
    self.checkpoint_cap   = 0;

    // The objects these TVals referenced were freed wholesale above, so clear
    // the stale bits without decrefing.
    if (self.microtask_queue != null) {
        mem::clear(self.microtask_queue,
            (sz)((usz)self.microtask_capacity * TVal::size * 3));
    }
    if (self.unhandled_rejections != null) {
        mem::clear(self.unhandled_rejections,
            (sz)((usz)self.unhandled_capacity * TVal::size));
    }
    if (self.addon_handles != null) {
        mem::clear(self.addon_handles,
            (sz)((usz)self.addon_handle_count * TVal::size));
    }
    if (self.host_vals != null) {
        mem::clear(self.host_vals, (sz)((usz)self.host_vals_len * TVal::size));
    }
    self.addon_handle_count = 0;
    self.host_vals_len = 0;
    self.host_scope_depth = 0;
    self.host_call_depth = 0;
    self.join_visited_count = 0;
    self.unhandled_count    = 0;
    self.reporting_rejections = false;
    self.microtask_head     = 0;
    self.microtask_count    = 0;
    self.microtask_draining = false;
    self.host_managed_jobs = false;
    self.host_job_error = false;
    self.module_waiters = null;
    agent::heap_release(self);
    self.agent_no_block = false;

    // Remaining heap state: GC roots, execution state, prototypes.
    self.flags            = 0;
    self.curr_thread      = null;
    self.valstack_base    = null;
    self.valstack_limit   = null;
    mem::clear(&self.accum_births, (sz)(AccumBirth::size * ACCUM_BIRTH_SIZE));
    self.valstack_top_ptr = null;
    self.resume_gen       = null;
    self.did_yield        = false;
    self.ag_did_await     = false;
    self.gc_roots.clear();
    self.capi_roots       = null;
    self.capi_runtime     = null;
    self.capi_mark        = null;
    self.capi_mark_slice  = null;
    mem::@atomic_store(self.interrupt_requested, 0u);
    self.promise_rejection_fn = null;
    self.promise_rejection_udata = null;
    self.capi_interrupt_fn = null;
    self.capi_interrupt_opaque = null;
    self.interrupt_budget = INTERRUPT_BUDGET_INIT;
    self.interrupt_due = false;
    self.uncatchable_throw = false;
    self.gc_running       = false;
    self.gc_oracle_running = false;
    self.gc_mark_epoch = false;
    self.gc_epoch = 0;
    self.env_mark_epoch = false;
    self.env_alloc_budget = 1024;
    self.mem_check_budget = MEM_CHECK_INTERVAL;
    self.gc_trigger_counter = GC_INITIAL_TRIGGER;
    self.gc_alloc_since_begin = 0;
    self.gc_alloc_paced       = 0;
    self.live_obj_count = 0;
    self.marked_obj_count = 0;
    self.mark_work_last = 0;
    self.gc_pending       = false;
    self.gc_full_requested = false;
    self.gc_requested     = false;
    self.gc_inhibit       = 0;
    self.gc_inhibited_request = false;
    self.gc_joint_hold    = false;
    self.gc_joint_active  = false;
    self.heap_limit_hit   = false;
    // A limit collection asked for before the reset never completes.
    if (self.accounting) self.plan_limit_gc();
    self.gc_phase         = GcPhase.IDLE;
    self.gc_in_step       = false;
    self.gc_root_stage = 0;
    self.gc_root_index = 0;
    self.gc_root_subindex = 0;
    self.gc_new_compiled_index = 0;
    self.gc_new_compiled_subindex = 0;
    self.gc_new_compiled_pending = false;
    self.gc_weak_func_index = 0;
    self.gc_weak_entry_index = 0;
    self.gc_sweep_stage = 0;
    self.gc_string_index = 0;
    self.gc_large_string_index = 0;
    self.gc_mark_schedule_stage = 0;
    self.gc_free_index = 0;
    self.gc_root_object_cursor = null;
    self.gc_root_env_cursor = null;
    self.gc_vm_root_cursor = 0;
    self.gc_capi_root_cursor = 0;
    self.gc_scan_stage = 0;
    self.gc_scan_index = 0;
    self.gc_gen_scan_stage = 0;
    self.gc_gen_scan_index = 0;
    self.gc_kind = GcKind.MAJOR;
    self.gc_minors = 0;
    self.gc_old_count = 0;
    self.gc_pool_live = 0;
    self.gc_major_old_count = 0;
    self.gc_major_mark_work = 0;
    self.gc_young_kept = 0;
    self.gc_young_dead = 0;
    self.gc_major_churn = false;
    self.gc_aux_alloc_bytes = 0;
    self.gc_remembered.len = 0;
    self.gc_remembered_scan.len = 0;
    self.gc_remembered_pos = 0;
    self.gc_young_roots.len = 0;
    self.gc_root_generator_cursor = null;
    self.gc_aux_env_cursor = {};
    self.gc_blocking      = false;
    self.gc_keep_temproots = false;
    self.gc_roots_done    = false;
    self.gc_weak_done     = false;
    self.gc_gray.len      = 0;
    self.gc_scan_object   = null;
    self.gc_env_gray_head = null;
    self.gc_env_gray_tail = null;
    self.gc_gen_gray_head = null;
    self.gc_gen_gray_tail = null;
    self.gc_scan_generator = null;
    self.gc_gen_retired = null;
    self.gc_free_object = null;
    self.env_roots = null;
    self.object_roots = null;
    self.value_roots = null;
    self.gc_root_value_cursor = null;
    self.gc_env_sweep_cursor = {};
    self.gc_generator_cursor = {};
    self.gc_generator_release_cursor = {};
    self.gc_quiescent_pending = false;
    self.sweep_active     = false;
    self.bwd_gc_budget    = BWD_GC_INTERVAL;
    self.gc_call_budget   = GC_CALL_INTERVAL;
    self.iter_result_shape = 0;
    self.native_frame_depth = 0;
    self.gray_count       = 0;

    // The cache holds HObject* and HString* from the previous run. Pool
    // allocators restart at the same addresses, so leaving those entries in
    // place would let new objects hit them and read wrong property values.
    if (self.mega_cache != null) {
        mem::clear(self.mega_cache, (sz)(MEGA_CACHE_SIZE * hobject::MegamorphicEntry::size));
    }
    if (self.absent_cache != null) {
        mem::clear(self.absent_cache, (sz)(ABSENT_CACHE_SIZE * hobject::AbsentChainEntry::size));
    }

    $foreach $field : RealmState::members:
        $if $field.type == HObject*:
            self.realm_state.$field = null;
        $endif
    $endforeach

    for (usz i = 0; i < STRS_CACHE_SIZE; i++) {
        self.strs[i] = null;
    }

    // Small-integer strings refill lazily once init_builtin_strs() has rebuilt
    // the string table.
    for (usz i = 0; i < 256; i++) {
        self.small_int_strs[i] = null;
    }
    for (usz i = 0; i < UNIT_STR_CACHE_SIZE; i++) {
        self.unit_strs[i] = null;
    }

    mem::clear(&self.lf_deleted_props[0], (sz)(LF_DELETED_WORDS * 8));

    // Every promoted builtin was allocated in the heap this reset has just
    // torn down, so the cache now holds only dangling pointers. It is also a
    // GC root, which makes leaving them in place strictly worse than a leak:
    // the next mark phase would follow each one into freed memory. The array
    // itself is retained because the next run will promote into it again.
    if (self.promoted_builtins != null) {
        mem::clear((void*)self.promoted_builtins,
                   (sz)((usz)self.promoted_builtin_capacity * HObject*::size));
    }

    self.lj.lj_type = LjType.UNKNOWN;
    self.lj.iserror = false;
    self.lj.value1.set_undefined();
    self.lj.value2.set_undefined();

    // These TVals can hold heap pointers.
    self.error_value.set_undefined();
    self.yield_value.set_undefined();
    foreach (&v : self.host_exotic_hold) v.set_undefined();
    self.has_error = false;

    // gen_initial_obj points into the freed heap, and the GC mark phase
    // dereferences it whenever it is non-null. A run aborted mid-generator-init
    // would otherwise poison every later run in the same worker.
    self.gen_initial_gs = null;
    self.gen_initial_obj = null;
    self.gen_initial_retval = null;
    self.gen_init_stack_depth = 0;

    // These point into the string table that was just freed. The ensure_*_symbol
    // helpers recreate them on demand.
    self.iterator_symbol = null;
    self.tostringtag_symbol = null;
    self.toprimitive_symbol = null;
    self.concatspreadable_symbol = null;
    self.hasinstance_symbol = null;
    self.match_symbol = null;
    self.search_symbol = null;
    self.replace_symbol = null;
    self.split_symbol = null;
    self.species_symbol = null;
    self.unscopables_symbol = null;
    self.matchall_symbol = null;
    self.asynciterator_symbol = null;
    self.dispose_symbol = null;
    self.asyncdispose_symbol = null;
    self.intl_fallback_symbol = null;

    // Free the shapes and transition table, then build both again.
    if (self.trans_table != null) {
        self.free_func(self.heap_udata, self.trans_table);
        self.trans_table = null;
    }
    if (self.shapes != null) {
        for (uint i = 0; i < self.shape_count; i++) {
            if (self.shape_slot_live(i)) {
                hobject::shape_free(self.shapes[i], (void*)self);
            }
        }
        // The pointer array is reused, so zeroing it is enough.
        mem::clear(self.shapes, (sz)((usz)self.shape_capacity * (void*::size)));
    }
    self.shape_count = 1;
    self.fn_shape = 0;
    self.fn_bare_shape = 0;
    self.fn_proto_shape = 0;
    self.args_shapes = {};
    self.shape_recycle_epoch = 0;
    self.var_store_gen = 1;
    self.var_ic_filled = false;
    $if $feat(SLJIT): jit::opt_clear_watches(self); $endif
    self.regexp_guard = {};
    self.regexp_pristine = false;
    self.match_shape = 0;
    self.regexp_shape = 0;
    self.slice_cache = {};
    self.promise_species_guard = {};
    self.shape_free_head = SHAPE_FREE_END;
    self.shape_retired_head = SHAPE_FREE_END;
    self.shape_retired_count = 0;
    self.shape_purge_due = SHAPE_RETIRED_BATCH;
    self.shape_sweep_at = SHAPE_SWEEP_MIN_TRANSITIONS;
    self.shape_gen_clock = 0;
    self.shape_reuse_gen = 0;
    self.symbol_counter = 0;
    self.priv_class_id = 0;
    self.shapes[0]   = hobject::shape_create(0, 0, SHAPE_NONE, null, self);
    self.init_transition_table();
    self.init_root_table();

    self.drain_catcher_pool();
    self.free_module_cache();
    esm::free_defined_modules(self);
    self.module_hooks = null;
    self.current_module_name = {};

    // Every pool page goes back to libc, and the pools start empty.
    self.free_pools();

    self.init_builtin_strs();

    // The sweep is over and the heap is usable again, so object teardown must
    // resume decrefing rather than assuming everything is about to be freed.
    // Registration names and prototypes belong to the heap being reset.
    self.host_fn_count = 0;
    if (self.host_classes != null) {
        for (uint i = 0; i < self.host_class_count; i++) {
            if (self.host_classes[i].exotic != null) {
                self.free_func(self.heap_udata, self.host_classes[i].exotic);
                self.host_classes[i].exotic = null;
            }
        }
    }
    self.host_class_count = 0;
    // No class is left with exotic hooks; the next one defined sets the table again.
    self.host_exotic_ops = null;
    self.tearing_down = false;
}

// ============================================================================
// Host function registry
// ============================================================================

// Record a host function and return its slot, or -1 if the table cannot grow.
//
// The slot is an index into host_fns; callers turn it into a callable object
// through builtins::make_host_function, which adds HOST_FN_BASE. Slots are
// never reused: a registration is permanent for the heap's lifetime, so an
// index captured in a function object can never come to mean a different
// function.
fn long Heap.register_host_fn(&self, void* handler, void* udata, void* name, int arity, bool constructable) {
    if (handler == null) return -1;
    if (self.host_fn_count >= self.host_fn_capacity) {
        uint new_cap = self.host_fn_capacity == 0 ? 8 : self.host_fn_capacity * 2;
        usz new_bytes = (usz)new_cap * HostFnEntry::size;
        void* grown = self.realloc_func(self.heap_udata, (void*)self.host_fns, new_bytes);
        if (grown == null) return -1;
        self.host_fns = (HostFnEntry*)grown;
        self.host_fn_capacity = new_cap;
    }
    uint slot = self.host_fn_count;
    self.host_fns[slot].handler       = handler;
    self.host_fns[slot].udata         = udata;
    self.host_fns[slot].name          = hstring::string_ref((HString*)name);
    self.host_fns[slot].arity         = arity;
    self.host_fns[slot].constructable = constructable;
    self.host_fns[slot].class_id      = 0;
    self.host_fn_count++;
    return (long)slot;
}

// Entry for `slot`, or null when the slot was never registered. Every caller
// treats null as "not a host function" rather than faulting, so a stale or
// forged index degrades to a TypeError instead of a wild jump.
fn HostFnEntry* Heap.host_fn_at(&self, uint slot) {
    if (slot >= self.host_fn_count) return null;
    return &self.host_fns[slot];
}

// Register a host class, returning its id or -1 on allocation failure. Ids are
// dense and start at 0; they are stable for the life of the Heap, so a module
// can cache the id it gets back and compare against extra.host.class_id to
// check that an object is one of its own.
fn long Heap.register_host_class(&self, void* finalizer, void* gc_mark, void* udata, void* name, HObject* proto) {
    if (self.host_class_count >= self.host_class_capacity) {
        uint new_cap = self.host_class_capacity == 0 ? 4 : self.host_class_capacity * 2;
        usz new_bytes = (usz)new_cap * HostClassEntry::size;
        void* grown = self.realloc_func(self.heap_udata, (void*)self.host_classes, new_bytes);
        if (grown == null) return -1;
        self.host_classes = (HostClassEntry*)grown;
        self.host_class_capacity = new_cap;
    }
    uint id = self.host_class_count;
    self.host_classes[id].finalizer = finalizer;
    self.host_classes[id].gc_mark   = gc_mark;
    self.host_classes[id].udata     = udata;
    self.host_classes[id].name      = hstring::string_ref((HString*)name);
    self.host_classes[id].proto     = proto;
    self.host_classes[id].ctor      = null;
    self.host_classes[id].parent    = 0;
    self.host_classes[id].flags     = 0;
    self.host_classes[id].exotic    = null;
    self.shade_root_object(proto);
    self.host_class_count++;
    return (long)id;
}

// Make `buf`, a fresh fixed-length ArrayBuffer, view `data` as embedder memory
// handed back through `release` on detach or free. False when the record cannot
// be allocated; the buffer is then left untouched.
fn bool Heap.make_external_buffer(&self, HObject* buf, char* data, uint length,
                                  ExternalReleaseFn release, void* opaque) {
    uint index = self.external_buffer_free;
    if (index != EXTERNAL_NONE) {
        self.external_buffer_free = self.external_buffers[index].next_free;
    } else {
        if (self.external_buffer_count >= self.external_buffer_capacity) {
            uint new_cap = self.external_buffer_capacity == 0 ? 8 : self.external_buffer_capacity * 2;
            void* grown = self.realloc_func(self.heap_udata, (void*)self.external_buffers, (usz)new_cap * ExternalBuffer::size);
            if (grown == null) return false;
            self.external_buffers = (ExternalBuffer*)grown;
            self.external_buffer_capacity = new_cap;
        }
        index = self.external_buffer_count++;
    }
    self.external_buffers[index] = { .release = release, .data = data, .opaque = opaque, .next_free = EXTERNAL_NONE };
    (*buf.extra_ptr()).ab.data = data;
    (*buf.extra_ptr()).ab.byte_length = length;
    (*buf.extra_ptr()).ab.external = true;
    (*buf.extra_ptr()).ab.external_index = index;
    return true;
}

// Hand an external buffer's data back to its embedder and leave the buffer an
// ordinary one with no data. Runs the release callback exactly once.
fn void Heap.release_external_buffer(&self, HObject* buf) {
    uint index = (*buf.extra_ptr()).ab.external_index;
    (*buf.extra_ptr()).ab.external = false;
    (*buf.extra_ptr()).ab.external_index = 0;
    (*buf.extra_ptr()).ab.data = null;
    ExternalBuffer record = self.external_buffers[index];
    self.external_buffers[index] = { .next_free = self.external_buffer_free };
    self.external_buffer_free = index;
    if (record.release != null) record.release(record.data, record.opaque);
}

// Holds a finalizer call for run_deferred_finalizers. Without memory for the
// record, the finalizer runs now rather than leaking the payload.
fn void Heap.defer_finalizer(&self, void* finalizer, void* payload, void* udata) {
    if (self.deferred_final_count >= self.deferred_final_capacity) {
        uint new_cap = self.deferred_final_capacity == 0 ? 16 : self.deferred_final_capacity * 2;
        void* grown = self.realloc_func(self.heap_udata, (void*)self.deferred_finals, (usz)new_cap * DeferredFinal::size);
        if (grown == null) {
            ((HostClassFinalizeFn)finalizer)(payload, udata);
            return;
        }
        self.deferred_finals = (DeferredFinal*)grown;
        self.deferred_final_capacity = new_cap;
    }
    self.deferred_finals[self.deferred_final_count++] = { .finalizer = finalizer, .payload = payload, .udata = udata };
}

// Runs the finalizers held back so far, in the order their objects were freed.
// Returns how many ran.
fn uint Heap.run_deferred_finalizers(&self) {
    uint ran = 0;
    for (uint i = 0; i < self.deferred_final_count; i++) {
        DeferredFinal d = self.deferred_finals[i];
        ((HostClassFinalizeFn)d.finalizer)(d.payload, d.udata);
        ran++;
    }
    self.deferred_final_count = 0;
    return ran;
}

// Entry for `id`, or null when never registered. As with host_fn_at, callers
// treat null as "not a host class" rather than faulting, so a forged class_id
// degrades instead of jumping through a wild pointer.
// Push `v` into the per-call handle table, returning its slot or -1.
fn long Heap.addon_handle_push(&self, TVal v) {
    if (self.addon_handle_count >= self.addon_handle_capacity) {
        uint new_cap = self.addon_handle_capacity == 0 ? 16 : self.addon_handle_capacity * 2;
        usz new_bytes = (usz)new_cap * TVal::size;
        void* grown = self.realloc_func(self.heap_udata, (void*)self.addon_handles, new_bytes);
        if (grown == null) return -1;
        self.addon_handles = (TVal*)grown;
        self.addon_handle_capacity = new_cap;
    }
    uint slot = self.addon_handle_count;
    self.addon_handles[slot] = types::make_undefined();
    self.tval_copy_ref(&self.addon_handles[slot], &v);
    self.addon_handle_count++;
    return (long)slot;
}

// The value at `slot`, or empty when out of range: a forged handle reads as
// undefined rather than off the end of the table.
fn TVal? Heap.addon_handle_at(&self, usz slot) {
    if (slot >= (usz)self.addon_handle_count) return HEAP_ALLOC_FAULT~;
    return self.addon_handles[slot];
}

// Nested calls release only the handles allocated in their own scope.
fn void Heap.addon_handles_rewind(&self, uint mark) {
    assert(mark <= self.addon_handle_count);
    while (self.addon_handle_count > mark) {
        self.addon_handle_count--;
        TVal* value = &self.addon_handles[self.addon_handle_count];
        if (!self.tearing_down) self.decref_tval(value);
        value.set_undefined();
    }
}

fn void Heap.addon_handles_reset(&self) {
    self.addon_handles_rewind(0);
}

fn HostClassEntry* Heap.host_class_at(&self, uint id) {
    if (id >= self.host_class_count) return null;
    return &self.host_classes[id];
}

// ============================================================================
// Host call scopes
// ============================================================================

// Slot 0 of every scope holds `this`; slot 1 holds new.target; arguments
// start at HOST_SCOPE_ARG0. Fixed offsets keep host scope reads branch-free.
const uint HOST_SCOPE_THIS = 0;
const uint HOST_SCOPE_NEW_TARGET = 1;
const uint HOST_SCOPE_ARG0 = 2;
// Scope depth and slot index each fit the bits a handle gives them.
const uint HOST_SCOPE_MAX_DEPTH = 0x7FFF;
const uint HOST_SCOPE_MAX_INDEX = 0x1FFFF;

// Push a scope of `count` slots, all undefined, for one host callback and
// return its depth index, or -1.
fn long Heap.host_scope_push(&self, uint count) {
    if (self.host_scope_depth >= HOST_SCOPE_MAX_DEPTH) return -1;
    if (self.host_scope_depth >= self.host_scope_capacity) {
        uint new_cap = self.host_scope_capacity == 0 ? 4 : self.host_scope_capacity * 2;
        void* grown = self.realloc_func(self.heap_udata, (void*)self.host_scopes, (usz)new_cap * HostScope::size);
        if (grown == null) return -1;
        self.host_scopes = (HostScope*)grown;
        self.host_scope_capacity = new_cap;
    }
    uint base = self.host_vals_len;
    if (base + count > self.host_vals_capacity) {
        uint new_cap = max(self.host_vals_capacity * 2, base + count, 16u);
        void* grown = self.realloc_func(self.heap_udata, (void*)self.host_vals, (usz)new_cap * TVal::size);
        if (grown == null) return -1;
        self.host_vals = (TVal*)grown;
        self.host_vals_capacity = new_cap;
    }
    for (uint i = 0; i < count; i++) self.host_vals[base + i].set_undefined();
    self.host_vals_len = base + count;
    uint depth = self.host_scope_depth;
    self.host_scope_generation++;
    self.host_scopes[depth] = { base, count, self.host_scope_generation, false, false };
    self.host_scope_depth++;
    return (long)depth;
}

// Pop the innermost scope. Its values lose their references and its
// generation is retired, so any handle still held by the host now fails
// validation.
fn void Heap.host_scope_pop(&self) {
    if (self.host_scope_depth == 0) return;
    self.host_scope_depth--;
    HostScope* sc = &self.host_scopes[self.host_scope_depth];
    for (uint i = 0; i < sc.count; i++) self.decref_tval(&self.host_vals[sc.base + i]);
    self.host_vals_len = sc.base;
    *sc = { };
}

// Append `v` to the innermost scope and return its index, or -1 when the
// scope is full or the slot cannot be allocated.
fn long Heap.host_scope_append(&self, TVal v) {
    if (self.host_scope_depth == 0) return -1;
    HostScope* sc = &self.host_scopes[self.host_scope_depth - 1];
    if (sc.count > HOST_SCOPE_MAX_INDEX) return -1;
    uint at = sc.base + sc.count;
    if (at >= self.host_vals_capacity) {
        uint new_cap = max(self.host_vals_capacity * 2, at + 1, 16u);
        void* grown = self.realloc_func(self.heap_udata, (void*)self.host_vals, (usz)new_cap * TVal::size);
        if (grown == null) return -1;
        self.host_vals = (TVal*)grown;
        self.host_vals_capacity = new_cap;
    }
    if (v.is_refcounted() && v.get_heapptr() != null) ((HeapHeader*)v.get_heapptr()).incref();
    self.host_vals[at] = v;
    // The root scan may already have passed this slot.
    self.shade_root_tval(v);
    sc.count++;
    self.host_vals_len = at + 1;
    return (long)(sc.count - 1);
}

// Store `v` in scope `depth` at `index`, returning success.
fn bool Heap.host_scope_set(&self, uint depth, uint index, TVal v) {
    if (depth >= self.host_scope_depth) return false;
    HostScope* sc = &self.host_scopes[depth];
    if (index >= sc.count) return false;
    if (v.is_refcounted() && v.get_heapptr() != null) ((HeapHeader*)v.get_heapptr()).incref();
    TVal* slot = &self.host_vals[sc.base + index];
    self.decref_tval(slot);
    *slot = v;
    self.shade_root_tval(v);
    return true;
}

// Read the value at `index` in scope `depth`. Returns false when the scope is
// gone or the index is out of range.
fn bool Heap.host_scope_get(&self, uint depth, uint index, TVal* out) {
    if (depth >= self.host_scope_depth) return false;
    HostScope* sc = &self.host_scopes[depth];
    if (index >= sc.count) return false;
    *out = self.host_vals[sc.base + index];
    return true;
}

// Generation stamp of scope `depth`, or 0 when that depth is not live.
fn uint Heap.host_scope_generation_at(&self, uint depth) {
    if (depth >= self.host_scope_depth) return 0;
    return self.host_scopes[depth].generation;
}

// ============================================================================
// CompiledFunction tracking
// ============================================================================

/**
 * Register a CompiledFunction* to be freed when the heap is destroyed. The
 * compiler allocates them through the heap's alloc_func, and the GC object
 * array does not track them, so they need this separate list.
 */
fn void Heap.track_compiled_func(&self, void* cf) {
    if (cf == null) { return; }
    if (self.compiled_func_count >= self.compiled_func_cap) {
        uint new_cap = self.compiled_func_cap == 0 ? 64 : self.compiled_func_cap * 2;
        usz new_bytes = (usz)new_cap * void*::size;
        void* new_arr = self.realloc_func(self.heap_udata, self.compiled_funcs, new_bytes);
        if (new_arr == null) { return; }
        self.compiled_funcs = (void**)new_arr;
        self.compiled_func_cap = new_cap;
    }
    uint index = self.compiled_func_count;
    bytecode::CompiledFunction* f = (bytecode::CompiledFunction*)cf;
    if (f.constants != null && self.gc_phase != GcPhase.MARK) {
        for (uint i = 0; i < f.const_count; i++) self.root_store_tval(f.constants[i]);
    }
    self.compiled_funcs[index] = cf;
    ((bytecode::CompiledFunction*)cf).func_index = index;
    if (self.gc_phase == GcPhase.MARK && !self.gc_new_compiled_pending) {
        self.gc_new_compiled_index = index;
        self.gc_new_compiled_subindex = 0;
        self.gc_new_compiled_pending = true;
    }
    self.compiled_func_count++;
}

// ============================================================================
// Module system: hooks and cache management
// ============================================================================

// Register module host hooks, before any module loading happens. Null selects
// the defaults. The pointer must stay valid for the lifetime of the Heap.
fn void Heap.set_module_hooks(&self, void* hooks) {
    self.module_hooks = hooks;
}

// Free the module cache and all ModuleDef entries.
fn void Heap.free_module_cache(&self) {
    // HashMap.free() keeps the allocator, so the map still reports itself
    // initialized with an empty table; clearing it lets the next module
    // registration after a reset initialize it again.
    self.module_index.free();
    self.module_index = {};
    if (self.module_cache != null) {
        void** cache = (void**)self.module_cache;
        for (uint i = 0; i < self.module_cache_count; i++) {
            if (cache[i] != null) {
                // Release the module's own side allocations before the record.
                esm::module_release_buffers(self, cache[i]);
                self.free_func(self.heap_udata, cache[i]);
            }
        }
        esm::module_release_batch_buffer(self);
        self.free_func(self.heap_udata, self.module_cache);
        self.module_cache = null;
        self.module_cache_count = 0;
        self.module_cache_cap = 0;
    }
}

// ============================================================================
// Low-level allocation with GC trigger
// ============================================================================

/**
 * Allocate `size` bytes through the heap's allocator, counting down the GC
 * trigger and flagging a deferred collection when it hits zero.
 */
fn void*? Heap.alloc(&self, usz size) {
    if (size >= MEM_LIMIT_LARGE_BLOCK) self.check_mem_limit(size);
    self.charge_allocation(1);

    void* ptr = self.alloc_func(self.heap_udata, size);
    if (ptr == null && size > 0) {
        return HEAP_ALLOC_FAULT~;
    }
    return ptr;
}

// Allocate without running a collection. Used for refcounted allocations such
// as strings, which the traced object vectors does not hold.
//
// A synchronous GC from inside this allocator would be unsafe: it can free an
// in-flight object or string that a C3 local still points to but no GC root can
// see, such as the gap between alloc_object and the put_prop that anchors it,
// which corrupts the pool through a double free. Allocations here only ever set
// gc_pending, and the collection runs at the next safepoint.
//
// Small requests come from the size-class pools; only oversized ones reach the
// allocator below, so strings pay no per-block malloc header.
fn void*? Heap.alloc_no_gc(&self, usz size) {
    // Large strings still count toward GC pressure. A program building many
    // multi-KB concat results held by short-lived objects would never burn the
    // trigger down, and the objects holding those strings would pile up unswept.
    // Small strings stay uncounted: they are interned, so the string table backs
    // them, and counting them shifts GC cadence for every property-key
    // allocation without reclaiming more.
    if (size > 1024) self.charge_allocation((long)(size >> 10));
    int cls = pool_class_index(size);
    if (cls >= 0) {
        return self.small_pools[cls].alloc();
    }
    if (size >= MEM_LIMIT_LARGE_BLOCK) self.check_mem_limit(size);
    void* ptr = self.alloc_func(self.heap_udata, size);
    if (ptr == null && size > 0) {
        return HEAP_ALLOC_FAULT~;
    }
    return ptr;
}

/**
 * Allocate a block of at least `size` bytes from the size-class pools, or
 * through the heap allocator when the request exceeds the largest class.
 * GC counting matches Heap.alloc, which is the path the fallback shares.
 */
fn void*? Heap.pool_alloc(&self, usz size) {
    int cls = pool_class_index(size);
    void*? result;
    if (cls >= 0) {
        result = self.small_pools[cls].alloc();
    } else {
        result = self.alloc(size);
    }
$if $feat(GC_PROFILE):
    if (try ptr = result) gcprofile::gcprof_pool_alloc(size);
$endif
    return result;
}

/**
 * Return a pooled block to its class pool. `size` must be the size the block
 * was requested with: it selects the class, or the heap allocator for an
 * oversized block.
 */
fn void Heap.pool_free(&self, void* ptr, usz size) {
    int cls = pool_class_index(size);
    if (cls >= 0) {
        self.small_pools[cls].dealloc(ptr);
    } else {
        self.free(ptr);
    }
}

/**
 * Allocate an HObject and add it to the heap's GC allocation registry. Use this
 * rather than hobject::hobject_alloc() directly, which leaves the object off
 * the allocation registry and therefore invisible to mark-and-sweep.
 *
 * Returns the new HObject, or a fault if allocation fails.
 */
fn HObject*? Heap.alloc_object(&self, hobject::ObjClass cls, uint inline_array_capacity = 0, uint inline_prop_capacity = hobject::INLINE_PROPS) {
    if (cls == hobject::ObjClass.OBJECT) return self.alloc_plain_object(inline_prop_capacity);
    if (cls == hobject::ObjClass.ARRAY && inline_array_capacity > 0
        && inline_array_capacity <= hobject::ARRAY_INLINE_MAX_CAPACITY) {
        return self.alloc_inline_array(inline_array_capacity);
    }
    HObject* obj = hobject::hobject_alloc((void*)self, cls)!;
    if (cls == hobject::ObjClass.FUNCTION) (*obj.extra_ptr()).func.realm = self.realm;
    self.adopt_object(obj);
    return obj;
}

// Allocate an ordinary object with `capacity` inline property slots, or
// INLINE_PROPS when neither the compact nor a sized layout has that many.
// Only the header is written: ordinary objects publish just prop_count
// slots, and appends and shared layouts write a slot before counting it.
fn HObject*? Heap.alloc_plain_object(&self, uint capacity = hobject::INLINE_PROPS) {
    bool compact = capacity == hobject::COMPACT_INLINE_PROPS;
    uint shaped = capacity > hobject::INLINE_PROPS && capacity <= hobject::SHAPED_INLINE_MAX_PROPS
        ? capacity - hobject::INLINE_PROPS : 0;
    if (!compact && shaped == 0) capacity = hobject::INLINE_PROPS;
    void* raw = null;
$if !$feat(POOL_BYPASS):
    // See hobject::hobject_alloc for why debug builds skip the pools.
    raw = hobject::plain_object_pool(self, compact, shaped).alloc(self.gc_major_epoch);
$endif
    bool from_pool = raw != null;
    if (!from_pool) {
        usz size = compact ? hobject::OBJ_SIZE_COMPACT
            : shaped != 0 ? hobject::inline_object_alloc_size(capacity)
            : hobject::alloc_size_for_class(hobject::ObjClass.OBJECT);
        raw = self.alloc(size)!;
    }
    HObject* obj = (HObject*)raw;
    obj.init_header(hobject::plain_object_flags(from_pool), hobject::plain_object_gc(compact, shaped), capacity);
    self.adopt_object(obj);
    return obj;
}

// Allocate an array whose `capacity` elements, at most
// ARRAY_INLINE_MAX_CAPACITY, live in its header block, all holes.
fn HObject*? Heap.alloc_inline_array(&self, uint capacity) {
    void* raw = null;
$if !$feat(POOL_BYPASS):
    raw = self.obj_pool_inline_arrays[capacity - 1].alloc(self.gc_major_epoch);
$endif
    bool from_pool = raw != null;
    if (!from_pool) raw = self.alloc(hobject::inline_array_alloc_size(capacity))!;
    HObject* obj = (HObject*)raw;
    obj.init_header(hobject::inline_array_flags(from_pool), hobject::inline_array_gc(), 0);
    obj.array_size = capacity;
    obj.array_len_ptr()[0] = 0;
    obj.array_inline_capacity_ptr()[0] = capacity;
    hobject::fill_undefined((hobject::PropValue*)((char*)obj + hobject::OBJ_SIZE_ARRAY), capacity);
    self.adopt_object(obj);
    return obj;
}

// Allocate an array whose `named` property slots and `elements` dense slots,
// together at most ARRAY_INLINE_MAX_CAPACITY, live in its header block. The
// caller writes every slot, prop_count, the shape and the length before the
// array can be observed.
fn HObject*? Heap.alloc_inline_array_uninit(&self, uint named, uint elements) {
    uint capacity = named + elements;
    void* raw = null;
$if !$feat(POOL_BYPASS):
    raw = self.obj_pool_inline_arrays[capacity - 1].alloc(self.gc_major_epoch);
$endif
    bool from_pool = raw != null;
    if (!from_pool) raw = self.alloc(hobject::inline_array_alloc_size(capacity))!;
    HObject* obj = (HObject*)raw;
    obj.init_header(hobject::inline_array_flags(from_pool), hobject::inline_array_gc(), named);
    obj.array_size = elements;
    obj.array_inline_capacity_ptr()[0] = capacity;
    self.adopt_object(obj);
    return obj;
}

// Enter a fresh object in the allocation registry and charge it to the
// collection and memory-limit budgets.
fn void Heap.adopt_object(&self, HObject* obj) @inline {
    // Keeps the flags the allocation already set.
    self.register_allocation((HeapHeader*)obj);
    // As a temporary root, a GC outside a safepoint cannot free this object
    // while a C3 local holds its only reference.
    ((HeapHeader*)obj).set_temproot();
    self.live_obj_count++;
    if (--self.mem_check_budget == 0) {
        self.mem_check_budget = MEM_CHECK_INTERVAL;
        self.check_mem_limit(0);
    }
    gcprofile::gcprof_alloc();
    self.charge_allocation(1);
}

// The compiler template contains only numbers, so copying it creates no new
// traced edges and needs no per-element barrier or reference acquisition.
fn HObject*? Heap.alloc_constant_array(&self, TVal* values) {
    uint length = (uint)values[0].get_fastint();
    HObject* obj = self.alloc_object(hobject::ObjClass.ARRAY, length)!;
    obj.prototype = self.array_proto;
    if (length > obj.array_size) {
        obj.grow_array(length, self);
        if (length > obj.array_size) return HEAP_ALLOC_FAULT~;
    }
    mem::copy(obj.array_part(), values + 1, (sz)length * TVal::size);
    obj.array_used = length;
    obj.array_len_ptr()[0] = length;
    return obj;
}

// A fresh array of `count` elements and that length, in its header block when
// they fit. The caller writes every element slot before anything else can
// allocate or observe the array, an `undefined` one only in a packed array.
fn HObject*? Heap.alloc_dense_array(&self, uint count) {
    HObject* obj;
    if (count > 0 && count <= hobject::ARRAY_INLINE_MAX_CAPACITY) {
        obj = self.alloc_inline_array_uninit(0, count)!;
    } else {
        obj = self.alloc_object(hobject::ObjClass.ARRAY)!;
        if (!obj.reserve_array_storage(0, count, self)) return HEAP_ALLOC_FAULT~;
    }
    obj.prototype = self.array_proto;
    obj.array_used = count;
    obj.array_len_ptr()[0] = count;
    return obj;
}

// A fresh array holding `values[:count]` as its elements, each slot written
// once and counted. An `undefined` value is an element, which makes the array
// packed.
fn HObject*? Heap.alloc_array_of(&self, TVal* values, uint count) {
    HObject* obj = self.alloc_dense_array(count)!;
    hobject::PropValue* part = obj.array_part();
    uint holes = 0;
    for (uint i = 0; i < count; i++) {
        if (values[i].is_undefined()) {
            part[i].set_untraced(values[i]);
            holes++;
        } else {
            self.init_slot_ref(obj, &part[i], &values[i]);
        }
    }
    obj.array_used = count - holes;
    obj.gc.packed = holes != 0;
    return obj;
}

// A fresh object with prototype `proto` and the keys of `shape_id`, all undefined. Transition
// layouts remain valid until heap reset.
fn HObject*? Heap.alloc_shaped_object(&self, uint shape_id, HObject* proto, hobject::ObjClass cls = hobject::ObjClass.OBJECT) {
    hobject::Shape* shape = self.get_shape(shape_id);
    uint count = shape.offset + shape.own_count;
    uint capacity = hobject::shape_inline_capacity(count);
    HObject* obj = cls == hobject::ObjClass.OBJECT ? self.alloc_plain_object(capacity)!
        : self.alloc_object(cls, 0, capacity)!;
    obj.prototype = proto;
    self.install_shape(obj, shape_id, count)!;
    return obj;
}

// Install a shared layout into a fresh object's empty property storage. The object has its
// prototype and class already; a layout rooted elsewhere is replayed from the object's root.
fn void? Heap.init_object_shape(&self, HObject* obj, uint shape_id) {
    hobject::Shape* shape = self.get_shape(shape_id);
    return self.install_shape(obj, shape_id, shape.offset + shape.own_count);
}

// The slots `count` keys need are set to undefined before prop_count
// publishes them.
fn void? Heap.install_shape(&self, HObject* obj, uint shape_id, uint count) @inline {
    if (count > obj.prop_capacity) {
        void* storage = self.pool_alloc((usz)count * hobject::PropValue::size)!;
        obj.props = storage;
        obj.prop_capacity = count;
        needs_teardown(obj);
    }
    if (!hobject::shape_fits(self.shapes[shape_id], obj)) {
        shape_id = self.replay_shape(shape_id, hobject::root_class_word(obj));
        if (shape_id == SHAPE_NONE) return types::ALLOC_ERROR~;
    }
    hobject::fill_undefined(obj.prop_values(), count);
    obj.prop_count = count;
    obj.shape_id = shape_id;
}

// ECMA-262 CreateIterResultObject: `{value, done}` with the standard
// attributes and Object.prototype. The first result builds the shape through
// ordinary property definition; later ones allocate it directly. The value gains
// a reference of its own, so a caller that owns one still releases it.
fn HObject*? Heap.alloc_iter_result(&self, TVal value, bool done) {
    TVal done_tv;
    done_tv.set_boolean(done);
    HObject* result;
    if (self.iter_result_shape != 0) {
        result = self.alloc_shaped_object(self.iter_result_shape, self.object_proto)!;
        hobject::PropValue* slots = result.prop_values();
        self.store_slot_ref(result, &slots[0], &value);
        slots[1] = (hobject::PropValue)done_tv;
    } else {
        result = self.alloc_object(hobject::ObjClass.OBJECT)!;
        result.prototype = self.object_proto;
        result.put_prop(self.strs[BuiltinStr.VALUE], value, hobject::PROP_FLAGS_WEC, self);
        result.put_prop(self.strs[BuiltinStr.DONE], done_tv, hobject::PROP_FLAGS_WEC, self);
        hobject::Shape* shape = self.get_shape(result.shape_id);
        if (shape.parent != hobject::PRIVATE_SHAPE_PARENT) {
            self.iter_result_shape = result.shape_id;
            shape.pinned = true;
        }
    }
    self.write_barrier_ptr(result, self.object_proto);
    return result;
}

/**
 * Reallocate a block through the heap's allocator, counting down the GC trigger.
 */
fn void*? Heap.realloc(&self, void* ptr, usz new_size) {
    if (new_size >= MEM_LIMIT_LARGE_BLOCK) self.check_mem_limit(new_size);
    gcprofile::gcprof_realloc();
    self.charge_allocation(1);

    void* new_ptr = self.realloc_func(self.heap_udata, ptr, new_size);
    if (new_ptr == null && new_size > 0) {
        return HEAP_ALLOC_FAULT~;
    }
    return new_ptr;
}

fn void Heap.free(&self, void* ptr) {
    self.free_func(self.heap_udata, ptr);
}

// Deferred reference counting: a slot inside the current register segment
// holds no count. Every other holder (property slots, bindings, captures,
// vm.return_val, C locals, a non-current segment) holds one as before. The
// helpers below decide by the destination's address, so a store into a
// register neither retains the new value nor releases the old one, and a
// string whose only holder is a register sits in the zero-count table until
// the flush finds no frame slot that still reads it.
fn bool Heap.in_register_segment(&self, TVal* slot) @inline {
    return slot >= self.valstack_base && slot < self.valstack_limit;
}

// Queue a string that has no counted holder, so a flush can free it once no
// register reads it. A register store of a fresh (count 0) string owes this.
fn void Heap.note_unowned(&self, hstring::HString* s) @inline {
    HeapHeader* hdr = (HeapHeader*)s;
    if (hdr.is_pinned()) return;
    uint table_reference = s.flags.is_interned ? 1u : 0u;
    if (hdr.refcount <= table_reference) self.zct_push(s);
}

// Where a concat result was born: the register index and the frame instance
// (Activation.serial) the concat path stored it into. The accumulator proof
// (vm_concat_accumulate) needs it because registers hold no counts: a count
// of 0 says no counted holder exists, and the birth says which register may
// still read it. Direct-mapped by pointer; a collision evicts, which only
// costs an in-place append. Cleared when the string is freed.
const usz ACCUM_BIRTH_SIZE = 64;

struct AccumBirth {
    hstring::HString* string;
    uint              reg;
    ulong             serial;
}

fn AccumBirth* Heap.accum_birth_slot(&self, hstring::HString* s) @inline {
    return &self.accum_births[(((usz)s >> 4) * 0x9E37_79B9_7F4A_7C15 >> 32) & (ACCUM_BIRTH_SIZE - 1)];
}

fn void Heap.accum_birth_set(&self, hstring::HString* s, uint reg, ulong serial) @inline {
    *self.accum_birth_slot(s) = { .string = s, .reg = reg, .serial = serial };
}

fn bool Heap.accum_birth_matches(&self, hstring::HString* s, uint reg, ulong serial) @inline {
    AccumBirth* b = self.accum_birth_slot(s);
    return b.string == s && b.reg == reg && b.serial == serial;
}

fn void Heap.accum_birth_forget(&self, hstring::HString* s) @inline {
    AccumBirth* b = self.accum_birth_slot(s);
    if (b.string == s) b.string = null;
}

// Register stores release the overwritten string after evaluating the input.
fn void Heap.set_reg_fastint(&self, TVal* reg, long value) @inline {
    self.decref_tval(reg);
    reg.set_fastint(value);
}

fn void Heap.set_reg_undefined(&self, TVal* reg) @inline {
    self.decref_tval(reg);
    reg.set_undefined();
}

fn void Heap.set_reg_null(&self, TVal* reg) @inline {
    self.decref_tval(reg);
    reg.set_null();
}

fn void Heap.set_reg_boolean(&self, TVal* reg, bool value) @inline {
    self.decref_tval(reg);
    reg.set_boolean(value);
}

fn void Heap.set_reg_number(&self, TVal* reg, double value) @inline {
    self.decref_tval(reg);
    reg.set_number(value);
}

fn void Heap.set_reg_object(&self, TVal* reg, void* value) @inline {
    self.shade_root_object((HObject*)value);
    self.decref_tval(reg);
    reg.set_object(value);
}

fn void Heap.set_reg_fastint_or_number(&self, TVal* reg, long value) @inline {
    self.decref_tval(reg);
    reg.set_fastint_or_number(value);
}

fn void Heap.set_reg_bigint(&self, TVal* reg, void* value) @inline {
    if (self.gc_phase == GcPhase.MARK) self.mark_header((HeapHeader*)value);
    self.decref_tval(reg);
    reg.set_bigint(value);
}

fn void Heap.set_reg_pointer(&self, TVal* reg, void* value) @inline {
    self.decref_tval(reg);
    reg.set_pointer(value);
}

fn void Heap.set_reg_envref(&self, TVal* reg, void* value) @inline {
    self.shade_root_env(value);
    self.decref_tval(reg);
    reg.set_envref(value);
}

fn void Heap.set_reg_string(&self, TVal* reg, hstring::HString* s) @inline {
    if (self.in_register_segment(reg)) {
        reg.set_string_borrowed(s);
        if (s != null) self.note_unowned(s);
        return;
    }
    TVal acquired;
    acquired.set_string(s);
    self.decref_tval(reg);
    *reg = acquired;
}

/**
 * Free an HString through the heap, matching how it was allocated: back to its
 * size-class pool, or to the allocator for a string above the largest class.
 */
fn void Heap.free_string(&self, hstring::HString* s) {
    if (s == null) { return; }
    if (s.flags.zct_queued) self.zct_forget(s);
    self.accum_birth_forget(s);
    usz total = s.alloc_size();
    if (s.flags.has_extdata) s.release_external();

    if (s.flags.weak_target) self.weak_target_died((HeapHeader*)s);
    gcprofile::gcprof_string_free(total);
    if (s.length == 1 && s.flags.is_ascii) {
        gcprofile::gcprof_ascii_char_free();
    }
    int cls = pool_class_index(total);
    if (cls >= 0) {
        self.small_pools[cls].dealloc((void*)s);
    } else {
        self.free_func(self.heap_udata, (void*)s);
    }
}



// ============================================================================
// Reference counting: decref, and free at zero
// ============================================================================

/**
 * Drop a reference to a string, freeing it at zero. Strings are the only
 * reference-counted values: objects, buffers and BigInts are reclaimed by the
 * collector alone, so a release of one of those does nothing.
 */
fn void Heap.decref(&self, HeapHeader* hdr) {
    if (!hdr.is_string()) return;
    self.release_string((hstring::HString*)hdr);
}

// Drop a counted reference to a string. Pinned headers, meaning builtin
// strings, well-known symbols, and the small-int cache, keep a fixed refcount.
// See HeapHeader.set_pinned.
fn void Heap.release_string(&self, hstring::HString* s) @inline {
    if (s.refcount == types::STRING_PINNED_REFCOUNT) return;
    uint table_reference = s.flags.is_interned ? 1u : 0u;
    if (--s.refcount <= table_reference && !s.flags.zct_queued) self.zct_push(s);
}

// ============================================================================
// Zero-count table
// ============================================================================
//
// A string whose count falls to the level of its table reference is queued
// here rather than freed. The flush frees an entry once no live frame slot,
// temp root or owner refers to it. Registers hold counts today, so the frame
// scan is a safety net; once registers stop counting it is the only thing that
// keeps a string a frame still reads alive.

// A flush is scheduled once this many strings, or this many bytes, are queued.
const uint  ZCT_MIN_THRESHOLD   = 1024;
const ulong ZCT_BYTES_THRESHOLD = 1 << 20;

/**
 * Queue a string at its table's level. A string already queued stays where
 * it is: a count gained and dropped again while queued changes nothing. An
 * interned string, or a registry string a sweep found at 0, is deferred: it
 * is freed only by a quiescent flush, as the sweeps alone freed it before.
 */
fn void Heap.zct_push(&self, HString* s, bool from_sweep = false) {
    if (s.flags.zct_queued) return;
    if (self.zct_count == self.zct_capacity) {
        uint new_cap = self.zct_capacity == 0 ? ZCT_MIN_THRESHOLD : self.zct_capacity * 2;
        void* grown = self.realloc_func(self.heap_udata, self.zct, HString*::size * (usz)new_cap);
        if (grown == null) {
            // Left for the sweep, as a string the registry could not take is.
            return;
        }
        self.zct          = (HString**)grown;
        self.zct_capacity = new_cap;
    }
    s.flags.zct_queued   = true;
    s.flags.zct_deferred = from_sweep || s.flags.is_interned;
    self.zct[self.zct_count++] = s;
    self.zct_bytes += (ulong)s.alloc_size();
    if (self.zct_flush_due()) {
        self.gc_pending = true;
    }
}

// Whether the next safepoint should flush.
fn bool Heap.zct_flush_due(&self) @inline {
    return self.zct_count >= self.zct_threshold || self.zct_bytes >= self.zct_bytes_threshold;
}

/**
 * Drop a queued string's entry without freeing it. Only a caller that frees a
 * string the flush has not reached needs this, which no steady-state path
 * does, so the search is linear.
 */
fn void Heap.zct_forget(&self, HString* s) {
    for (uint i = 0; i < self.zct_count; i++) {
        if (self.zct[i] == s) {
            self.zct[i] = null;
            break;
        }
    }
    s.flags.zct_queued   = false;
    s.flags.zct_deferred = false;
}

fn usz zct_set_hash(void* p) @inline => ((((usz)p >> 4) * 0x9E37_79B9_7F4A_7C15) >> 32);

/**
 * Note a frame slot the flush must treat as a holder. The slot is compared
 * against the queued pointers by value and never dereferenced: spare stack
 * capacity may hold the bits of a string already freed.
 */
fn void Heap.zct_hold(&self, TVal* slot) @inline {
    if (!slot.is_heap_allocated()) return;
    void* p = slot.get_heapptr();
    if (p == null) return;
    usz idx = zct_set_hash(p) & self.zct_set_mask;
    for (;;) {
        void* entry = self.zct_set[idx];
        if (entry == null) return;
        if (((usz)entry & ~(usz)1) == (usz)p) {
            self.zct_set[idx] = (void*)((usz)p | 1);
            return;
        }
        idx = (idx + 1) & self.zct_set_mask;
    }
}

fn bool Heap.zct_held(&self, HString* s) @inline {
    usz idx = zct_set_hash(s) & self.zct_set_mask;
    for (;;) {
        void* entry = self.zct_set[idx];
        if (entry == null) return false;
        if (((usz)entry & ~(usz)1) == (usz)s) return ((usz)entry & 1) != 0;
        idx = (idx + 1) & self.zct_set_mask;
    }
}

// Flush until the queue stops shrinking, for a full collection at a quiescent
// boundary: freeing a rope queues its parts behind the scanned range.
fn void Heap.zct_drain(&self) {
    for (uint queued = uint::max; self.zct_count != 0 && self.zct_count < queued;) {
        queued = self.zct_count;
        self.zct_flush(true);
    }
}

/**
 * Free the queued strings nothing holds. Each entry is dropped if it has an
 * owner again (a count above its table reference) or is pinned; kept if a live
 * frame slot holds it, or if the flush is not quiescent and it is a temp root
 * or deferred; and freed otherwise. The next threshold is twice the
 * survivors, with a floor.
 *
 * `quiescent` means what it means for the string sweeps: no native frame is
 * active, so no raw borrowed pointer can outlive its count.
 */
fn void Heap.zct_flush(&self, bool quiescent) {
    // Freeing runs weak-target and external-release hooks, which may queue
    // more strings; they wait for the next flush rather than nest.
    if (self.zct_flushing) return;
    self.zct_flushing = true;
    defer self.zct_flushing = false;
    if (self.zct_count == 0) {
        self.zct_threshold = ZCT_MIN_THRESHOLD;
        self.zct_bytes_threshold = ZCT_BYTES_THRESHOLD;
        return;
    }
    // The scratch set holds every queued pointer at a load below one half.
    uint want = 1;
    while (want < self.zct_count * 2) want <<= 1;
    if (self.zct_set == null || self.zct_set_mask + 1 < want) {
        if (self.zct_set != null) self.free_func(self.heap_udata, self.zct_set);
        self.zct_set = (void**)self.alloc_func(self.heap_udata, usz::size * (usz)want);
        if (self.zct_set == null) {
            self.zct_set_mask = 0;
            // Without the scan nothing can be freed safely; try again later.
            self.zct_threshold = self.zct_count * 2;
            self.zct_bytes_threshold = self.zct_bytes * 2;
            return;
        }
        self.zct_set_mask = want - 1;
    }
    mem::clear(self.zct_set, (sz)((usz)(self.zct_set_mask + 1) * usz::size));
    for (uint i = 0; i < self.zct_count; i++) {
        HString* s = self.zct[i];
        if (s == null) continue;
        usz idx = zct_set_hash(s) & self.zct_set_mask;
        while (self.zct_set[idx] != null) idx = (idx + 1) & self.zct_set_mask;
        self.zct_set[idx] = s;
    }
    if (self.scan_activation_slots_fn != null && self.curr_thread != null) {
        self.scan_activation_slots_fn(self.curr_thread, self);
    }

    uint kept = 0;
    ulong kept_bytes = 0;
    uint scanned = self.zct_count;
    for (uint i = 0; i < scanned; i++) {
        HString* s = self.zct[i];
        if (s == null) continue;
        HeapHeader* hdr = (HeapHeader*)s;
        uint table_reference = s.flags.is_interned ? 1u : 0u;
        if (hdr.is_pinned() || s.refcount > table_reference) {
            s.flags.zct_queued   = false;
            s.flags.zct_deferred = false;
            continue;
        }
        // A temp root guards a string a native frame borrows without a count.
        // Nothing clears the flag on a string, so it only holds while one runs.
        if ((hdr.is_temproot() && !quiescent) || self.zct_held(s) || (s.flags.zct_deferred && !quiescent)) {
            self.zct[kept++] = s;
            kept_bytes += (ulong)s.alloc_size();
            continue;
        }
        $if $feat(HEAP_VERIFY):
            uint frame; uint slot;
            if (self.is_in_activation_regs(hdr, &frame, &slot)) {
                io::eprintfn("[HEAP_VERIFY] zct_flush: string %p (refs=%d) still held by frame %d slot %d",
                             (void*)s, s.refcount, frame, slot);
                self.fatal("HEAP_VERIFY: freeing a string a register holds");
            }
            if (self.is_in_generator_saved_regs(hdr)) {
                self.fatal("HEAP_VERIFY: freeing a string a suspended generator holds");
            }
        $endif
        s.flags.zct_queued   = false;
        s.flags.zct_deferred = false;
        if (s.flags.is_interned) {
            self.str_table_remove(s);
        } else {
            self.large_string_unregister(s);
        }
        self.free_string(s);
    }
    // Entries the frees queued sit past the scanned range; keep them.
    for (uint i = scanned; i < self.zct_count; i++) {
        HString* s = self.zct[i];
        if (s == null) continue;
        self.zct[kept++] = s;
        kept_bytes += (ulong)s.alloc_size();
    }
    self.zct_count = kept;
    self.zct_bytes = kept_bytes;
    self.zct_threshold = max(kept * 2, ZCT_MIN_THRESHOLD);
    // Survivors a register still reads are re-queued by every flush, so the
    // byte trigger counts only what is queued beyond them.
    self.zct_bytes_threshold = kept_bytes + ZCT_BYTES_THRESHOLD;
}

/**
 * Drop a reference to whatever heap object, buffer, or string a TVal holds.
 * Any TVal is acceptable, since primitives are ignored. Call this before
 * overwriting a register or slot that may hold a heap pointer.
 */
fn void Heap.decref_tval(&self, TVal* tv) @inline {
    $if $feat(SCAN_POISON):
        self.reject_poison(tv, "decref_tval");
    $endif
    if (tv.is_refcounted() && !self.in_register_segment(tv)) {
        void* ptr = tv.get_heapptr();
        if (ptr != null) {
            self.decref((HeapHeader*)ptr);
        }
    }
}

fn void Heap.decref_slot(&self, hobject::PropValue* slot) @inline {
    TVal value = slot.get();
    self.decref_tval(&value);
}

fn void Heap.copy_slot_to_tval(&self, TVal* dst, hobject::PropValue* src) @inline {
    TVal value = src.get();
    self.tval_copy_ref(dst, &value);
}

fn void Heap.copy_tval_to_slot(&self, HObject* owner, hobject::PropValue* dst, TVal* src) @inline {
    self.store_slot_ref(owner, dst, src);
}

// The slot owns its value; a register destination releases the count after
// the store, a counted destination takes it over.
fn void Heap.move_slot_to_tval(&self, TVal* dst, hobject::PropValue* src) @inline {
    TVal value = src.get();
    self.shade_root_tval(value);
    self.decref_tval(dst);
    *dst = value;
    src.set_undefined();
    if (self.in_register_segment(dst)) self.decref_tval(&value);
}

// Copy a TVal from src to dst, keeping refcounts balanced. Increfs src, then
// decrefs the old dst value, then copies the bits. Does nothing when dst == src.
// A register destination only stores: it holds no count either way.
fn void Heap.tval_copy_ref(&self, TVal* dst, TVal* src) @inline {
    if (dst != src) {
        self.shade_root_tval(*src);
        if (self.in_register_segment(dst)) {
            *dst = *src;
            // A fresh string no holder has counted yet still needs its entry.
            if (src.is_refcounted() && src.get_heapptr() != null) {
                self.note_unowned((hstring::HString*)src.get_heapptr());
            }
            return;
        }
        // The incref comes first so that when src and dst hold the same object
        // at refcount 1, such as assigning one global to another, the decref
        // below cannot free it before the new reference is anchored.
        if (src.is_refcounted()) {
            void* ptr = src.get_heapptr();
            if (ptr != null) {
                ((HeapHeader*)ptr).incref();
            }
        }
        self.decref_tval(dst);
        *dst = *src;
    }
}

// Move a value between two slots and clear the source. Shade the incoming
// value before releasing the destination. A count moves with the value when
// both slots are counted holders; a register source gives the counted
// destination a fresh count, and a register destination releases the counted
// source's count after the store.
fn void Heap.move_tval_ref(&self, TVal* dst, TVal* src) @inline {
    if (dst == src) return;
    self.shade_root_tval(*src);
    bool dst_counted = !self.in_register_segment(dst);
    bool src_counted = !self.in_register_segment(src);
    if (dst_counted && !src_counted && src.is_refcounted()) {
        void* ptr = src.get_heapptr();
        if (ptr != null) ((HeapHeader*)ptr).incref();
    }
    self.decref_tval(dst);
    TVal value = *src;
    *dst = value;
    src.set_undefined();
    if (src_counted && !dst_counted && value.is_refcounted()) self.release_string((HString*)value.get_heapptr());
}

fn void Heap.store_builtin_result(&self, TVal* dst, TVal* result) @inline {
    self.move_tval_ref(dst, result);
}

// Move a TVal from a register into a slot of `owner`, handing src's reference
// to dst. The destination releases its old value and src becomes undefined.
// A primitive already in dst needs no decref, so the branch skips it. This is
// the hot global-slot write path used by PUTGLOBAL.
//
// Only the overwritten dst value decides whether a decref is owed. The move
// preserves src's refcount whether src is a heap value or a primitive.
fn void Heap.tval_move_slot_fast(&self, HObject* owner, hobject::PropValue* dst, TVal* src) @inline {
    self.write_barrier(owner, *src);
    // A register source holds no count, so the slot takes a fresh one.
    if (src.is_refcounted() && self.in_register_segment(src)) {
        void* ptr = src.get_heapptr();
        if (ptr != null) ((HeapHeader*)ptr).incref();
    }
    TVal old = dst.get();
    if (old.is_heap_allocated()) {
        void* ptr = old.get_heapptr();
        if (ptr != null) {
            self.decref((HeapHeader*)ptr);
        }
    }
    *dst = (hobject::PropValue)*src;
    src.set_undefined();
    self.slot_stored(owner, dst);
}

// ============================================================================
// Managed-object vectors
// ============================================================================

struct HeapObjectCursor {
    uint list;
    sz index;
    usz pool;
    pagepool::ObjPage* page;
    usz word;
    ulong bits;
}

const uint OBJECT_LIST_COUNT = 3;

// Teardown frees what a sweep in progress has condemned but not yet released:
// the object under bounded teardown and the dead objects of the page.
fn void Heap.free_sweep_pending(&self) {
    if (self.gc_free_object != null) {
        hobject::hobject_free(self.gc_free_object, self, true);
        self.gc_free_object = null;
    }
    pagepool::ObjPage* p = self.gc_sweep_page;
    if (p == null) return;
    pagepool::ObjectPool* pool = self.obj_pools[self.gc_sweep_pool];
    for (usz w = self.gc_sweep_word; w < pagepool::BITMAP_WORDS; w++) {
        for (ulong bits = self.gc_sweep_dead[w]; bits != 0; bits &= bits - 1) {
            hobject::hobject_free((HObject*)pool.block_at(p, (w << 6) + (usz)bits.ctz()), self, true);
        }
    }
    self.gc_sweep_page = null;
}

fn Vec{HeapHeader*}* Heap.object_list(&self, uint index) {
    switch (index) {
        case 0: return &self.objects_young;
        case 1: return &self.objects_old;
        default: return &self.gc_sweep_young;
    }
}

// Every node once: the vectors, skipping the gap a sweep in progress has opened
// in the one it compacts, then the allocated blocks of every object page. The
// dead objects of a page whose teardown is pending are not among them.
fn HeapHeader* Heap.next_object(&self, HeapObjectCursor* cursor) {
    while (cursor.list < OBJECT_LIST_COUNT) {
        Vec{HeapHeader*}* objects = self.object_list(cursor.list);
        if (objects == self.gc_sweep_vec && cursor.index == self.gc_sweep_write) cursor.index = self.gc_sweep_read;
        if (cursor.index < objects.len) return (*objects)[cursor.index++];
        cursor.list++;
        cursor.index = 0;
    }
    while (cursor.pool < OBJ_POOL_COUNT) {
        pagepool::ObjectPool* pool = self.obj_pools[cursor.pool];
        if (cursor.bits != 0) {
            usz g = (cursor.word << 6) + (usz)cursor.bits.ctz();
            cursor.bits &= cursor.bits - 1;
            return (HeapHeader*)pool.block_at(cursor.page, g);
        }
        if (cursor.page == null) {
            pool.sync();
            cursor.page = pool.pages;
            cursor.word = 0;
        } else if (++cursor.word == pagepool::BITMAP_WORDS) {
            cursor.page = cursor.page.next;
            cursor.word = 0;
        }
        if (cursor.page == null) {
            cursor.pool++;
            continue;
        }
        cursor.bits = pool.allocated_word(cursor.page, cursor.word);
    }
    return null;
}

// A pooled object is found through its page. Any other node joins the young
// vector carrying the current epoch: marked while a cycle is marking, and
// unmarked for the next cycle otherwise.
fn void Heap.register_allocation(&self, HeapHeader* header) @inline {
    if (!is_pooled(header)) {
        push_header(&self.objects_young, header);
        header.gc.mark = (char)self.gc_epoch;
    }
    self.shade_new_header(header);
}

// List.push reserves out of line on every call. The ASan build keeps it for
// the container annotations that guard the unused capacity.
macro void push_header(Vec{HeapHeader*}* list, HeapHeader* header) {
    $if !env::ADDRESS_SANITIZER:
        if (list.len < list.cap) {
            list.data[list.len++] = header;
            return;
        }
    $endif
    list.push(header);
}

fn void Heap.prepare_object_sweep(&self) {
    assert(self.gc_sweep_young.len == 0 && self.gc_sweep_page == null);
    foreach (pool : self.obj_pools) pool.begin_sweep(self.gc_kind == GcKind.MAJOR);
    self.gc_sweep_pool = 0;
    Vec{HeapHeader*} young = self.objects_young;
    self.objects_young = self.gc_sweep_young;
    self.gc_sweep_young = young;
    self.gc_sweep_vec = self.gc_kind == GcKind.MAJOR ? &self.objects_old : &self.gc_sweep_young;
    self.gc_sweep_read = 0;
    self.gc_sweep_write = 0;
}

// ============================================================================
// GC root registration
// ============================================================================

/**
 * Register a heap object as a GC root. Mark-and-sweep always treats roots as
 * reachable, so they are never freed.
 */
fn void Heap.register_gc_root(&self, HeapHeader* hdr) {
    self.gc_roots.push((void*)hdr);
    if (self.gc_phase == GcPhase.MARK && hdr != null) {
        self.mark_header(hdr);
    }
}

// ============================================================================
// Array.prototype.join cycle detection
// ============================================================================

// True when `obj` is already being joined further up the call stack, i.e.
// recursing into it would not terminate.
fn bool Heap.join_visited_has(&self, HObject* obj) {
    for (uint i = 0; i < self.join_visited_count; i++) {
        if (self.join_visited[i] == (void*)obj) return true;
    }
    return false;
}

// Mark `obj` as being joined. Returns false when the stack cannot grow, which
// callers must treat as a failure to enter rather than as "no cycle": pushing
// nothing would let the next level re-enter the same array unnoticed.
fn bool Heap.join_visited_push(&self, HObject* obj) {
    if (self.join_visited_count >= self.join_visited_capacity) {
        usz new_cap = self.join_visited_capacity > 0
                      ? (usz)self.join_visited_capacity * 2
                      : (usz)JOIN_VISITED_INITIAL_CAP;
        void* new_arr = self.realloc_func(self.heap_udata, self.join_visited, void*::size * new_cap);
        if (new_arr == null) return false;
        self.join_visited          = (void**)new_arr;
        self.join_visited_capacity = (uint)new_cap;
    }
    self.join_visited[self.join_visited_count++] = (void*)obj;
    return true;
}

// Unmark the innermost array being joined.
fn void Heap.join_visited_pop(&self) {
    if (self.join_visited_count > 0) self.join_visited_count--;
}

// ============================================================================
// GC marking: incremental tri-color traversal
// ============================================================================

/**
 * Store `v` into a property or element slot of `owner`, passing the write
 * barrier. Every object slot store goes through here;
 * PropValue's distinct type keeps a plain assignment from compiling.
 */
fn void Heap.store_slot(&self, HObject* owner, hobject::PropValue* slot, TVal v) @inline {
    *slot = (hobject::PropValue)v;
    self.write_barrier(owner, v);
    self.slot_stored(owner, slot);
}

/**
 * tval_copy_ref into a slot of `owner`, passing the write barrier.
 */
fn void Heap.store_slot_ref(&self, HObject* owner, hobject::PropValue* slot, TVal* src) @inline {
    TVal old = slot.get();
    if (src.is_refcounted()) {
        void* ptr = src.get_heapptr();
        if (ptr != null) ((HeapHeader*)ptr).incref();
    }
    self.write_barrier(owner, *src);
    self.decref_tval(&old);
    *slot = (hobject::PropValue)*src;
    self.slot_stored(owner, slot);
}

// A value was stored into `slot` of `owner`: a binding optimized code watches there may have
// changed (jit::opt_watch_store).
fn void Heap.slot_stored(&self, HObject* owner, hobject::PropValue* slot) @inline {
$if $feat(SLJIT):
    if (owner != null && owner.gc.bindings_watched) jit::opt_watch_store(self, owner, slot);
$endif
}

// The property at `idx` of `owner` changed its attributes or was deleted (jit::opt_watch_property).
fn void Heap.property_changed(&self, HObject* owner, uint idx, bool deleted) @inline {
$if $feat(SLJIT):
    if (owner.gc.bindings_watched) jit::opt_watch_property(self, owner, idx, deleted);
$endif
}

// `owner` gained an own symbol-keyed property or another [[Prototype]] (jit::opt_watch_holder_changed).
fn void Heap.holder_changed(&self, HObject* owner) @inline {
$if $feat(SLJIT):
    if (owner.gc.bindings_watched) jit::opt_watch_holder_changed(self, owner);
$endif
}

// A store cache was filled for the global binding at `slot` (jit::opt_note_stored).
fn void Heap.global_store_cached(&self, hobject::PropValue* slot) @inline {
$if $feat(SLJIT):
    jit::opt_note_stored(self, slot);
$endif
}

// Whether a binding at `idx` of `owner` is watched, so that no cache may store to it.
fn bool Heap.binding_watched(&self, HObject* owner, uint idx) @inline {
$if $feat(SLJIT):
    return owner.gc.bindings_watched && jit::opt_watching(self, owner, idx);
$else
    return false;
$endif
}

// A watched object changed: every realm's guard over its intrinsics re-verifies,
// since the object may belong to a realm other than the running one.
fn void Heap.watched_write(&self) @noinline {
    self.regexp_pristine = false;
    for (Realm* r = self.realms; r != null; r = r.next) r.state.regexp_pristine = false;
}

/**
 * Shade a newly stored traced value while incremental marking is active.
 * Every pointer store, including construction stores, uses this barrier, as
 * does every store of a counted string, which the owner's death releases.
 */
fn void Heap.write_barrier(&self, HObject* owner, TVal v) @inline {
    if (owner != null && owner.gc.watched) self.watched_write();
    if (v.is_refcounted()) needs_teardown(owner);
    if (self.gc_phase == GcPhase.MARK) {
        if (v.is_traced()) self.shade_value(v);
    } else if (owner != null && owner.gc.old && self.is_young_value(v)) {
        self.remember(owner);
    }
}

/**
 * mark_tval for a by-value TVal. Marking needs the value's address, and taking
 * it in an inlined barrier would pin a stack slot in every store site, which
 * costs a threaded handler its tail-call dispatch.
 */
fn void Heap.shade_value(&self, TVal v) @noinline {
    self.mark_tval(&v);
}

/**
 * The write barrier for a store of a node pointer rather than a TVal.
 */
fn void Heap.write_barrier_ptr(&self, HObject* owner, void* target) @inline {
    HeapHeader* header = (HeapHeader*)target;
    if (self.gc_phase == GcPhase.MARK) {
        self.mark_header(header);
    } else if (owner != null && owner.gc.old && header != null && !header.gc.old) {
        self.remember(owner);
    }
}

fn void Heap.shade_root_tval(&self, TVal value) @inline {
    if (self.gc_phase == GcPhase.MARK && value.is_traced()) self.mark_tval(&value);
}

fn void Heap.shade_root_object(&self, HObject* value) @inline {
    if (self.gc_phase == GcPhase.MARK && value != null) self.mark_hobject(value);
}

// A store into a slot only the compiled-function root scan reaches: a constant
// or a prototype an inline cache retains. A minor cycle skips that scan, so a
// young node is recorded for the next cycle to mark.
fn void Heap.root_store_tval(&self, TVal value) @inline {
    if (!value.is_object() && !value.is_buffer() && !value.is_bigint()) return;
    self.root_store_header((HeapHeader*)value.get_heapptr());
}

fn void Heap.root_store_object(&self, HObject* value) @inline {
    self.root_store_header((HeapHeader*)value);
}

fn void Heap.root_store_header(&self, HeapHeader* header) @inline {
    if (header == null) return;
    if (self.gc_phase == GcPhase.MARK) {
        self.mark_header(header);
    } else if (!header.gc.old) {
        self.gc_young_roots.push((HObject*)header);
    }
}

fn void Heap.shade_root_env(&self, void* value) @inline {
    if (self.gc_phase == GcPhase.MARK && value != null) self.mark_env_chain(value);
}

fn void Heap.shade_root_generator_state(&self, GeneratorState* value) @inline {
    if (self.gc_phase != GcPhase.MARK || value == null || value.gc_mark_epoch == self.gc_mark_epoch) return;
    value.gc_mark_epoch = self.gc_mark_epoch;
    value.gc_gray_queued = true;
    gs_acquire(value);
    value.gc_gray_next = null;
    if (self.gc_gen_gray_tail != null) {
        self.gc_gen_gray_tail.gc_gray_next = value;
    } else {
        self.gc_gen_gray_head = value;
    }
    self.gc_gen_gray_tail = value;
}

fn void Heap.restart_vm_root_scan(&self) @inline {
    if (self.gc_phase != GcPhase.MARK) return;
    self.gc_vm_root_cursor = 0;
    if (self.gc_root_stage > 0) self.gc_root_stage = 0;
}

fn void Heap.shade_new_header(&self, HeapHeader* value) @inline {
    if (self.gc_phase != GcPhase.MARK || value == null) return;
    self.gc_set_marked(value);
    if (value.is_object()) self.gray_push((HObject*)value);
}

/**
 * Assign `value` to an internal field of `owner`, such as a promise's result or
 * an iterator's target, and run the barrier that matches the field: the TVal
 * form for a TVal, the pointer form for a node pointer. TVal fields own their
 * string references; replacement acquires the new value before release.
 */
macro void Heap.@set_edge(&self, HObject* owner, #field, value) {
    $switch $Typeof(value):
        $case TVal:
            TVal edge = value;
            self.tval_copy_ref(&(#field), &edge);
            self.write_barrier(owner, edge);
        $default:
            #field = value;
            self.write_barrier_ptr(owner, (void*)value);
    $endswitch
}

// The observed-prototype guards stay inline; the uncommon epoch update is
// shared across layout and prototype mutations instead of cloned at each site.
// Moving the epoch voids every cache that observed `cause`, so it is unobserved
// until a cache is filled over it again: an object that keeps changing moves
// the epoch once per cache fill, not once per change.
fn void Heap.bump_prototype_epoch(&self, HObject* cause) @noinline {
    self.prototype_epoch++;
    cause.gc.prototype_observed = false;
}

// The sweep frees an observed object, whose address a read cache may still name as a first link
// and a later object may take. Every such cache was filled before marking ended, since nothing
// reaches the object after that, so moving the epoch once per sweep voids them all.
fn void Heap.folded_object_died(&self) @noinline {
    self.folded_epoch++;
}

fn void Heap.observed_object_died(&self) @noinline {
    if (self.observed_death_cycle == self.gc_cycles + 1) return;
    self.observed_death_cycle = self.gc_cycles + 1;
    self.prototype_epoch++;
}

/**
 * [[SetPrototypeOf]] and construction stores pass the incremental insertion
 * barrier so a marker that already scanned the object sees the new prototype.
 */
fn void Heap.set_prototype(&self, HObject* obj, HObject* proto) @inline {
    if (obj.gc.prototype_observed && obj.prototype != proto) self.bump_prototype_epoch(obj);
    if (obj.prototype != proto) self.holder_changed(obj);
    if (obj == self.index_clean_proto) self.index_clean_proto = null;
    if (@unlikely(self.realms != null)) self.invalidate_inactive_array_indices(obj);
    // An empty ordinary object starts at its root shape, so the first property a constructor adds
    // is a transition caches can hold.
    if (obj.shape_id == 0 && hobject::root_class_word(obj) == hobject::PLAIN_CLASS_WORD) {
        obj.shape_id = self.plain_root_shape();
    }
    obj.prototype = proto;
    self.write_barrier_ptr(obj, proto);
}

/**
 * Queue an object for tracing. The queue is a stack: an object pushed while
 * its parent is scanned is scanned next, while the header the mark just wrote
 * is still in cache. Scanning oldest-first visited a large tree breadth-first,
 * and by the time an object came up its header had long been evicted, so
 * every object cost two misses instead of one.
 */
fn void Heap.gray_push(&self, HObject* obj) {
    self.marked_obj_count++;
    self.gc_gray.push(obj);
    self.gray_count++;
}

/**
 * Remove the most recently queued gray object. Returns null when the queue is
 * empty.
 */
fn HObject* Heap.gray_pop(&self) {
    if (self.gc_gray.len == 0) return null;
    self.gray_count--;
    return self.gc_gray.items[--self.gc_gray.len];
}

/**
 * Mark the value a TVal holds as reachable. An object is marked and pushed onto
 * the gray queue so its children are visited. Strings and bigints have no
 * outgoing edges, so they are only marked.
 */
// A poisoned slot is one no writer ever reached, or one whose owner was freed
// while the marker still had a path to it. The payload is not a heap address, so
// following it stamps the reachable bit into whatever now occupies that address.
fn void Heap.reject_poison(&self, TVal* v, ZString where) @feat(SCAN_POISON) {
    if (v.is_poison()) {
        io::eprintf("[scan-poison] %s: slot %p holds the poison fill\n", where, v);
        self.fatal("scan-poison: poisoned slot reached the collector");
    }
}

// Same check for a pointer field that holds the fill because no writer reached
// it: casting such a pointer to a HeapHeader and reading its flags is the write
// this rejects.
fn void Heap.reject_poison_ptr(&self, void* ptr, ZString where) @feat(SCAN_POISON) {
    if ((usz)ptr == (usz)types::POISON_PAYLOAD) {
        io::eprintf("[scan-poison] %s: pointer %p holds the poison fill\n", where, ptr);
        self.fatal("scan-poison: poisoned pointer reached the collector");
    }
}

// A live string at or below its table level has no counted holder, so only a
// register or a native borrow can be keeping it; the zero-count table must have
// it queued, or no flush will ever look at it again. A native frame may hold
// a fresh string it has not stored yet.
fn void Heap.verify_string_owner(&self, HString* value) @feat(GC_VERIFY) {
    if (value == null || self.native_frame_depth != 0) return;
    if (((HeapHeader*)value).is_pinned()) return;
    uint table_reference = value.flags.is_interned ? 1u : 0u;
    if (value.refcount <= table_reference && !value.flags.zct_queued) {
        io::eprintfn("[GC_VERIFY] live string is neither counted nor queued: refs=%d interned=%d bytes=%d",
            value.refcount, (int)value.flags.is_interned, value.length);
        self.fatal("GC_VERIFY: unowned live string");
    }
}

fn void Heap.mark_tval(&self, TVal* v) {
    gcprofile::gcprof_mark();
    self.mark_work_last++;
    $if $feat(SCAN_POISON):
        self.reject_poison(v, "mark_tval");
    $endif
    if (v.is_object()) {
        self.mark_hobject((HObject*)v.get_heapptr());
    } else if (v.is_string()) {
        HString* s = (HString*)v.get_heapptr();
        if (s != null) {
            $if $feat(GC_VERIFY):
                self.verify_string_owner(s);
            $endif
        }
    } else if (v.is_bigint() || v.is_buffer()) {
        self.mark_header((HeapHeader*)v.get_heapptr());
    } else if (v.is_envref()) {
        // A saved internal environment reference. Trace its whole chain; the
        // epoch check inside mark_env_chain dedups shared ancestors.
        self.mark_env_chain(v.get_heapptr());
    }
}

/**
 * Mark the `bindings` HObject of every EnvRecord in a scope chain.
 *
 * An EnvRecord is a pool-allocated cell and its `bindings` object is an
 * ordinary heap node. Marking only the innermost link roots one scope and
 * leaves every enclosing one collectible: a closure suspended over
 * `outer -> middle -> inner` survives a sweep with `inner.bindings` intact and
 * `outer.bindings` freed, and the first GETVAR walking past `inner` reads a
 * recycled pool block, which surfaces as HObject.get_shape under find_prop_idx.
 *
 * Whoever roots a scope chain roots the whole chain, so callers must never mark
 * `env.bindings` directly. mark_activation_envs in vm_core.c3 does this walk for
 * live frames; this is the counterpart for closures, generator objects, and
 * suspended GeneratorStates.
 *
 * The walk is first-visit: a cell whose mark_epoch already equals the heap's
 * current epoch was traced earlier this cycle, so the chain above it was too,
 * and the loop stops. Shared chains are therefore visited once per collection
 * rather than once per closure, and the traversal is iterative so chain depth
 * cannot grow the C stack.
 *
 * `env_ptr` is an opaque EnvRecord*, since heap.c3 cannot import env.c3, which
 * imports heap.c3. The typed field reads happen in hobject.c3.
 */
fn void Heap.mark_env_chain(&self, void* env_ptr) {
    if (self.gc_phase == GcPhase.MARK && !self.gc_oracle_running) {
        self.queue_env(env_ptr);
        return;
    }
    void* cur = env_ptr;
    while (cur != null) {
        $if $feat(SCAN_POISON):
            self.reject_poison_ptr(cur, "mark_env_chain");
        $endif
        // Only an allocated cell has meaningful bindings/heap. A free cell or a
        // stale pointer into a recycled cell must stop the walk before either
        // is read; verification builds report it rather than walking on.
        if (!hobject::env_record_is_allocated(cur)) {
            $if $feat(HEAP_VERIFY):
                io::eprintf("[HEAP_VERIFY]   ERROR mark_env_chain: %p is not an allocated EnvRecord\n", cur);
            $endif
            break;
        }
        $if $feat(HEAP_VERIFY):
            if (!hobject::env_pool_contains(self, cur)) {
                io::eprintf("[HEAP_VERIFY]   ERROR mark_env_chain: %p is not in this heap's pool\n", cur);
                break;
            }
        $endif
        if (hobject::env_record_get_epoch(cur) == self.env_mark_epoch) {
            break;
        }
        hobject::env_record_set_epoch(cur, self.env_mark_epoch);
        self.mark_work_last++;
        HObject* bindings = hobject::env_record_bindings(cur);
        if (bindings != null) { self.mark_hobject(bindings); }
        cur = hobject::env_record_parent(cur);
    }
}

fn void Heap.queue_env(&self, void* env_ptr) {
    if (env_ptr == null || !hobject::env_record_is_allocated(env_ptr)) return;
    if (hobject::env_record_get_epoch(env_ptr) == self.env_mark_epoch) return;
    hobject::env_record_set_epoch(env_ptr, self.env_mark_epoch);
    hobject::env_record_set_gray_next(env_ptr, null);
    if (self.gc_env_gray_tail != null) {
        hobject::env_record_set_gray_next(self.gc_env_gray_tail, env_ptr);
    } else {
        self.gc_env_gray_head = env_ptr;
    }
    self.gc_env_gray_tail = env_ptr;
}

fn bool Heap.scan_env_step(&self) {
    void* env_ptr = self.gc_env_gray_head;
    if (env_ptr == null) {
        if (self.gc_aux_env_cursor.block == null) return false;
        hobject::env_pool_mark_slice(self, 1);
        return true;
    }
    self.gc_env_gray_head = hobject::env_record_gray_next(env_ptr);
    if (self.gc_env_gray_head == null) self.gc_env_gray_tail = null;
    hobject::env_record_set_gray_next(env_ptr, null);
    HObject* bindings = hobject::env_record_bindings(env_ptr);
    if (bindings != null) self.mark_hobject(bindings);
    self.queue_env(hobject::env_record_parent(env_ptr));
    return true;
}

// Push a native scoped environment root: `root` is a C3 local that now
// protects `env` (an EnvRecord the GC could not otherwise reach) until the
// matching pop. The GC traces env_roots on every collection.
fn void Heap.push_env_root(&self, EnvRoot* root, void* env) {
    root.env = env;
    root.previous = self.env_roots;
    self.env_roots = root;
    self.shade_root_env(env);
}

// Remove `root` from the native environment-root stack. Removal is LIFO.
fn void Heap.pop_env_root(&self, EnvRoot* root) {
    $if $feat(HEAP_VERIFY):
        if (self.env_roots != root) {
            io::eprintf("[HEAP_VERIFY] env root popped out of order\n");
        }
    $endif
    if (self.gc_root_env_cursor == root) self.gc_root_env_cursor = root.previous;
    self.env_roots = root.previous;
}

fn void Heap.push_object_root(&self, ObjectRoot* root, HObject* object) {
    root.object = object;
    root.previous = self.object_roots;
    self.object_roots = root;
    self.shade_root_object(object);
}

fn void Heap.pop_object_root(&self, ObjectRoot* root) {
    assert(self.object_roots == root);
    if (self.gc_root_object_cursor == root) self.gc_root_object_cursor = root.previous;
    self.object_roots = root.previous;
}

fn void Heap.push_value_root(&self, ValueRoot* root, TVal value) {
    root.value.set_undefined();
    self.tval_copy_ref(&root.value, &value);
    root.previous = self.value_roots;
    self.value_roots = root;
}

fn void Heap.pop_value_root(&self, ValueRoot* root) {
    assert(self.value_roots == root);
    if (self.gc_root_value_cursor == root) self.gc_root_value_cursor = root.previous;
    self.value_roots = root.previous;
    self.decref_tval(&root.value);
    root.value.set_undefined();
}

// Mark everything a suspended GeneratorState references. Both generator objects
// and the async/await resume and reject builtins go through here.
fn void Heap.mark_generator_state_full(&self, GeneratorState* gs) {
    if (gs == null) return;
    // These edges belong to the state, which can outlive one owner object.
    if (gs.saved_regs != null) {
        for (uint i = 0; i < gs.num_regs; i++) {
            self.mark_tval(&gs.saved_regs[i]);
        }
    }
    // The suspended body's scope chains in full: it resumes with these as its
    // environment and will read enclosing scopes.
    self.mark_env_chain(gs.var_env);
    self.mark_env_chain(gs.lex_env);
    self.mark_tval(&gs.this_binding);
    self.mark_tval(&gs.resume_value);
    self.mark_tval(&gs.throw_value);
    self.mark_tval(&gs.return_value);
    // Async yield* delegation state, held across suspensions.
    self.mark_tval(&gs.ays_received);
    self.mark_tval(&gs.ays_next_method);
    // A body suspended inside a for-in owns the enumeration state, which moves
    // here at every yield, and the target's temproot pin does not survive a
    // safepoint GC. Marking it here is the same reason mark_activation_fields
    // marks a running frame's chain: otherwise the object being enumerated is
    // swept while the generator sleeps, and resuming reads freed memory.
    ForInState* gfi = (ForInState*)gs.forin;
    while (gfi != null) {
        if (gfi.target != null) { self.mark_hobject(gfi.target); }
        gfi = gfi.parent;
    }
    // Same for the catcher chain, for the same reason mark_activation_fields
    // marks a running frame's. A body suspended inside a finally that is routing
    // a throw parks the exception in Catcher.thrown_val, where nothing else
    // references it: the registers are saved but the value is not among them,
    // and the frame that owned the chain is gone. Without this it is swept while
    // the generator sleeps.
    if (gs.cat != null && self.catcher_chain_fn != null) {
        self.catcher_chain_fn(self, gs.cat, CATCHER_CHAIN_MARK);
    }
    if (gs.delegated_iter != null) {
        self.mark_hobject((HObject*)gs.delegated_iter);
    }
    // The function the body was created from. GEN_START and every resume read it
    // to fill the activation's borrowed callee slot, and a suspended generator
    // can outlive every other reference to the function: `.next()` keeps only
    // the instance, and the instance holds no back-pointer to it.
    if (gs.func_obj != null) {
        self.mark_hobject((HObject*)gs.func_obj);
    }
    if (gs.async_promise != null) {
        self.mark_hobject((HObject*)gs.async_promise);
    }
    // The instance owns the state and normally marks it, so this back-edge runs
    // the other way. An async generator driven only by its own machinery has no
    // JS-visible reference left, since `g().next()` drops the instance at once
    // and the only remaining path is a reaction closure on the awaited promise.
    // Without this the instance is swept while its request queue is still being
    // serviced, and the recycled memory reads back as a live promise.
    if (gs.gen_obj != null) {
        self.mark_hobject((HObject*)gs.gen_obj);
    }
    // The in-flight request is already off the queue, so the loop below misses
    // it. Between the dequeue and the settle this field is its only root apart
    // from a C3 local, and losing it frees the promise about to be settled.
    if (gs.ag_root_promise != null) {
        self.mark_hobject((HObject*)gs.ag_root_promise);
    }
    self.mark_tval(&gs.ag_current_value);
    self.mark_hobject((HObject*)gs.async_job);
    if (gs.resume_wrapper != null) {
        self.mark_hobject((HObject*)gs.resume_wrapper);
    }
    // Every queued request holds a completion value and the promise it will
    // settle, both of which stay reachable while it waits.
    AsyncGenRequest* req = gs.agr_head;
    while (req != null) {
        self.mark_tval(&req.value);
        if (req.capability != null) {
            self.mark_hobject((HObject*)req.capability);
        }
        req = req.next;
    }
}

fn void Heap.mark_generator_state(&self, GeneratorState* gs) {
    if (self.gc_phase == GcPhase.MARK && !self.gc_oracle_running) {
        self.shade_root_generator_state(gs);
    } else {
        self.mark_generator_state_full(gs);
    }
}

/**
 * Mark an HObject reachable and queue it for tracing. Does nothing if it
 * is already marked.
 */
fn void Heap.mark_hobject(&self, HObject* obj) {
    if (obj == null) { return; }
    $if $feat(SCAN_POISON):
        self.reject_poison_ptr((void*)obj, "mark_hobject");
    $endif
    self.mark_header((HeapHeader*)obj);
}

// The object class selects the active member of the calendar/identifier union.
fn void Heap.mark_temporal(&self, HObjectTemporal* t, ObjClass kind) {
    if (t.big_ns != null) {
        self.mark_header((HeapHeader*)t.big_ns);
    }
    $if $feat(GC_VERIFY):
        if (kind == ObjClass.TEMPORAL_TIMEZONE) self.verify_string_owner(t.identifier.borrow());
    $endif
    if (t.timezone != null) { self.mark_hobject(t.timezone); }
}

/**
 * Pop objects off the gray queue and follow their outgoing references: the
 * prototype, named properties, array elements, wrapped primitive, and
 * environment bindings.
 *
 * mark_tval and mark_hobject push each newly discovered object back onto the
 * stack, so the loop reaches every reachable object. Being iterative, it has no
 * depth limit and cannot overflow the C stack.
 */
fn void Heap.drain_gray(&self) {
    while (self.gray_count > 0) {
        HObject* obj = self.gray_pop();
        $if $feat(GC_VERIFY): self.verify_shape_root(obj); $endif

        if (obj.prototype != null) {
            self.mark_hobject(obj.prototype);
        }

        hobject::PropValue* pv = obj.prop_values();
        for (uint i = 0; i < obj.prop_count; i++) {
            TVal value = pv[i].get();
            self.mark_tval(&value);
        }

        hobject::PropValue* ap = obj.array_part();
        if (ap != null && obj.array_used > 0) {
            for (uint i = 0; i < obj.array_size; i++) {
                TVal value = ap[i].get();
                self.mark_tval(&value);
            }
        }

        // Fields that only some subtypes have.
        switch (obj.flags.obj_class) {
            case ObjClass.FUNCTION:
            case ObjClass.THREAD:
                // Bound functions leave var_env, lex_env, captured_this, and
                // captured_new_target unset, so only the bound_* fields matter.
                if (obj.flags.is_bound) {
                    self.mark_tval(&(*obj.extra_ptr()).func.bound.target);
                    self.mark_tval(&(*obj.extra_ptr()).func.bound.this_arg);
                    if ((*obj.extra_ptr()).func.bound.args != null) {
                        self.mark_hobject((*obj.extra_ptr()).func.bound.args);
                    }
                    break;
                }
                // The async/await resume and reject builtins keep a
                // GeneratorState* in var_env rather than an EnvRecord*. Walking
                // it as an EnvRecord would read gs.func, a CompiledFunction*,
                // through the bindings offset and mark a non-HObject pointer.
                // Marking the GeneratorState covers the real var_env and lex_env.
                if (obj.flags.is_async_state) {
                    GeneratorState* gs = (GeneratorState*)(*obj.extra_ptr()).func.var_env;
                    self.mark_generator_state(gs);
                    break;
                }
                // A closure's captured scope chain, in full: reading an outer
                // variable after a sweep that only rooted the innermost link
                // dereferences a recycled EnvRecord.bindings.
                self.mark_env_chain((void*)(*obj.extra_ptr()).func.var_env);
                self.mark_env_chain((void*)(*obj.extra_ptr()).func.lex_env);
                if ((*obj.extra_ptr()).func.capture_refs != null
                    && (*obj.extra_ptr()).func.comp_func != null) {
                    uint capture_count = (*obj.extra_ptr()).func.comp_func.capture_count;
                    hobject::CaptureRef* refs = (*obj.extra_ptr()).func.capture_refs;
                    for (uint i = 0; i < capture_count; i++) {
                        if (refs[i].is_value) { self.mark_tval(&refs[i].value); }
                        else if (refs[i].owner != null) { self.mark_hobject(refs[i].owner); }
                    }
                }
                self.mark_tval(&(*obj.extra_ptr()).func.captured_this);
                if ((*obj.extra_ptr()).func.captured_new_target != null) {
                    self.mark_hobject((*obj.extra_ptr()).func.captured_new_target);
                }
                break;
            case ObjClass.GENERATOR:
                self.mark_env_chain((void*)(*obj.extra_ptr()).gen.var_env);
                self.mark_env_chain((void*)(*obj.extra_ptr()).gen.lex_env);
                // Mark GeneratorState fields for suspended generators
                GeneratorState* gs = (GeneratorState*)(*obj.extra_ptr()).gen.generator_data;
                self.mark_generator_state(gs);
                break;
            case ObjClass.PROXY:
                // Keep [[ProxyTarget]] and [[ProxyHandler]] alive.
                if ((*obj.extra_ptr()).proxy.target != null) {
                    self.mark_hobject((*obj.extra_ptr()).proxy.target);
                }
                if ((*obj.extra_ptr()).proxy.handler != null) {
                    self.mark_hobject((*obj.extra_ptr()).proxy.handler);
                }
                break;
            case ObjClass.PROMISE:
                self.mark_tval(&(*obj.extra_ptr()).promise.result);
                self.mark_hobject((*obj.extra_ptr()).promise.reactions_head);
                self.mark_hobject((*obj.extra_ptr()).promise.reactions_tail);
                break;
            case ObjClass.ASYNC_CONTINUATION:
                self.mark_generator_state((*obj.extra_ptr()).async_cont.state);
                self.mark_hobject((*obj.extra_ptr()).async_cont.next);
                break;
            case ObjClass.PROMISE_REACTION:
                for (uint i = 0; i < 3; i++) self.mark_tval(&(*obj.extra_ptr()).reaction.values[i]);
                self.mark_hobject((*obj.extra_ptr()).reaction.next);
                break;
            case ObjClass.ARRAYBUFFER:
                // Views chained off the buffer live as long as it does.
                HObject* view_walk = (*obj.extra_ptr()).ab.views_head;
                while (view_walk != null) {
                    self.mark_hobject(view_walk);
                    view_walk = (*view_walk.extra_ptr()).view.next_view;
                }
                break;
            case ObjClass.DATAVIEW:
            case ObjClass.INT8ARRAY:
            case ObjClass.UINT8ARRAY:
            case ObjClass.UINT8CLAMPEDARRAY:
            case ObjClass.INT16ARRAY:
            case ObjClass.UINT16ARRAY:
            case ObjClass.INT32ARRAY:
            case ObjClass.UINT32ARRAY:
            case ObjClass.FLOAT16ARRAY:
            case ObjClass.FLOAT32ARRAY:
            case ObjClass.FLOAT64ARRAY:
            case ObjClass.BIGINT64ARRAY:
            case ObjClass.BIGUINT64ARRAY:
                if ((*obj.extra_ptr()).view.buffer != null) {
                    self.mark_hobject((*obj.extra_ptr()).view.buffer);
                }
                break;
            case ObjClass.BOOLEAN:
            case ObjClass.BIGINT:
            case ObjClass.NUMBER:
            case ObjClass.STRING:
            case ObjClass.DATE:
                self.mark_tval(&(*obj.extra_ptr()).prim.primitive_value);
                break;
            case ObjClass.HOST:
                // Hand the payload to the class's own mark callback so values
                // it holds stay reachable. A class with no JS values in its
                // payload registers a null gc_mark and costs one branch.
                HostClassEntry* hc = self.host_class_at((*obj.extra_ptr()).host.class_id);
                if (hc != null && hc.gc_mark != null) {
                    HostClassMarkFn mark_fn = (HostClassMarkFn)hc.gc_mark;
                    mark_fn((*obj.extra_ptr()).host.payload, self, hc.udata);
                }
                break;
            case ObjClass.ARRAY_ITERATOR:
            case ObjClass.MAP_ITERATOR:
            case ObjClass.SET_ITERATOR:
                // extra.iter.target holds the iterated object for these three
                // classes.
                if ((*obj.extra_ptr()).iter.target != null) {
                    self.mark_hobject((*obj.extra_ptr()).iter.target);
                }
                break;
            case ObjClass.STRING_ITERATOR:
                $if $feat(GC_VERIFY):
                    self.verify_string_owner((*obj.extra_ptr()).str_iter.string.borrow());
                $endif
                break;
            case ObjClass.REGEXP_STRING_ITERATOR:
                $if $feat(GC_VERIFY):
                    self.verify_string_owner((*obj.extra_ptr()).regexp_iter.string.borrow());
                $endif
                if ((*obj.extra_ptr()).regexp_iter.regexp != null) {
                    self.mark_hobject((*obj.extra_ptr()).regexp_iter.regexp);
                }
                break;
            case ObjClass.WRAP_FOR_VALID_ITERATOR:
                if ((*obj.extra_ptr()).wrap_iter.iterated != null) {
                    self.mark_hobject((*obj.extra_ptr()).wrap_iter.iterated);
                }
                self.mark_tval(&(*obj.extra_ptr()).wrap_iter.next_method);
                break;
            case ObjClass.ITERATOR_HELPER:
                if ((*obj.extra_ptr()).iter_helper.underlying != null) {
                    self.mark_hobject((*obj.extra_ptr()).iter_helper.underlying);
                }
                self.mark_tval(&(*obj.extra_ptr()).iter_helper.next_method);
                self.mark_tval(&(*obj.extra_ptr()).iter_helper.callback);
                if ((*obj.extra_ptr()).iter_helper.inner_iter != null) {
                    self.mark_hobject((*obj.extra_ptr()).iter_helper.inner_iter);
                }
                self.mark_tval(&(*obj.extra_ptr()).iter_helper.inner_next);
                if ((*obj.extra_ptr()).iter_helper.buffer != null) {
                    self.mark_hobject((*obj.extra_ptr()).iter_helper.buffer);
                }
                break;
            case ObjClass.GETTER_SETTER:
                self.mark_tval(&(*obj.extra_ptr()).gs.getter);
                self.mark_tval(&(*obj.extra_ptr()).gs.setter);
                break;
            case ObjClass.ERROR:
                self.mark_tval(&(*obj.extra_ptr()).err.captured_stack);
                break;
            case ObjClass.TEMPORAL_DURATION:
            case ObjClass.TEMPORAL_PLAIN_DATE:
            case ObjClass.TEMPORAL_PLAIN_TIME:
            case ObjClass.TEMPORAL_PLAIN_DATETIME:
            case ObjClass.TEMPORAL_PLAIN_YEARMONTH:
            case ObjClass.TEMPORAL_PLAIN_MONTHDAY:
            case ObjClass.TEMPORAL_INSTANT:
            case ObjClass.TEMPORAL_TIMEZONE:
            case ObjClass.TEMPORAL_ZONEDDATETIME:
                self.mark_temporal(&(*obj.extra_ptr()).temporal, obj.flags.obj_class);
                break;
            default:
                break;
        }

    }
}

/**
 * Mark every GC root: the registered roots, built-in prototypes, the VM value
 * stack, and the string references found along the way. Transitive marking runs
 * through the gray queue, so there is no recursion or depth limit.
 */
fn void Heap.mark_roots(&self) {
    self.mark_realm_roots();
    for (ObjectRoot* r = self.object_roots; r != null; r = r.previous) {
        self.mark_hobject(r.object);
    }
    for (ValueRoot* r = self.value_roots; r != null; r = r.previous) {
        self.mark_tval(&r.value);
    }
    // Native scoped environment roots: an EnvRecord held only in a C3 local
    // across a GC-capable call. Traced first so their whole chains are marked
    // before the gray queue drains.
    for (EnvRoot* r = self.env_roots; r != null; r = r.previous) {
        self.mark_env_chain(r.env);
    }

    for (uint i = 0; i < (uint)self.gc_roots.len; i++) {
        HeapHeader* hdr = (HeapHeader*)self.gc_roots[(sz)i];
        self.mark_header(hdr);
    }

    // Values the C ABI's host holds handles to.
    if (self.capi_mark != null) self.capi_mark(self.capi_roots);

    // Promoted builtin function objects. A promoted builtin is frequently
    // reachable from nothing else -- the LIGHTFUNC value the program holds
    // carries only an index, not the pointer -- so the cache is its sole root.
    // Sweeping one while the cache still names it would leave a dangling
    // pointer that the next promotion of that ordinal would hand straight back
    // to script.
    if (self.promoted_builtins != null) {
        for (uint i = 0; i < self.promoted_builtin_capacity; i++) {
            HObject* pf = self.promoted_builtins[i];
            if (pf != null) { self.mark_hobject(pf); }
        }
    }

    self.mark_intrinsics(&self.realm_state);
    // Values on loan to an add-on stay alive for the duration of its call.
    for (uint i = 0; i < self.addon_handle_count; i++) {
        self.mark_tval(&self.addon_handles[i]);
    }
    // Every registered host class's prototype is a root, so add-ons need no
    // engine-side field of their own.
    for (uint i = 0; i < self.host_class_count; i++) {
        if (self.host_classes[i].proto != null) { self.mark_hobject(self.host_classes[i].proto); }
        if (self.host_classes[i].ctor != null) { self.mark_hobject(self.host_classes[i].ctor); }
    }
    // Every live slot on the VM value stack, from base to top, can reference a
    // heap object or string.
    if (self.valstack_base != null && self.valstack_top_ptr != null) {
        TVal* top = *self.valstack_top_ptr;
        TVal* scan = self.valstack_base;
        while (scan < top) {
            self.mark_tval(scan);
            scan++;
        }
    }

    // A queued promise job holds its handler, argument, and downstream promise
    // until the drain. None of those sit on the VM stack, so each live triplet
    // is marked here.
    if (self.microtask_queue != null) {
        for (uint i = self.microtask_head * 3; i < self.microtask_count * 3; i++) {
            self.mark_tval(&self.microtask_queue[i]);
        }
    }

    // A promise queued for unhandled-rejection reporting is frequently
    // referenced by nothing else, so this list is its only root until the
    // drain ends and the report is made.
    if (self.unhandled_rejections != null) {
        for (uint i = 0; i < self.unhandled_count; i++) {
            self.mark_tval(&self.unhandled_rejections[i]);
        }
    }

    // Atomics.waitAsync waiters keep their pending promise alive.
    for (uint i = 0; i < self.async_waiter_count; i++) {
        if (self.async_waiters[i].promise != null) self.mark_hobject(self.async_waiters[i].promise);
    }

    // CompiledFunctions live in their own tracking array rather than the GC
    // heap, so the strings and objects their constant pools and inline caches
    // reference are rooted here.
    for (uint fi = 0; fi < self.compiled_func_count; fi++) {
        bytecode::CompiledFunction* cf = (bytecode::CompiledFunction*)self.compiled_funcs[fi];
        if (cf == null) { continue; }
        if (cf.constants != null) {
            for (uint ci = 0; ci < cf.const_count; ci++) {
                self.mark_tval(&cf.constants[ci]);
            }
        }
        // Property IC entries cache a proto object and a key string.
        if (cf.ic_entries != null && cf.ic_count > 0) {
            hobject::ICEntry* ics = (hobject::ICEntry*)cf.ic_entries;
            for (uint ii = 0; ii < cf.ic_count; ii++) {
                hobject::ICEntry* ie = &ics[ii];
                self.mark_hobject(hobject::ic_cached_proto(ie));
                self.mark_ic_protos(ie);
            }
        }
    }

    for (uint i = 0; i < self.checkpoint_count; i++) {
        self.mark_tval(&self.checkpoint_entries[i].value);
    }

    // Per-call activation envs, which nothing else roots.
    if (self.mark_activations_fn != null && self.curr_thread != null) {
        self.mark_activations_fn(self.curr_thread, self);
    }

    // In-flight error and generator state held directly on the heap.
    self.mark_tval(&self.error_value);
    self.mark_tval(&self.yield_value);
    foreach (&v : self.host_exotic_hold) self.mark_tval(v);
    if (self.module_waiters != null) self.mark_hobject(self.module_waiters);
    for (uint i = 0; i < self.host_vals_len; i++) {
        if (self.host_vals[i].is_traced()) self.mark_tval(&self.host_vals[i]);
    }
    self.mark_generator_state(self.resume_gen);
    self.mark_generator_state(self.gen_initial_gs);

    // While param-init runs, the generator object under construction is not yet
    // in any register or stack slot, so this field is its only root.
    if (self.gen_initial_obj != null) {
        self.mark_hobject((HObject*)self.gen_initial_obj);
    }
    // Outer generators whose param-init is paused on an inner generator call.
    for (uint gsi = 0; gsi < self.gen_init_stack_depth; gsi++) {
        self.mark_generator_state(self.gen_init_stack_gs[gsi]);
        if (self.gen_init_stack_obj[gsi] != null) {
            self.mark_hobject((HObject*)self.gen_init_stack_obj[gsi]);
        }
    }

    // ModuleDefs are in a malloc'd cache the sweep never scans, so the values
    // they hold are rooted here. `eval_error` is an ERRORED module's cached
    // [[EvaluationError]], re-rejected on every later import, and `synth_value`
    // is a synthetic module's default export -- for a bytes module, the only
    // reference to its Uint8Array and the immutable buffer behind it.
    if (self.module_cache != null) {
        esm::ModuleDef** cache = (esm::ModuleDef**)self.module_cache;
        for (uint i = 0; i < self.module_cache_count; i++) {
            esm::ModuleDef* mod = cache[i];
            if (mod == null) continue;
            // The module environment holds its bindings and chains to the
            // global scope. The namespace/eval-error/import.meta marks below do
            // not substitute for this edge: a module with no executing
            // activation still needs its record alive.
            self.mark_env_chain((void*)mod.env);
            if (mod.has_eval_error) { self.mark_tval(&mod.eval_error); }
            if (mod.is_synthetic)   { self.mark_tval(&mod.synth_value); }
            // The cached import.meta object ([[ImportMeta]]) carries
            // user-visible state such as added properties and a changed
            // prototype, and lives as long as the module.
            if (mod.import_meta_obj != null) { self.mark_hobject(mod.import_meta_obj); }
            // The cached namespace objects live as long as the module, so every
            // later import() returns the same identity (GetModuleNamespace).
            if (mod.namespace_obj != null) { self.mark_hobject(mod.namespace_obj); }
            if (mod.deferred_namespace_obj != null) { self.mark_hobject(mod.deferred_namespace_obj); }
            // Likewise the module source object (source phase imports),
            // which exists only for a module some `import source` names.
            if (mod.module_source_obj != null) { self.mark_hobject(mod.module_source_obj); }
            // The import.defer() promise awaiting this module's async subgraph.
            if (mod.defer_pending_promise != null) { self.mark_hobject(mod.defer_pending_promise); }
            if (mod.eval_promise != null) { self.mark_hobject(mod.eval_promise); }
        }
    }

    self.drain_gray();
}

// Prune weak variable-inline-cache entries once marking reaches a fixed point,
// while object and environment marks are still readable and before any object
// or environment memory is freed. A surviving entry needs live, marked records
// at both env and search_head, a marked bindings object, and that object to be
// the env's current bindings. Anything else is stale and is cleared so the
// cache cannot hold a scope chain, and so a later address reuse is never served
// from a dead entry.
fn void Heap.prune_var_ic_entries(&self) {
    for (uint fi = 0; fi < self.compiled_func_count; fi++) {
        bytecode::CompiledFunction* cf = (bytecode::CompiledFunction*)self.compiled_funcs[fi];
        if (cf == null || cf.var_ic_entries == null || cf.var_ic_count == 0) { continue; }
        hobject::VarICEntry* vics = (hobject::VarICEntry*)cf.var_ic_entries;
        for (uint vi = 0; vi < cf.var_ic_count; vi++) {
            hobject::VarICEntry* vie = &vics[vi];
            if (vie.env == null && vie.bindings == null && vie.search_head == null) {
                continue;  // already empty
            }
            bool survive = false;
            // Verify the env records are live before reading vie.bindings or
            // the env's bindings pointer: a dead owner's cached object may
            // already be freed.
            if (hobject::env_record_is_allocated(vie.env)
                && hobject::env_record_get_epoch(vie.env) == self.env_mark_epoch
                && hobject::env_record_is_allocated(vie.search_head)
                && hobject::env_record_get_epoch(vie.search_head) == self.env_mark_epoch) {
                HObject* b = (HObject*)vie.bindings;
                if (b != null && self.gc_is_marked((HeapHeader*)b)
                    && hobject::env_record_bindings(vie.env) == b) {
                    survive = true;
                }
            }
            if (!survive) {
                hobject::var_ic_clear(vie);
            }
        }
    }
}

// Invalidate variable inline caches before eval introduces a new binding. A
// new property can shadow the cached owner while leaving the search-head
// pointer unchanged, so shape checks alone cannot reject the old resolution.
// Every variable cache hit, re-arm included, compares the recycle epoch, so
// advancing it retires them all at once; walking each compiled function's
// entries made a program that keeps evaluating code quadratic.
fn void Heap.invalidate_var_ic_entries(&self) {
    if (!self.var_ic_filled) return;
    self.var_ic_filled = false;
    self.shape_recycle_epoch++;
}

// ============================================================================
// Heap verification, built only with `-D HEAP_VERIFY`
// ============================================================================

// Check that a HeapHeader is live and carries a valid htype. Objects and
// buffers are looked up by walking the sweep list, which is O(n). Strings,
// symbols included, are checked by htype alone, since not all of them are in
// str_table. Returns false and writes a diagnostic to stderr on failure.
fn bool Heap.validate_hobject(&self, HeapHeader* hdr, ZString where) {
$if $feat(HEAP_VERIFY):
    if (hdr == null) {
        io::eprintf("[HEAP_VERIFY]   ERROR at %s: null pointer\n", where);
        return false;
    }

    HType ht = hdr.get_type();
    if (ht != HType.OBJECT && ht != HType.STRING && ht != HType.BUFFER) {
        io::eprintf("[HEAP_VERIFY]   ERROR at %s: invalid htype %d for pointer %p\n",
                    where, (int)ht, hdr);
        return false;
    }

    // Strings and symbols come from alloc_no_gc and are not always in
    // str_table, so htype is all that can be checked.
    if (ht == HType.STRING) {
        return true;
    }

    HeapObjectCursor objects;
    for (HeapHeader* walk = self.next_object(&objects); walk != null;
         walk = self.next_object(&objects)) {
        if (walk == hdr) return true;
    }

    io::eprintf("[HEAP_VERIFY]   ERROR at %s: pointer %p (htype=%d) not in the heap list\n",
                where, hdr, (int)ht);
    return false;
$else
    return true;
$endif
}

// Validate every heap pointer in a TVal array such as saved_regs, returning
// the number of errors found.
fn uint Heap.verify_tval_array(&self, TVal* arr, uint count, ZString context) {
$if $feat(HEAP_VERIFY):
    uint errors = 0;
    for (uint i = 0; i < count; i++) {
        TVal* tv = &arr[i];
        if (tv.is_object()) {
            HObject* obj = (HObject*)tv.get_heapptr();
            if (obj != null && !self.validate_hobject((HeapHeader*)obj, context)) {
                errors++;
            }
        } else if (tv.is_string()) {
            HString* s = (HString*)tv.get_heapptr();
            if (s != null && !self.validate_hobject((HeapHeader*)s, context)) {
                errors++;
            }
        } else if (tv.is_buffer()) {
            void* buf = tv.get_heapptr();
            if (buf != null && !self.validate_hobject((HeapHeader*)buf, context)) {
                errors++;
            }
        }
    }
    return errors;
$else
    return 0;
$endif
}

// Check that every GC root set points at a live heap object, returning true
// when all of them do. Built only with `-D HEAP_VERIFY`.
fn bool Heap.verify_roots(&self, ZString context) {
$if $feat(HEAP_VERIFY):
    io::eprintf("[HEAP_VERIFY] %s: checking roots...\n", context);

    uint live_count = 0;
    HeapObjectCursor objects;
    for (HeapHeader* h = self.next_object(&objects); h != null;
         h = self.next_object(&objects)) {
        live_count++;
    }
    io::eprintf("[HEAP_VERIFY]   live objects: %d\n", (int)live_count);

    uint checked = 0;
    uint errors = 0;

    for (uint i = 0; i < (uint)self.gc_roots.len; i++) {
        void* root = self.gc_roots[i];
        if (root != null) {
            if (!self.validate_hobject((HeapHeader*)root, "gc_root")) errors++;
            checked++;
        }
    }

    ZString[9] err_names = {
        "err_proto", "type_err_proto", "range_err_proto", "ref_err_proto",
        "syntax_err_proto", "eval_err_proto", "uri_err_proto", "aggregate_err_proto",
        "suppressed_err_proto"
    };
    HObject*[9] err_protos = {
        self.err_proto, self.type_err_proto, self.range_err_proto, self.ref_err_proto,
        self.syntax_err_proto, self.eval_err_proto, self.uri_err_proto, self.aggregate_err_proto,
        self.suppressed_err_proto
    };
    for (uint i = 0; i < 9; i++) {
        if (err_protos[i] != null) {
            if (!self.validate_hobject((HeapHeader*)err_protos[i], err_names[i])) errors++;
            checked++;
        }
    }

    ZString[32] ctor_names = {
        "object_proto", "bool_proto", "string_proto", "number_proto",
        "array_proto", "function_proto", "date_proto", "regexp_proto",
        "map_proto", "set_proto", "weakmap_proto", "weakset_proto",
        "symbol_proto", "bigint_proto", "promise_proto", "generator_proto", "generator_func_proto",
        "async_func_proto",
        "iterator_proto", "array_iterator_proto", "typedarray_proto", "typedarray_intrinsic", "arraybuffer_proto", "dataview_proto",
        "async_from_sync_iter_proto", "iterator_ctor", "iterator_helper_proto", "wrap_for_valid_iterator_proto",
        "map_iterator_proto", "set_iterator_proto", "string_iterator_proto", "regexp_string_iterator_proto"
    };
    HObject*[32] ctor_protos = {
        self.object_proto, self.bool_proto, self.string_proto, self.number_proto,
        self.array_proto, self.function_proto, self.date_proto, self.regexp_proto,
        self.map_proto, self.set_proto, self.weakmap_proto, self.weakset_proto,
        self.symbol_proto, self.bigint_proto, self.promise_proto, self.generator_proto, self.generator_func_proto,
        self.async_func_proto,
        self.iterator_proto, self.array_iterator_proto, self.typedarray_proto, self.typedarray_intrinsic, self.arraybuffer_proto, self.dataview_proto,
        self.async_from_sync_iter_proto, self.iterator_ctor, self.iterator_helper_proto, self.wrap_for_valid_iterator_proto,
        self.map_iterator_proto, self.set_iterator_proto, self.string_iterator_proto, self.regexp_string_iterator_proto
    };
    for (uint i = 0; i < 32; i++) {
        if (ctor_protos[i] != null) {
            if (!self.validate_hobject((HeapHeader*)ctor_protos[i], ctor_names[i])) errors++;
            checked++;
        }
    }

    if (self.valstack_base != null && self.valstack_top_ptr != null) {
        TVal* top = *self.valstack_top_ptr;
        TVal* scan = self.valstack_base;
        while (scan < top) {
            if (scan.is_object()) {
                HObject* obj = (HObject*)scan.get_heapptr();
                if (obj != null) {
                    if (!self.validate_hobject((HeapHeader*)obj, "valstack")) errors++;
                    checked++;
                }
            } else if (scan.is_string()) {
                HString* s = (HString*)scan.get_heapptr();
                if (s != null) {
                    if (!self.validate_hobject((HeapHeader*)s, "valstack")) errors++;
                    checked++;
                }
            } else if (scan.is_buffer()) {
                void* buf = scan.get_heapptr();
                if (buf != null) {
                    if (!self.validate_hobject((HeapHeader*)buf, "valstack")) errors++;
                    checked++;
                }
            }
            scan++;
        }
    }

    for (uint i = 0; i < self.symbol_registry_count; i++) {
        HString* key = self.symbol_registry_keys[i];
        HString* sym = self.symbol_registry_syms[i];
        if (key != null) {
            if (!self.validate_hobject((HeapHeader*)key, "symbol_registry_key")) errors++;
            checked++;
        }
        if (sym != null) {
            if (!self.validate_hobject((HeapHeader*)sym, "symbol_registry_sym")) errors++;
            checked++;
        }
    }

    for (uint i = 0; i < STRS_CACHE_SIZE; i++) {
        HString* s = (HString*)self.strs[i];
        if (s != null) {
            if (!self.validate_hobject((HeapHeader*)s, "strs_cache")) errors++;
            checked++;
        }
    }

    HString*[14] cached_syms = {
        self.iterator_symbol, self.toprimitive_symbol,
        self.concatspreadable_symbol, self.hasinstance_symbol,
        self.match_symbol, self.search_symbol,
        self.replace_symbol, self.split_symbol,
        self.species_symbol, self.unscopables_symbol,
        self.matchall_symbol, self.asynciterator_symbol,
        self.dispose_symbol, self.asyncdispose_symbol
    };
    ZString[14] cached_sym_names = {
        "iterator_symbol", "toprimitive_symbol",
        "concatspreadable_symbol", "hasinstance_symbol",
        "match_symbol", "search_symbol",
        "replace_symbol", "split_symbol",
        "species_symbol", "unscopables_symbol",
        "matchall_symbol", "asynciterator_symbol",
        "dispose_symbol", "asyncdispose_symbol"
    };
    for (uint i = 0; i < 14; i++) {
        if (cached_syms[i] != null) {
            if (!self.validate_hobject((HeapHeader*)cached_syms[i], cached_sym_names[i])) errors++;
            checked++;
        }
    }

    for (uint i = 0; i < self.checkpoint_count; i++) {
        HString* key = self.checkpoint_entries[i].key.borrow();
        if (key != null) {
            if (!self.validate_hobject((HeapHeader*)key, "checkpoint_key")) errors++;
            checked++;
        }
    }

    // Generator saved registers belong to live generator objects.
    uint gen_count = 0;
    HeapObjectCursor generators;
    for (HeapHeader* gen_walk = self.next_object(&generators); gen_walk != null;
         gen_walk = self.next_object(&generators)) {
        if (gen_walk.is_object()) {
            HObject* gen_obj = (HObject*)gen_walk;
            if (gen_obj.flags.obj_class == ObjClass.GENERATOR) {
                GeneratorState* gs = (GeneratorState*)(*gen_obj.extra_ptr()).gen.generator_data;
                if (gs != null && gs.saved_regs != null && gs.num_regs > 0) {
                    gen_count++;
                    uint gs_errors = self.verify_tval_array(gs.saved_regs, gs.num_regs, "gen_saved_regs");
                    if (gs_errors > 0) {
                        io::eprintf("[HEAP_VERIFY]   generator %p: %d saved_regs errors\n", gen_obj, (int)gs_errors);
                        errors += gs_errors;
                    }
                    checked += gs.num_regs;
                }
            }
        }
    }
    io::eprintf("[HEAP_VERIFY]   generators checked: %d\n", (int)gen_count);

    io::eprintf("[HEAP_VERIFY]   checked: %d, errors: %d\n", (int)checked, (int)errors);
    if (errors > 0) {
        io::eprintf("[HEAP_VERIFY]   *** VERIFICATION FAILED ***\n");
    }
    return errors == 0;
$else
    return true;
$endif
}

// Report whether any live activation register still references `ptr`, naming
// the first frame and slot that does.
//
// Freeing a node a register still holds is a fault whichever path gets there:
// the sweep frees whatever the mark phase did not reach at any refcount, and
// decref frees whatever reaches zero. Either way the frame reads freed memory
// the moment it touches that slot again, and by then the opcode at fault is
// long gone -- so both callers report here, at the release, rather than
// leaving a use-after-poison for whatever opcode reads the slot next.
const uint NATIVE_FRAME_SCAN_SLOTS = 64;

fn bool Heap.is_in_activation_regs(&self, HeapHeader* ptr, uint* out_frame, uint* out_slot) {
$if $feat(HEAP_VERIFY):
    if (self.curr_thread == null) return false;
    vm::Vm* vm = (vm::Vm*)self.curr_thread;
    for (uint f = 0; f < vm.activation_count; f++) {
        vm::Activation* a = &vm.activations[f];
        if (a.bottom == null) continue;
        // A native/builtin frame has func == null and so no declared num_regs,
        // but it still owns valstack slots -- exactly the ones the mark phase
        // skips. Scan a conservative window for those, clamped to the allocated
        // valstack so the scan itself never reads past the end.
        uint nregs = NATIVE_FRAME_SCAN_SLOTS;
        if (a.func != null) { nregs = ((CompiledFunction*)a.func).num_regs; }
        if (vm.valstack_end > a.bottom) {
            usz avail = (usz)(vm.valstack_end - a.bottom);
            if ((usz)nregs > avail) { nregs = (uint)avail; }
        } else {
            continue;
        }
        for (uint i = 0; i < nregs; i++) {
            TVal* tv = &a.bottom[i];
            if (!tv.is_heap_allocated()) continue;
            if (tv.get_heapptr() == (void*)ptr) {
                if (out_frame != null) *out_frame = f;
                if (out_slot != null) *out_slot = i;
                return true;
            }
        }
    }
    return false;
$else
    return false;
$endif
}

// Report whether any suspended generator's saved_regs still references `ptr`,
// which would make freeing it leave a dangling pointer. The sweep calls this
// before freeing an object.
fn bool Heap.is_in_generator_saved_regs(&self, HeapHeader* ptr) {
$if $feat(HEAP_VERIFY):
    HeapObjectCursor generators;
    for (HeapHeader* walk = self.next_object(&generators); walk != null;
         walk = self.next_object(&generators)) {
        if (walk.is_object()) {
            HObject* obj = (HObject*)walk;
            // Dying generators may hold children collected in the same sweep.
            if (obj.flags.obj_class == ObjClass.GENERATOR
                && (self.gc_is_marked(walk) || walk.is_temproot())) {
                GeneratorState* gs = (GeneratorState*)(*obj.extra_ptr()).gen.generator_data;
                if (gs != null && gs.saved_regs != null) {
                    for (uint i = 0; i < gs.num_regs; i++) {
                        TVal* tv = &gs.saved_regs[i];
                        if (tv.is_object() || tv.is_string() || tv.is_buffer()) {
                            void* hp = tv.get_heapptr();
                            if (hp == (void*)ptr) {
                                return true;
                            }
                        }
                    }
                }
            }
        }
    }
    return false;
$else
    return false;
$endif
}

// ============================================================================
// GC sweep
// ============================================================================

const usz OBJ_POOL_COUNT = 8 + hobject::SHAPED_INLINE_POOL_COUNT + hobject::ARRAY_INLINE_MAX_CAPACITY;

fn void Heap.init_pools(&self) {
    usz n = 0;
    self.obj_pools[n++] = &self.obj_pool_plain;
    self.obj_pools[n++] = &self.obj_pool_compact;
    foreach (&pool : self.obj_pool_shaped) self.obj_pools[n++] = pool;
    self.obj_pools[n++] = &self.obj_pool_array;
    self.obj_pools[n++] = &self.obj_pool_dense_array;
    foreach (&pool : self.obj_pool_inline_arrays) self.obj_pools[n++] = pool;
    self.obj_pools[n++] = &self.obj_pool_gs;
    self.obj_pools[n++] = &self.obj_pool_small;
    self.obj_pools[n++] = &self.obj_pool_func;
    self.obj_pools[n++] = &self.obj_pool_big;
    assert(n == OBJ_POOL_COUNT);
    self.obj_pool_plain.init(hobject::OBJ_SIZE_PLAIN);
    self.obj_pool_compact.init(hobject::OBJ_SIZE_COMPACT);
    foreach (i, &pool : self.obj_pool_shaped) {
        pool.init((sz)hobject::inline_object_alloc_size(hobject::INLINE_PROPS + (uint)i + 1));
    }
    self.obj_pool_array.init(hobject::OBJ_SIZE_ARGS);
    self.obj_pool_dense_array.init(hobject::OBJ_SIZE_ARRAY);
    foreach (i, &pool : self.obj_pool_inline_arrays) {
        pool.init((sz)hobject::inline_array_alloc_size((uint)i + 1));
    }
    self.obj_pool_gs.init(hobject::OBJ_SIZE_GS);
    self.obj_pool_small.init(hobject::OBJ_SIZE_SMALL);
    self.obj_pool_func.init(hobject::OBJ_SIZE_FUNCTION);
    self.obj_pool_big.init(hobject::OBJ_SIZE_BIG);
    foreach (i, &pool : self.small_pools) pool.init((sz)POOL_CLASS_SIZES[i]);
    if (self.accounting) {
        self.page_meter = { &charge_pool_pages, self };
        foreach (pool : self.obj_pools) pool.meter = &self.page_meter;
        foreach (&pool : self.small_pools) pool.meter = &self.page_meter;
    }
}

// Every pool page goes back to libc; the pools stay usable.
fn void Heap.trim_pools(&self, bool lean) {
    foreach (pool : self.obj_pools) pool.trim(lean);
    foreach (&pool : self.small_pools) pool.trim(lean);
}

fn void Heap.free_pools(&self) {
    foreach (pool : self.obj_pools) pool.free();
    foreach (&pool : self.small_pools) pool.free();
}

// Explicit callers can finish a scheduled sweep at a quiescent boundary.
fn void Heap.finish_sweep(&self, bool strings_safe) {
    if (self.native_frame_depth != 0) return;
    while (self.gc_phase == GcPhase.SWEEP) self.gc_step(uint::max, true);
}

// Count `units` (allocations, or KiB for large blocks) against the collection
// trigger and the debt of a cycle in progress.
fn void Heap.charge_allocation(&self, long units) @inline {
    if (self.gc_phase != GcPhase.IDLE) self.gc_alloc_since_begin += (ulong)units;
    self.gc_trigger_counter -= units;
    if (self.gc_trigger_counter <= 0) self.request_gc();
}

// Allocate `size` bytes of ArrayBuffer data. The bytes count toward GC
// pressure in kilobyte units, as large strings do, so a loop that drops
// buffers is collected before the garbage reaches the heap limit.
fn char* Heap.alloc_buffer_data(&self, usz size) {
    self.charge_allocation((long)(size >> 10));
    return (char*)self.alloc_func(self.heap_udata, size);
}

/**
 * Ask the next safepoint to collect.
 */
fn void Heap.request_gc(&self) @inline {
    if (self.gc_inhibit != 0) { self.gc_inhibited_request = true; return; }
    if (self.gc_phase == GcPhase.IDLE) self.gc_requested = true;
    self.gc_pending = true;
}

// Blocking collection uses the scheduled collector with native pins when
// raw initialization locals can still be live. A nested request waits for
// the current scheduled cycle to reach a quiescent boundary.
fn void Heap.mark_and_sweep(&self, bool safepoint, bool force_major) {
    if (self.gc_in_step) { self.gc_pending = true; return; }
    long blocking_start = gcprofile::gcprof_now();
    if (self.gc_phase != GcPhase.IDLE) {
        if (self.native_frame_depth != 0) {
            self.gc_pending = true;
            return;
        }
        while (self.gc_phase != GcPhase.IDLE) self.gc_step(uint::max, true);
    }
    if (self.gc_running) return;
    bool keep_temproots = !safepoint || self.native_frame_depth != 0;
    self.gc_blocking = true;
    defer self.gc_blocking = false;
    self.gc_start_cycle(keep_temproots);
    if (keep_temproots) {
        HeapObjectCursor pinned_objects;
        for (HeapHeader* cur = self.next_object(&pinned_objects); cur != null;
             cur = self.next_object(&pinned_objects)) {
            if (!cur.is_temproot()) continue;
            self.gc_set_marked(cur);
            if (cur.is_object()) self.gray_push((HObject*)cur);
        }
        hobject::env_pool_seed_or_clear_pins(self, false);
    }
    while (self.gc_phase != GcPhase.IDLE) self.gc_step(uint::max, !keep_temproots);
    self.gc_quiescent_pending = keep_temproots;
    // A blocking cycle leaves the string stages alone, so strings whose last
    // owner went are still queued; a quiescent one can free them.
    if (!keep_temproots) self.zct_drain();
    gcprofile::gcprof_phase(32, &blocking_start);
}

// Schedule rather than collect here: the native return value must first be
// anchored by the VM. Only the outermost return ends the temporary-root window.
fn void Heap.leave_native_frame(&self) @inline {
    self.native_frame_depth--;
    if (self.native_frame_depth == 0 && self.gc_quiescent_pending) {
        self.request_gc();
    }
}

/**
 * Collect outside a safepoint, keeping temproots so in-flight allocations
 * survive.
 */
fn void Heap.trigger_gc(&self) {
    self.mark_and_sweep(false, true);
}

/**
 * Collect at a VM safe point. With no native builtin frame active, every live
 * value is anchored in a register, an environment, or an object graph, so the
 * temproot flags can clear and the string tables can be swept.
 *
 * A safepoint reached inside a builtin's nested VM execution is not that quiet,
 * since the builtin's own locals may hold an unrooted object or interned string.
 * Marking can advance there; reclamation waits for a quiescent boundary.
 */
fn void Heap.safepoint_gc(&self, uint work_budget = GC_SLICE_WORK) {
    if (self.gc_inhibit != 0) return;
    bool quiescent = self.native_frame_depth == 0;
    if (self.zct_flush_due()) {
        self.zct_flush(quiescent);
        // The flush may have been the only pending work.
        if (self.gc_phase == GcPhase.IDLE && !self.gc_requested && self.gc_gen_retired == null
            && self.gc_generator_release_cursor.state == null) {
            self.gc_pending = self.zct_flush_due();
        }
    }
    if (quiescent && self.gc_full_requested) {
        self.gc_full_requested = false;
        self.mark_and_sweep(true, true);
        return;
    }
    // Clock and work caps can end a slice early. Credit only its completed
    // work so allocation debt survives until a safe slice can actually pay it.
    bool pace = self.gc_phase != GcPhase.IDLE && (quiescent || self.gc_phase == GcPhase.MARK);
    ulong allocations = pace ? self.gc_alloc_since_begin - self.gc_alloc_paced : 0;
    ulong owed = allocations * GC_WORK_PER_ALLOC;
    NanoDuration clock_budget = GC_SLICE_BUDGET;
    if (owed > work_budget) {
        // The clock cap must not strand debt, or an allocating loop outruns the collector.
        ulong scale = min(owed / GC_SLICE_WORK, (ulong)GC_SLICE_DEBT_SCALE);
        if (scale > 1) clock_budget = GC_SLICE_BUDGET * (NanoDuration)scale;
        work_budget = owed > GC_LOOP_WORK ? GC_LOOP_WORK : (uint)owed;
    }
    long slice_start = gcprofile::gcprof_now();
    uint completed = self.gc_step(work_budget, quiescent, clock_budget);
    if (pace) self.gc_alloc_paced += min(allocations, (ulong)(completed / GC_WORK_PER_ALLOC));
    gcprofile::gcprof_phase(31, &slice_start);
}

// Call and return instructions preserve root publication. The pending check
// stays cheap while a collection is active; loop safepoints provide independent
// progress for code that makes few calls.
fn void Heap.safepoint_gc_on_call(&self) @inline {
    if (!self.gc_pending) return;
    if (self.gc_full_requested && self.native_frame_depth == 0) {
        self.safepoint_gc();
        return;
    }
    $if $feat(GC_STRESS):
        self.safepoint_gc();
    $else
        if (--self.gc_call_budget == 0) {
            self.gc_call_budget = GC_CALL_INTERVAL;
            self.safepoint_gc();
        }
    $endif
}

// Whether a call or return must take the switch, which runs the safepoint. A
// pending collection only does work every GC_CALL_INTERVAL calls; the calls in
// between are counted down here, so the threaded handlers keep them. The last
// one is left for the switch to count to zero. `publishes` says the handler
// makes a heap value or a frame's roots visible to the collector, which a
// marking collection must see shaded, so it always takes the switch then.
fn bool Heap.gc_safepoint_due(&self, bool publishes) @inline {
    if (!self.gc_pending) return false;
    if (self.gc_full_requested && self.native_frame_depth == 0) return true;
    $if $feat(GC_STRESS):
        return true;
    $else
        if ((publishes && self.gc_phase == GcPhase.MARK) || self.gc_call_budget <= 1) return true;
        self.gc_call_budget--;
        return false;
    $endif
}

// ============================================================================
// String hashing (FNV-1a, 32-bit)
// ============================================================================

const uint FNV1A_OFFSET_BASIS = 0x811C_9DC5;
const uint FNV1A_PRIME        = 0x0100_0193;

/**
 * Compute a 32-bit FNV-1a hash of `data`, mixing in the heap's seed so hash
 * collisions cannot be predicted from outside.
 */
fn uint Heap.hash_units(&self, hstring::Units data) {
    uint h = hstring::hash_units(FNV1A_OFFSET_BASIS ^ self.hash_seed, data);
    // Keep HASH_DEFERRED reserved as the "not computed yet" sentinel.
    return h == hstring::HASH_DEFERRED ? h + 1 : h;
}

fn uint Heap.hash_string(&self, char[] data) => self.hash_units(hstring::narrow_units(data));

// The string's content hash, computing and caching it if it was deferred.
// Interned strings always have it already, so this is a plain field read on
// the hot path; only a large non-interned string ever pays the O(length) scan,
// and only if something actually needs its hash.
fn uint Heap.content_hash(&self, hstring::HString* s) {
    if (s.hash == hstring::HASH_DEFERRED) {
        s.hash = self.hash_units(s.units());
    }
    return s.hash;
}

// ============================================================================
// String table (open-addressing, linear probing)
// ============================================================================

// Bytes for a string table of `size` slots: the pointer array, then the tag
// array that follows it in the same allocation.
fn usz str_table_bytes(uint size) @inline => (HString*::size + uint::size) * (usz)size;

// A slot's tag in the tag array: 0 for a slot never used, STR_TAG_TOMBSTONE for
// a deleted one, and otherwise the string's hash shifted up with the low bit set.
// Probing and rehashing read tags alone, so neither dereferences a string, and
// the hash's low bits, which choose the slot, are recoverable from the tag.
const uint STR_TAG_TOMBSTONE = 2;

fn uint str_tag(uint hash) @inline => (hash << 1) | 1;

fn uint* Heap.str_tags(&self) @inline => (uint*)(self.str_table + self.str_table_size);

fn void Heap.str_table_store(&self, uint idx, HString* hstr) @inline {
    self.str_table[idx] = hstr;
    self.str_tags()[idx] = str_tag(hstr.hash);
}

fn void Heap.str_table_tombstone(&self, uint idx) @inline {
    self.str_table[idx] = STR_TABLE_TOMBSTONE;
    self.str_tags()[idx] = STR_TAG_TOMBSTONE;
    self.str_table_tombstones++;
}

/**
 * Rebuild the string table with `new_size` slots (a power of two), moving every
 * live entry and dropping tombstones. Entries are placed from their tags, so no
 * string is touched. The old table is kept when the allocation fails.
 */
fn bool Heap.str_table_resize(&self, uint new_size) {
    long maintenance_start = gcprofile::gcprof_now();
    defer gcprofile::gcprof_phase(34, &maintenance_start);
    usz new_bytes = str_table_bytes(new_size);
    void* raw = self.alloc_func(self.heap_udata, new_bytes);
    if (raw == null) return false;
    mem::clear(raw, (sz)new_bytes);

    HString** old_table = self.str_table;
    uint* old_tags = self.str_tags();
    uint old_size = self.str_table_size;
    HString** new_table = (HString**)raw;
    uint* new_tags = (uint*)(new_table + new_size);
    for (uint i = 0; i < old_size; i++) {
        uint tag = old_tags[i];
        if ((tag & 1) == 0) continue;
        uint idx = (tag >> 1) & (new_size - 1);
        while (new_tags[idx] != 0) idx = (idx + 1) & (new_size - 1);
        new_table[idx] = old_table[i];
        new_tags[idx] = tag;
    }
    self.free_func(self.heap_udata, old_table);
    self.str_table = new_table;
    self.str_table_size = new_size;
    self.str_table_tombstones = 0;
    return true;
}

/**
 * Double the string table once the load factor is exceeded.
 */
fn bool Heap.str_table_grow(&self) {
    return self.str_table_resize(max(self.str_table_size * 2, INITIAL_STR_TABLE_SIZE));
}

/**
 * Shrink the string table by half.
 */
fn void Heap.str_table_shrink(&self) {
    self.str_table_resize(max(self.str_table_size / 2, INITIAL_STR_TABLE_SIZE));
}

/**
 * Look up an interned string by content and precomputed hash, returning
 * null when the table does not hold it.
 */
fn HString* Heap.str_table_lookup(&self, hstring::Units data, uint hash, bool hidden = false) {
    long lookup_start = gcprofile::gcprof_now();
    defer gcprofile::gcprof_phase(35, &lookup_start);
    if (self.str_table_size == 0) return null;
    uint mask = self.str_table_size - 1;
    uint* tags = self.str_tags();
    uint tag = str_tag(hash);
    uint idx = hash & mask;
    for (uint probes = 0; probes <= mask; probes++) {
        uint slot = tags[idx];
        if (slot == 0) return null;  // an empty slot ends the probe chain; a tombstone does not
        if (slot == tag) {
            HString* entry = self.str_table[idx];
            if (entry.flags.is_hidden == hidden && entry.length == data.len
                && entry.flags.is_wide == data.wide
                && hstring::same_bytes(entry.data_ptr(), data.ptr, data.byte_len())) return entry;
        }
        idx = (idx + 1) & mask;
    }
    return null;
}

/**
 * Insert an HString with its .hash already set, growing the table first if the
 * load factor demands it.
 *
 * Taking a slot makes the table an owner: the string is marked interned and
 * increfed for the table's reference, which str_table_remove and the reset and
 * destroy sweeps release. A string that gets no slot remains un-interned under
 * plain refcounting, and the caller must register it as a large string to keep
 * it reachable for teardown.
 */
fn bool Heap.str_table_insert(&self, HString* hstr) {
    // A failed grow only costs longer probe chains, so the insert continues
    // into the existing table.
    ulong load_limit = (ulong)self.str_table_size * STR_TABLE_MAX_LOAD_TENTHS;
    ulong live = (ulong)(self.str_table_used + 1) * 10;
    if (live + (ulong)self.str_table_tombstones * 10 > load_limit) {
        // Mostly tombstones: rebuilding at the same size clears them without
        // doubling a table whose live entries would fit in half of it.
        if (live * 2 <= load_limit) {
            self.str_table_resize(self.str_table_size);
        } else {
            self.str_table_grow();
        }
    }

    uint mask = self.str_table_size - 1;
    uint* tags = self.str_tags();
    uint idx = hstr.hash & mask;
    uint first_tombstone = self.str_table_size;  // out-of-range means none seen yet
    for (uint probes = 0; probes <= mask; probes++) {
        uint slot = tags[idx];
        if (slot == 0) {
            // Reusing an earlier tombstone keeps probe chains short.
            if (first_tombstone <= mask) {
                self.str_table_store(first_tombstone, hstr);
                self.str_table_tombstones--;
            } else {
                self.str_table_store(idx, hstr);
            }
            self.str_table_used++;
            self.str_table_adopt(hstr);
            return true;
        }
        if (slot == STR_TAG_TOMBSTONE && first_tombstone > mask) first_tombstone = idx;
        idx = (idx + 1) & mask;
    }
    // Table is full but we found a tombstone: reuse it.
    if (first_tombstone <= mask) {
        self.str_table_store(first_tombstone, hstr);
        self.str_table_tombstones--;
        self.str_table_used++;
        self.str_table_adopt(hstr);
        return true;
    }
    return false;
}

/**
 * Take the string table's ownership reference on a freshly inserted string:
 * mark it interned so `decref` unhooks it from the table (not the large-string
 * registry) and incref for the slot the table now holds.
 */
fn void Heap.str_table_adopt(&self, HString* hstr) {
    hstr.flags.is_interned = true;
    ((HeapHeader*)hstr).incref();
}

/**
 * Remove an interned string from the table by pointer identity.
 * Sets the slot to a tombstone so probe chains remain intact.
 */
fn void Heap.str_table_remove(&self, hstring::HString* hstr) {
    if (!hstr.flags.is_wide && hstr.length >= 2 && hstr.length <= SLICE_CACHE_MAX_LEN) {
        uint ci = slice_cache_index((char*)hstr.data_ptr(), hstr.length);
        if (self.slice_cache[ci] == hstr) self.slice_cache[ci] = null;
    }
    if (self.str_table_size == 0) { return; }
    uint mask = self.str_table_size - 1;
    uint* tags = self.str_tags();
    uint idx = hstr.hash & mask;
    for (uint probes = 0; probes <= mask; probes++) {
        if (tags[idx] == 0) return;
        if (self.str_table[idx] == hstr) {
            self.str_table_tombstone(idx);
            if (self.str_table_used > 0) { self.str_table_used--; }
            return;
        }
        idx = (idx + 1) & mask;
    }
}

/**
 * Append a non-interned string to the large-string registry.
 *
 * The string records its own slot so `large_string_unregister` can drop it
 * in O(1).  A failed grow leaves the string unregistered: it stays a pure
 * refcounted leaf, so the caller need not fail.
 */
fn void Heap.large_string_register(&self, HString* s) {
    if (self.large_string_count == self.large_string_capacity) {
        uint new_cap = self.large_string_capacity == 0 ? 64 : self.large_string_capacity * 2;
        void* grown = self.realloc_func(self.heap_udata, self.large_strings,
                                        HString*::size * (usz)new_cap);
        if (grown == null) { return; }
        self.large_strings         = (HString**)grown;
        self.large_string_capacity = new_cap;
    }
    self.large_strings[self.large_string_count] = s;
    self.large_string_count++;
    s.registry_slot = self.large_string_count;
}

/**
 * Remove a non-interned string by swapping the final registry entry into its slot.
 */
fn void Heap.large_string_unregister(&self, HString* s) {
    if (s.registry_slot == 0) return;
    uint slot = s.registry_slot - 1;
    self.large_string_count--;
    HString* moved = self.large_strings[self.large_string_count];
    self.large_strings[slot] = moved;
    moved.registry_slot = slot + 1;
    s.registry_slot = 0;
}

// Concatenation results defer hashing and interning until a consumer needs
// them. Accumulators reserve spare capacity for subsequent in-place appends.
// Returns null if allocation fails.
fn HString* Heap.alloc_concat_string(&self, Units data, uint cap) {
    HString*? new_s = hstring::hstring_alloc_cap(self, data, hstring::HASH_DEFERRED, cap);
    if (try s = new_s) {
        // Same registry contract as any other large non-interned string: the
        // registry is how mark-sweep and heap reset reach a string the table
        // does not hold.
        self.large_string_register(s);
        return s;
    }
    return null;
}

// A non-interned string over a host buffer, in canonical width and kept as it
// is until `release` runs at the string's end. The registry keeps it reachable
// like any other large string. Returns null if allocation fails, leaving the
// buffer with the caller.
fn HString* Heap.alloc_external_string(&self, Units data, hstring::ExtRelease release, void* udata) {
    HString*? created = hstring::hstring_alloc_external(self, data, release, udata);
    if (catch created) return null;
    self.large_string_register(created);
    return created;
}

// Allocate a non-interned concatenation directly from its two source spans.
// The registry keeps the result reachable by mark-sweep until a VM register
// or the string table owns it.
// Short concatenations of immutable string operands share a bounded cache.
// Formatted byte spans use the ordinary allocation and in-place growth path.
fn void Heap.clear_concat_cache(&self) {
    foreach (&entry : self.concat_cache) entry.release(self);
}

// Both operands are retained with the result, so pointer identity is enough.
fn HString* Heap.cached_concat_string(&self, HString* left, HString* right) {
    ulong length = (ulong)left.length + right.length;
    if (length > CONCAT_CACHE_MAX_LENGTH) return null;
    ConcatCacheEntry* entry = &self.concat_cache[length % CONCAT_CACHE_SIZE];
    return entry.left == left && entry.right == right ? entry.result : null;
}

// Optional string operands cover the complete spans and stay immutable while cached.
// The cache retains its operands, so a pair with an external string is never
// cached: its host buffer is handed back when the last script reference goes.
fn HString* Heap.alloc_concat_string_parts(&self, Units left, Units right,
                                          uint cap, HString* left_string = null,
                                          HString* right_string = null) {
    usz length = (usz)left.len + (usz)right.len;
    ConcatCacheEntry* entry = left_string != null && right_string != null
        && length <= CONCAT_CACHE_MAX_LENGTH
        && !left_string.flags.has_extdata && !right_string.flags.has_extdata
        ? &self.concat_cache[length % CONCAT_CACHE_SIZE] : null;
    if (entry != null && entry.left == left_string && entry.right == right_string) return entry.result;
    HString*? new_s = hstring::hstring_alloc_concat_cap(
        self, left, right, hstring::HASH_DEFERRED, cap);
    if (try s = new_s) {
        self.large_string_register(s);
        if (entry != null) {
            ConcatCacheEntry old = *entry;
            *entry = { .result = s, .left = left_string, .right = right_string };
            ((HeapHeader*)s).incref();
            ((HeapHeader*)left_string).incref();
            ((HeapHeader*)right_string).incref();
            old.release(self);
        }
        return s;
    }
    return null;
}

fn HString* Heap.alloc_concat_join(&self, TVal[] parts, uint length, bool wide) {
    if (try s = hstring::hstring_alloc_join(self, parts, length, wide)) {
        self.large_string_register(s);
        return s;
    }
    return null;
}

// Intern an HString on demand. An already-interned string comes back
// unchanged; otherwise a lookup by content may find an existing copy, and
// failing that this string is inserted. Property lookup calls this when a
// non-interned concatenation result is used as a key.
fn HString* Heap.ensure_interned(&self, hstring::HString* s) {
    if (s.flags.is_interned || s.flags.is_symbol) return s;
    // The table holds only strings it can own, so an external string interns as a copy.
    if (s.flags.has_extdata) {
        HString* copy = self.str_intern_units(s.units());
        // Large copies start in the non-interned registry. Property tables use
        // pointer identity, so they must still pass through canonicalization.
        return copy == null ? null : self.ensure_interned(copy);
    }
    // A large concat result reaches here with its hash still deferred, and the
    // table both probes and stores by hash, so materialize it first.
    HString* existing = self.str_table_lookup(s.units(), self.content_hash(s));
    if (existing != null) return existing;
    // The table owns the string from here on, so it must leave the registry or
    // the sweep would free it behind the table's back. If the table cannot take
    // it, the registry takes it back so it still has an owner.
    self.large_string_unregister(s);
    if (!self.str_table_insert(s)) { self.large_string_register(s); }
    return s;
}

// Record that a lightfunc's virtual property was deleted. The bit index is
// fn_idx * 3 + prop_bit, with prop_bit 0 for name, 1 for length, 2 for prototype.
fn void lf_mark_deleted(ulong* bits, uint fn_idx, uint prop_bit) @inline {
    if (fn_idx >= LF_MAX_TRACKED) return;
    uint idx = fn_idx * 3 + prop_bit;
    bits[idx / 64] |= ((ulong)1 << (idx % 64));
}

fn bool lf_is_deleted(ulong* bits, uint fn_idx, uint prop_bit) @inline {
    if (fn_idx >= LF_MAX_TRACKED) return false;
    uint idx = fn_idx * 3 + prop_bit;
    return (bits[idx / 64] & ((ulong)1 << (idx % 64))) != 0;
}

// Map a lightfunc virtual property name to its prop_bit, or -1 for any other key.
fn int lf_key_to_prop_bit(HString* key) @inline {
    if (key.equals("name")) return 0;
    if (key.equals("length")) return 1;
    if (key.equals("prototype")) return 2;
    return -1;
}

// A non-interned string of the UTF-8 or CESU-8 `text`, decoded to units in
// canonical width. It is in neither the string table nor the large-string
// registry, so the caller owns it until it registers or interns it. Returns
// null if allocation fails.
fn HString* Heap.alloc_text(&self, char[] text) {
    // Well-formed text, which is nearly all of it, is sized by a quick estimate
    // and decoded once. Malformed text decodes to a different count or width and
    // is counted exactly instead.
    bool wide;
    uint count = hstring::estimate_text_units(text, &wide);
    HString*? first = hstring::hstring_alloc_storage(self, count, wide, hstring::HASH_DEFERRED, count);
    if (catch first) return null;
    HString* s = first;
    bool above;
    uint written = hstring::decode_text(text, s.data_ptr(), wide, &above, count);
    if (written != count || (above && !wide)) {
        self.free_string(s);
        count = hstring::decode_text(text, null, false, &wide);
        HString*? exact = hstring::hstring_alloc_storage(self, count, wide, hstring::HASH_DEFERRED, count);
        if (catch exact) return null;
        s = exact;
        hstring::decode_text(text, s.data_ptr(), wide, &above);
    }
    s.finish_data();
    return s;
}

// Register a text-built string as a non-interned concatenation result.
fn HString* Heap.alloc_concat_text(&self, char[] text) {
    if (hstring::check_is_ascii(text)) {
        return self.alloc_concat_string(hstring::narrow_units(text), (uint)text.len);
    }
    HString* s = self.alloc_text(text);
    if (s != null) self.large_string_register(s);
    return s;
}

// Settle a fully built, unregistered string: intern it, or free it in favor of
// the equal interned string already in the table. A string too long to intern
// goes to the large-string registry instead.
fn HString* Heap.intern_fresh(&self, HString* s) {
    if (s.length > MAX_INTERN_LENGTH) {
        self.large_string_register(s);
        return s;
    }
    s.hash = self.hash_units(s.units());
    HString* existing = self.str_table_lookup(s.units(), s.hash);
    if (existing != null) {
        self.free_string(s);
        return existing;
    }
    if (!self.str_table_insert(s)) { self.large_string_register(s); }
    return s;
}

// Intern UTF-8 or CESU-8 text. A literal astral character, a surrogate pair of
// 3-byte sequences and a `\u{...}` escape all decode to the same units, so the
// one logical string interns once.
fn HString* Heap.str_intern(&self, char[] text) {
    if (hstring::check_is_ascii(text)) return self.str_intern_units(hstring::narrow_units(text));
    HString* s = self.alloc_text(text);
    return s == null ? null : self.intern_fresh(s);
}

// The interned one-unit string of `unit`, a Latin-1 code unit, pinned and
// cached by its first interning. Null when the allocation fails.
fn HString* Heap.unit_str(&self, uint unit) @inline {
    assert(unit < UNIT_STR_CACHE_SIZE);
    HString* s = self.unit_strs[unit];
    if (s != null) return s;
    char[1] text = { (char)unit };
    return self.str_intern_units(hstring::narrow_units(text[:1]));
}

// Intern Latin-1 bytes, one unit each.
fn HString* Heap.str_intern_latin1(&self, char[] data) {
    return self.str_intern_units(hstring::narrow_units(data));
}

// Intern UTF-16 units, narrowing them when none is above 0xFF.
fn HString* Heap.str_intern_utf16(&self, ushort[] data) {
    return self.str_intern_span(hstring::wide_units(data));
}

// Intern units in canonical width. A narrow run is interned as it is.
fn HString* Heap.str_intern_units(&self, Units data) {
    // Strings this long are not used as property keys, symbols, or identifiers.
    // Interning them piles dead strings into the table until the next GC, giving
    // O(n^2) memory growth in string-building loops such as buildString in the
    // test262 regExpUtils harness. A non-interned string is refcounted and so
    // freed promptly.
    //
    // The length test comes before the hash on purpose: hashing is O(len), so
    // hashing first would make every `s += chunk` rehash the whole accumulated
    // string and turn the loop O(n^2) in time even though it is already O(n) in
    // memory. These strings get `HASH_DEFERRED` and hash lazily via
    // `content_hash` if anything ever needs it.
    if (data.len > MAX_INTERN_LENGTH) {
        HString*? new_s = hstring::hstring_alloc(self, data, hstring::HASH_DEFERRED);
        if (try s = new_s) {
            // The registry is what the mark-sweep backstop and heap reset use to
            // reach a string the table does not hold.
            self.large_string_register(s);
            return s;
        }
        return null;
    }
    bool cache_unit = false;
    uint unit_index = 0;
    if (data.len == 1 && !data.wide) {
        unit_index = (uint)data.ptr[0];
        cache_unit = unit_index < UNIT_STR_CACHE_SIZE;
        if (cache_unit) {
            HString* cached = self.unit_strs[unit_index];
            if (cached != null) return cached;
        }
    }
    uint hash = self.hash_units(data);
    HString* existing = self.str_table_lookup(data, hash);
    if (existing != null) {
        if (cache_unit) {
            ((HeapHeader*)existing).set_pinned();
            self.unit_strs[unit_index] = existing;
        }
        return existing;
    }
    HString*? new_s = hstring::hstring_alloc(self, data, hash);
    if (try s = new_s) {
        // str_table_insert takes the table's owning reference, increfing and
        // marking the string interned. If it cannot, the registry keeps the
        // string reachable for reset and destroy.
        if (!self.str_table_insert(s)) { self.large_string_register(s); }
        if (cache_unit) {
            ((HeapHeader*)s).set_pinned();
            self.unit_strs[unit_index] = s;
        }
        return s;
    }
    return null;
}

// Intern units of either width that may not be canonical: a wide run with no
// unit above 0xFF, such as a slice of a wide string, is stored narrow.
fn HString* Heap.str_intern_span(&self, Units data) {
    if (!data.wide || !hstring::fits_latin1(data)) return self.str_intern_units(data);
    ushort* units = (ushort*)data.ptr;
    if (data.len <= MAX_INTERN_LENGTH) {
        char[MAX_INTERN_LENGTH] buf;
        for (uint i = 0; i < data.len; i++) buf[i] = (char)units[i];
        return self.str_intern_units(hstring::narrow_units(buf[:data.len]));
    }
    HString*? new_s = hstring::hstring_alloc_storage(self, data.len, false, hstring::HASH_DEFERRED, data.len);
    if (catch new_s) return null;
    char* dest = new_s.data_ptr();
    for (uint i = 0; i < data.len; i++) dest[i] = (char)units[i];
    new_s.finish_data();
    self.large_string_register(new_s);
    return new_s;
}

// The string of the units `[from, to)` of `s`. Both bounds must lie within the
// string; an empty range yields the empty string.
fn HString* Heap.str_slice(&self, HString* s, uint from, uint to) {
    if (from >= to) return self.str(BuiltinStr.EMPTY);
    Units u = s.units();
    u.ptr += (sz)from << (u.wide ? 1 : 0);
    u.len = to - from;
    if (u.wide || u.len < 2 || u.len > SLICE_CACHE_MAX_LEN) return self.str_intern_span(u);
    uint ci = slice_cache_index((char*)u.ptr, u.len);
    HString* hit = self.slice_cache[ci];
    if (hit != null && hit.length == u.len && hstring::same_bytes(hit.data_ptr(), u.ptr, u.len)) return hit;
    HString* r = self.str_intern_units(u);
    if (r != null && r.flags.is_interned && !r.flags.is_wide && r.length == u.len) self.slice_cache[ci] = r;
    return r;
}

// Store `src` into a slot of `owner` that holds no value yet, taking a
// reference to it and passing the write barrier.
fn void Heap.init_slot_ref(&self, HObject* owner, hobject::PropValue* slot, TVal* src) @inline {
    if (src.is_refcounted()) {
        void* ptr = src.get_heapptr();
        if (ptr != null) ((HeapHeader*)ptr).incref();
    }
    self.write_barrier(owner, *src);
    *slot = (hobject::PropValue)*src;
}

// The one-unit string holding `unit`, which may be a lone surrogate.
fn HString* Heap.str_from_unit(&self, uint unit) {
    if (unit <= 0xFF) {
        char byte = (char)unit;
        return self.str_intern_units(hstring::narrow_units((&byte)[:1]));
    }
    ushort wide = (ushort)unit;
    return self.str_intern_units(hstring::wide_units((&wide)[:1]));
}

// Intern an engine slot name as a hidden symbol. A hidden symbol shares the
// table with ordinary strings but never matches one, so no script string can
// spell a slot name. Enumeration paths skip hidden symbols.
fn HString* Heap.str_intern_hidden(&self, char[] name) {
    HString* fresh = null;
    Units units = hstring::narrow_units(name);
    if (!hstring::check_is_ascii(name)) {
        fresh = self.alloc_text(name);
        if (fresh == null) return null;
        units = fresh.units();
    }
    uint hash = self.hash_units(units);
    HString* existing = self.str_table_lookup(units, hash, true);
    if (existing != null) {
        self.free_string(fresh);
        return existing;
    }
    HString* s = fresh;
    if (s == null) {
        HString*? new_s = hstring::hstring_alloc(self, units, hash);
        if (catch err = new_s) return null;
        s = new_s;
    }
    s.hash = hash;
    s.flags.is_symbol = true;
    s.flags.is_hidden = true;
    s.flags.is_arridx = false;
    if (!self.str_table_insert(s)) { self.large_string_register(s); }
    return s;
}

// ============================================================================
// PRNG (xorshift32)
// ============================================================================

/**
 * Advance the heap's xorshift32 PRNG and return the new state.
 */
fn uint Heap.xorshift32(&self) {
    uint x = self.rnd_state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    self.rnd_state = x;
    return x;
}

// ============================================================================
// Microtask queue, the spec's PromiseJobs job queue
// ============================================================================

// Enqueue a promise reaction job as a (handler, argument, downstream) triple.
// The queue drains after each top-level script and after vm_call_fn_impl
// returns from a compiled function.
fn bool Heap.enqueue_microtask(&self, TVal handler, TVal arg, TVal downstream) {
    // Make room for the new entry; each takes 3 TVal slots. A queue whose first
    // half is already drained slides down instead of growing, so a drain that
    // keeps enqueuing its own successor runs in constant space.
    if (self.microtask_count + 1 > self.microtask_capacity && self.microtask_head >= self.microtask_capacity / 2) {
        uint pending = self.microtask_count - self.microtask_head;
        mem::move(self.microtask_queue, self.microtask_queue + self.microtask_head * 3, (sz)((usz)pending * TVal::size * 3));
        mem::clear(self.microtask_queue + pending * 3, (sz)((usz)self.microtask_head * TVal::size * 3));
        self.microtask_head = 0;
        self.microtask_count = pending;
        // The root scan walks the queue by index, so a slide can carry a job
        // below the cursor before it was marked.
        for (uint i = 0; i < pending * 3; i++) self.shade_root_tval(self.microtask_queue[i]);
    }
    if (self.microtask_count + 1 > self.microtask_capacity) {
        uint new_cap = self.microtask_capacity == 0 ? 16 : self.microtask_capacity * 2;
        usz new_bytes = (usz)new_cap * TVal::size * 3;
        TVal* new_q = (TVal*)self.realloc_func(self.heap_udata, self.microtask_queue, new_bytes);
        if (new_q == null) { return false; }
        mem::clear(new_q + self.microtask_capacity * 3, (sz)((long)(new_cap - self.microtask_capacity) * TVal::size * 3));
        self.microtask_queue = new_q;
        self.microtask_capacity = new_cap;
    }
    uint idx = self.microtask_count * 3;
    self.tval_copy_ref(&self.microtask_queue[idx], &handler);
    self.tval_copy_ref(&self.microtask_queue[idx + 1], &arg);
    self.tval_copy_ref(&self.microtask_queue[idx + 2], &downstream);
    bool was_empty = self.microtask_count == self.microtask_head;
    self.microtask_count++;
    if (was_empty && self.job_hook != null) self.job_hook(self.job_hook_runtime, self.job_hook_opaque);
    return true;
}

// Release the three references that queue slot `job` owns.
fn void Heap.release_microtask_slot(&self, uint job) {
    for (uint i = job * 3; i < job * 3 + 3; i++) {
        self.decref_tval(&self.microtask_queue[i]);
        self.microtask_queue[i].set_undefined();
    }
}

// Run every queued job, including jobs enqueued while draining, such as when a
// handler resolves another promise. A re-entrancy guard keeps a nested call
// from starting a second drain.
// `report` is false for the drains that Promise combinators run in the middle
// of their own builtin, before they have returned the promise to the caller.
// Running the jobs there is fine; REPORTING there is not -- a rejection is only
// unhandled once the turn ends, and at that point user code has not had the
// chance to attach a handler yet, so `Promise.all.call(P, [])` where P's
// resolve throws would report a rejection the very next statement handles.
fn void Heap.drain_microtasks(&self, void* vm, bool report = true, uint max_jobs = 0xFFFF_FFFFu, bool force = false) {
    if (self.host_managed_jobs && !force) return;
    if (self.microtask_draining) { return; }
    self.host_job_error = false;
    // An empty queue still has to fall through to the report: a top-level
    // `Promise.reject(x)` with no `.then` anywhere queues no job at all, and
    // is precisely the rejection most in need of reporting.
    if (self.microtask_count == 0) {
        if (report) self.report_unhandled_rejections(vm);
        return;
    }
    self.microtask_draining = true;
    defer self.microtask_draining = false;

    // Jobs that a handler enqueues append past the tail and run in this same
    // drain, which is the ordering the spec requires. The job in flight stays
    // at microtask_head, counted and visible to the GC, until it completes; an
    // enqueue may slide the queue down meanwhile, so the head is re-read
    // rather than held across the handler call.
    {
        bool interrupted = false;
        while (self.microtask_head < self.microtask_count && max_jobs > 0) {
            max_jobs--;
            if (self.gc_pending) { self.safepoint_gc(); }
            // Another agent's notification or an elapsed waitAsync timeout
            // settles its promise between jobs, so a script that spins on the
            // microtask queue still sees it.
            if (self.agent_port != null) (void)self.agent_poll_fn(self, vm);
            TVal handler    = self.microtask_queue[self.microtask_head * 3];
            TVal arg        = self.microtask_queue[self.microtask_head * 3 + 1];
            TVal downstream = self.microtask_queue[self.microtask_head * 3 + 2];

            TVal result;
            if (self.call_handler_fn != null && vm != null) {
                // Observer callbacks receive the settlement value; host jobs
                // marked false are called with no arguments (queueMicrotask).
                TVal* job_arg = downstream.is_boolean() && !downstream.get_boolean() ? null : &arg;
                result = self.call_handler_fn(vm, handler, job_arg);
            } else {
                result = arg;
            }

            ValueRoot result_root;
            self.push_value_root(&result_root, result);

            // An interrupt raised inside this job aborts the drain. The job's
            // unwind already recorded the error on has_error and left
            // uncatchable_throw set for the host boundary; settle no promise
            // with it, and drop the jobs still queued so a later drain cannot
            // resume half-dead promise state.
            if (self.uncatchable_throw) {
                interrupted = true;
            } else if (downstream.is_boolean()) {
                self.host_job_error = self.has_error;
            } else if (downstream.is_object() && downstream.get_heapptr() != null &&
                       self.microtask_after_fn != null && vm != null) {
                self.microtask_after_fn((void*)self, vm, result, downstream);
            }
            self.pop_value_root(&result_root);

            // The queue owns one reference to each value until the job has
            // completed. Release those references before advancing.
            self.release_microtask_slot(self.microtask_head++);
            if (self.host_job_error) break; // preserve later jobs for the next checkpoint

            if (interrupted) {
                // Drop the remainder of the queue.
                while (self.microtask_head < self.microtask_count) {
                    self.release_microtask_slot(self.microtask_head++);
                }
            }
        }
        if (self.microtask_head == self.microtask_count) {
            self.microtask_head = 0;
            self.microtask_count = 0;
        }
    }

    if (report && !self.host_job_error && self.microtask_count == 0) self.report_unhandled_rejections(vm);
}

// ============================================================================
// Unhandled rejection tracking
// ============================================================================

// Install the host's unhandled-rejection callback. Passing null disables
// reporting, which is the default: the engine keeps recording rejections
// either way, so a tracker installed mid-run still sees later ones.
fn void Heap.set_rejection_tracker(&self, RejectionTrackerFn fnp, void* udata) {
    self.rejection_tracker_fn = fnp;
    self.rejection_tracker_udata = udata;
}

// Record a promise that was rejected with nothing watching it.
//
// Called from promise_settle on every rejection. The verdict is provisional:
// `p.catch(...)` later in the same tick sets is_handled, and
// report_unhandled_rejections skips the entry. That is the whole reason the
// list exists rather than reporting at rejection time.
fn void Heap.track_rejection(&self, hobject::HObject* promise) {
    if (promise == null) return;
    if (self.promise_rejection_fn != null) {
        TVal pv; pv.set_object(promise);
        self.promise_rejection_fn(self, pv, (*promise.extra_ptr()).promise.result,
            false, self.promise_rejection_udata);
    }
    if ((*promise.extra_ptr()).promise.in_reject_list) return;

    uint needed = self.unhandled_count + 1;
    if (needed > self.unhandled_capacity) {
        uint new_cap = self.unhandled_capacity == 0 ? 8 : self.unhandled_capacity * 2;
        usz new_bytes = (usz)new_cap * TVal::size;
        TVal* grown = (TVal*)self.realloc_func(self.heap_udata, self.unhandled_rejections, new_bytes);
        if (grown == null) return;
        mem::clear(grown + self.unhandled_capacity,
            (sz)((long)(new_cap - self.unhandled_capacity) * TVal::size));
        self.unhandled_rejections = grown;
        self.unhandled_capacity = new_cap;
    }

    TVal pv;
    pv.set_object(promise);
    self.tval_copy_ref(&self.unhandled_rejections[self.unhandled_count], &pv);
    self.unhandled_count++;
    (*promise.extra_ptr()).promise.in_reject_list = true;
}

// Deliver the rejections that are still unhandled now that the queue is
// empty, then clear the list.
//
// The list is drained into locals before any callback runs, because a tracker
// is host code that may evaluate script and reject further promises; those
// belong to the next drain, not this one.
fn void Heap.report_unhandled_rejections(&self, void* vm) {
    if (self.unhandled_count == 0 || self.reporting_rejections) return;
    self.reporting_rejections = true;
    defer self.reporting_rejections = false;

    uint n = self.unhandled_count;

    for (uint i = 0; i < n; i++) {
        TVal pv = self.unhandled_rejections[i];
        if (pv.is_object() && pv.get_heapptr() != null) {
            hobject::HObject* p = (hobject::HObject*)pv.get_heapptr();
            (*p.extra_ptr()).promise.in_reject_list = false;
            bool still_unhandled =
                !(*p.extra_ptr()).promise.is_handled &&
                (*p.extra_ptr()).promise.state == hobject::PROMISE_REJECTED;
            if (still_unhandled && !(*p.extra_ptr()).promise.rejection_reported && self.rejection_tracker_fn != null) {
                // Reporting does not set [[PromiseIsHandled]]: a late handler
                // must still reach HostPromiseRejectionTracker.
                (*p.extra_ptr()).promise.rejection_reported = true;
                TVal reason = (*p.extra_ptr()).promise.result;
                self.rejection_tracker_fn((void*)self, vm, pv, reason, self.rejection_tracker_udata);
            }
        }
        self.decref_tval(&self.unhandled_rejections[i]);
        self.unhandled_rejections[i].set_undefined();
    }
    // Reentrant callbacks append after the batch. Transfer those owned slots
    // down only after all callbacks finish, while the full array remains a root.
    uint remaining = self.unhandled_count - n;
    for (uint i = 0; i < remaining; i++) {
        self.unhandled_rejections[i] = self.unhandled_rejections[n + i];
        self.unhandled_rejections[n + i].set_undefined();
    }
    self.unhandled_count = remaining;
}

// The policy belongs to the runtime's shared heap and defaults to disabled.
fn bool Heap.set_jit(&self, bool enabled) {
    $if $feat(SLJIT):
        if (enabled && (!types::USE_NANBOX || usz::size != 8
            || !$feat(THREADED_DISPATCH) || !jit::bind_sljit_runtime())) return false;
        self.jit_enabled = enabled;
        return true;
    $else
        return !enabled;
    $endif
}
// Test setting: warm every function on its first call and never retire an
// entry, so each function the tiers accept runs native and a fault surfaces
// in the compiler rather than behind the warmup policy.
fn bool Heap.set_jit_stress(&self, bool enabled) {
    $if $feat(SLJIT):
        self.jit_stress = enabled;
        return true;
    $else
        return !enabled;
    $endif
}

// Shared by bytecode safepoints and libregexp's backtracking timeout hook.
// poll_interrupt from a running regexp body. The host's callback may run script, and that script
// generated code calling a body through Heap.regexp_call: the block of the polling run is restored
// after it.
fn bool Heap.poll_interrupt_reentrant(&self) {
    if (self.capi_interrupt_fn == null) return self.poll_interrupt();
    re_bindings::ReCall call = self.regexp_call;
    int[2 * re_bindings::RE_CALL_GROUPS] caps = self.regexp_caps;
    bool hit = self.poll_interrupt();
    self.regexp_call = call;
    self.regexp_caps = caps;
    return hit;
}

fn bool Heap.poll_interrupt(&self) {
    if (self.uncatchable_throw || self.heap_limit_hit || mem::@atomic_load(self.interrupt_requested) != 0) return true;
    if (self.capi_interrupt_fn == null) return false;
    BkInterruptFn cb = (BkInterruptFn)self.capi_interrupt_fn;
    return cb(self.capi_runtime, self.capi_interrupt_opaque) != 0;
}

fn int regexp_interrupt(void* opaque) {
    Heap* h = (Heap*)opaque;
    if (!h.poll_interrupt_reentrant()) return 0;
    h.uncatchable_throw = true;
    return 1;
}

// A growable array of object pointers, for the collector's work lists. Keeping
// them out of the objects saves a link field per object for each list.
struct ObjStack {
    HObject** items;
    usz len;
    usz cap;
}

fn void ObjStack.push(&self, HObject* obj) {
    if (self.len == self.cap) self.grow();
    self.items[self.len++] = obj;
}

fn void ObjStack.grow(&self) @noinline {
    usz cap = self.cap == 0 ? 1024 : self.cap * 2;
    HObject** items = (HObject**)mem::realloc(self.items, (sz)(cap * @sizeof(self.items[0])));
    if (items == null) abort("out of memory growing a collector work list");
    self.items = items;
    self.cap = cap;
}

fn void ObjStack.free(&self) {
    if (self.items != null) mem::free(self.items);
    *self = {};
}
