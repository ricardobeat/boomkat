module boomkat::compiler;

import boomkat::ast;
import boomkat::types;
import boomkat::lexer;
import boomkat::bytecode;
import boomkat::hstring;
import boomkat::hobject;
import boomkat::heap;
import std::io;

// ============================================================================
// Scope management
// ============================================================================

// Push a new scope level (for blocks, functions, etc.).
fn void CompilerContext.push_scope(&self) {
    // Nothing to allocate: scope_depth alone marks the boundary.
}

// Pop the current scope level, freeing any variables declared in it.
fn void CompilerContext.pop_scope(&self) {
    if (self.scope_depth > 0) self.pop_scope_to(self.scope_depth - 1);
}

// Pop all scope entries added since `saved_depth`.
fn void CompilerContext.pop_scope_to(&self, uint saved_depth) {
    while (self.scope_depth > saved_depth) {
        ScopeEntry* top = &self.scope_stack[self.scope_depth - 1];
        // Scope markers have no register to free.
        if (top.kind == SCOPEMARK) {
            self.top_mark = top.shadowed;
        } else {
            self.free_reg(top.reg);
            self.name_top[self.bindings[(sz)(top.binding_id - 1)].name_idx] = top.shadowed;
        }
        self.scope_depth--;
    }
}

// Scopes this shallow are searched in place; deeper ones through name_top.
const uint SCOPE_SCAN_MAX = 16;

// The topmost scope entry bound to the interned string `key`, or null.
fn ScopeEntry* CompilerContext.scope_entry_of(&self, void* key) {
    uint name_idx = self.find_string_constant(key);
    if (name_idx >= self.name_top_cap || self.name_top[name_idx] == 0) return null;
    return &self.scope_stack[self.name_top[name_idx] - 1];
}

// The topmost scope entry named `name`, or null.
fn ScopeEntry* CompilerContext.scope_entry(&self, char[] name) {
    if (self.scope_depth > SCOPE_SCAN_MAX) {
        Heap* h = (Heap*)self.heap;
        return self.scope_entry_of(h.ensure_interned(h.str_intern(name)));
    }
    for (uint i = self.scope_depth; i > 0; i--) {
        if (str_eq(self.scope_stack[i - 1].name, name)) return &self.scope_stack[i - 1];
    }
    return null;
}

// The next entry down with the name of `e`, or null.
fn ScopeEntry* CompilerContext.shadowed_by(&self, ScopeEntry* e) @inline {
    return e.shadowed != 0 ? &self.scope_stack[e.shadowed - 1] : null;
}

// Push a scope marker to delimit block scope boundaries for duplicate
// let/const detection. The marker has no name and no register.
//
// `is_body` marks the marker a function body opens, as opposed to a nested
// BlockStatement. The body's top-level lexical names must not collide with
// the parameter list (ECMA-262 early errors for function bodies), while a
// nested block's may shadow it, so the parameter check sees through this
// marker and stops at any other.
fn void CompilerContext.push_scope_marker(&self, bool is_body = false) {
    // The stack grows on the heap, so the only failure is allocation, which
    // ensure_scope_cap records. A dropped entry would hide a declaration from
    // shadowing, TDZ and duplicate checks, so it must never be silent.
    self.ensure_scope_cap();
    if (self.scope_depth >= self.scope_cap) { self.scope_overflow = true; }
    if (self.scope_depth < self.scope_cap) {
        self.scope_stack[self.scope_depth].name = (char[]){};
        self.scope_stack[self.scope_depth].reg = 0;
        self.scope_stack[self.scope_depth].kind = SCOPEMARK;
        self.scope_stack[self.scope_depth].binding_id = 0;
        self.scope_stack[self.scope_depth].ast_binding = 0;
        self.scope_stack[self.scope_depth].is_captured = false;
        self.scope_stack[self.scope_depth].is_param = false;
        self.scope_stack[self.scope_depth].is_body_mark = is_body;
        self.scope_stack[self.scope_depth].reg_floor = self.scope_reg_floor();
        self.scope_stack[self.scope_depth].shadowed = self.top_mark;
        self.scope_depth++;
        self.top_mark = self.scope_depth;
    }
}

// ES2026 §14.7.4.1 / §14.7.5.1 early error for `var` declarations: a var
// binding must not collide with a let/const/class binding in scope, including
// the lexical names of an enclosing for-head (the body's var may recurse into
// nested blocks). Same-block conflicts are caught by the block() pre-scan, so
// this walks the whole stack past block markers. No-op for non-VAR kinds.
// Call only from var-declaration sites, not from catch-param or
// function-declaration paths, which follow different scoping rules.
fn void? CompilerContext.check_var_lex_conflict(&self, char[] name, ScopeKind kind) {
    if (kind != ScopeKind.VAR) {
        return;
    }
    uint i = self.scope_depth;
    while (i > 0) {
        i--;
        ScopeEntry* e = &self.scope_stack[i];
        if ((e.kind == ScopeKind.LET || e.kind == ScopeKind.CONST) && str_eq(e.name, name)) {
            return self.fail("lexical declaration cannot share a name with a var declaration")~;
        }
        // A block-scope FunctionDeclaration's entry is VAR (the register is
        // the B.3.3 hoisting target) but the binding is also lexical in its
        // block, so a `var` in a nested block would collide with that lexical
        // shadow. has_conflicting_lexical_name documents the matching read.
        if (e.kind == ScopeKind.VAR && e.is_fn_decl && str_eq(e.name, name)) {
            return self.fail("lexical declaration cannot share a name with a var declaration")~;
        }
    }
}

// ECMA-262 early error: a lexical declaration at the top level of a function
// or catch body may not redeclare a parameter of that scope. `function f(p) {
// let p; }` is a SyntaxError, while a body `var` of the same name is legal
// (it is the same binding), so the is_param flag is what this keys off.
//
// The walk stops at the first real block boundary, since a nested block may
// shadow parameters. It crosses at most one body marker, the one for this
// declaration's own scope. A second crossing would reach an enclosing
// function's parameters, which this declaration may legally shadow.
fn void? CompilerContext.check_lexical_redeclares_param(&self, char[] name) {
    if (self.is_param_name(name)) return self.fail("lexical declaration cannot redeclare a parameter")~;
}

// Declare a variable in the current scope.
//
// `is_param` marks a formal or catch parameter. Such a binding is pushed with
// kind VAR (it shares `var`'s register and env treatment) but a body
// `let`/`const` may not redeclare it, so the flag is what lets the
// duplicate-lexical walk tell it apart from a real `var`.
//
// `is_fn_decl` marks a FunctionDeclaration inside a Block, which is BOTH
// block-scoped lexical (PUTLEX) AND B.3.3-hoisted to function scope (the
// register this entry holds). See ScopeEntry.is_fn_decl for the consumers.
fn ushort CompilerContext.declare_var(&self, char[] name, ScopeKind kind, bool is_param = false, bool is_fn_decl = false) {    ushort reg = self.alloc_reg();
    // Lexical bindings must survive env-elision when a closure can read them
    // through the env chain (see has_lexical_bindings in the elide/needs_env
    // gates).
    if (kind == LET || kind == CONST) {
        self.has_lexical_bindings = true;
    }
    // Intern `name` and store the stable slice. Callers may pass a stack buffer
    // (class.c3 builds `__super__N` etc. into `char[32]` locals), and a dangling
    // slice in scope_stack would later compare equal to unrelated names.
    HString* name_hs = ((Heap*)self.heap).str_intern(name);
    char[] stable_name = name_hs == null ? name : self.name_text(name_hs);
    // Push all lexical declarations, even at global scope, to detect duplicates.
    // A global var needs no entry, but a global parameter (a top-level catch
    // clause's) does, so a body `let` can see it.
    bool push_scope = !self.is_global || kind != VAR || is_param
        || (kind == VAR && self.is_slot_global_name(name));
    // See push_scope_marker: a dropped entry is a silent wrong answer.
    if (push_scope) { self.ensure_scope_cap(); }
    if (push_scope && self.scope_depth >= self.scope_cap) { self.scope_overflow = true; }
    uint name_idx = push_scope ? self.add_string_constant(name) : 0;
    if (push_scope && !self.ensure_name_top(name_idx)) push_scope = false;
    if (push_scope && self.scope_depth < self.scope_cap) {
        // Locals referenced inside nested callable bodies (or reachable by
        // direct eval) must be env-resident: force every access through
        // GETVAR/PUTVAR so closure and eval reads/writes stay coherent
        // (the resolver supplies the capture set).
        // A lexical binding of a block nested in global code, or a module's own private one, is as
        // private as a function's: no other Script, importer or indirect eval reaches it, only the
        // closures the resolver saw.
        bool lexical_global = self.is_global && kind != VAR && kind != SCOPEMARK && !self.in_eval_code;
        LexPlace place = lexical_global ? self.global_lex_place(name) : PROGRAM;
        bool in_block = place != PROGRAM;
        bool is_private = place == BLOCK || (place == PROGRAM && lexical_global && self.is_module && self.is_private_lex_name(name));
        bool captured = kind != SCOPEMARK
                     && (self.is_global && !is_private ? !(kind == VAR && self.is_slot_global_name(name)) : self.is_captured_name(name));
        // A `let`/`const` enters its temporal dead zone the moment the binding
        // is declared: any read before the declaration's `PUTLEX`/`PUTLEX_C`
        // emits must throw ReferenceError.  Marking the entry here forces
        // `resolve_var` to emit `GETVAR` (which reads the TDZ sentinel that
        // `block()` / `for_of` / `class` install via `INITTZ`).  Cleared by
        // `emit_var_store` after the publishing `PUTLEX` runs.
        bool is_tdz = kind == LET || kind == CONST;
        uint binding_id = (uint)self.bindings.len + 1;
        self.bindings.push({
            .name_idx = name_idx,
            .reg = reg,
            .kind = kind,
            .is_captured = captured,
            .is_param = is_param,
            .is_catch_param = false,
            .in_block = in_block,
            .is_private = is_private,
        });
        self.scope_stack[self.scope_depth].name = stable_name;
        self.scope_stack[self.scope_depth].reg = reg;
        self.scope_stack[self.scope_depth].kind = kind;
        self.scope_stack[self.scope_depth].binding_id = binding_id;
        self.scope_stack[self.scope_depth].ast_binding = 0;
        self.scope_stack[self.scope_depth].is_captured = captured;
        self.scope_stack[self.scope_depth].is_tdz = is_tdz;
        self.scope_stack[self.scope_depth].is_param = is_param;
        self.scope_stack[self.scope_depth].is_catch_param = false;
        self.scope_stack[self.scope_depth].is_fn_decl = is_fn_decl;
        self.scope_stack[self.scope_depth].is_slot_global =
            kind == VAR && self.is_slot_global_name(name);
        uint floor = self.scope_reg_floor();
        self.scope_stack[self.scope_depth].reg_floor = (uint)reg + 1 > floor ? (uint)reg + 1 : floor;
        if (captured) { self.has_captured_local = true; }
        self.scope_stack[self.scope_depth].shadowed = self.name_top[name_idx];
        self.scope_depth++;
        self.name_top[name_idx] = self.scope_depth;
    }
    return reg;
}

// Lexical bindings enter the compiler's scope with their runtime INITTZ,
// before any statement or initializer can refer to them. Match the declaration
// node when it is reached, rather than a same-spelled binding in an outer scope.
fn ushort CompilerContext.declare_ast_lexical(&self, char[] name, ScopeKind kind, uint node, bool is_param = false) {
    ScopeEntry* e = self.scope_entry(name);
    if (node != 0 && e != null && e.ast_binding == node && e.kind == kind) return e.reg;
    ushort reg = self.declare_var(name, kind, is_param);
    if (self.scope_depth > 0) {
        e = &self.scope_stack[self.scope_depth - 1];
        if (e.reg == reg && e.kind == kind) e.ast_binding = node;
    }
    return reg;
}

// Mark captured every binding named `name` under stack index `depth`, which code in a scope
// opening there writes by name (an Annex B block function's var). capture_shadowed_names has
// already put them in the environment from their start, as every access must agree.
fn void CompilerContext.capture_outer_name(&self, char[] name, uint depth) {
    for (ScopeEntry* e = self.scope_entry(name); e != null; e = self.shadowed_by(e)) {
        if (e < &self.scope_stack[depth]) self.mark_scope_captured((uint)(e - self.scope_stack));
    }
}

// Capture status is mirrored into the persistent declaration record so later
// analyses retain the decision after scope pop and register reuse.
fn void CompilerContext.mark_scope_captured(&self, uint index) {
    if (index >= self.scope_depth) return;
    ScopeEntry* entry = &self.scope_stack[index];
    if (entry.kind == SCOPEMARK) return;
    entry.is_captured = true;
    if (entry.binding_id != 0 && entry.binding_id <= (usz)self.bindings.len) {
        self.bindings[(sz)(entry.binding_id - 1)].is_captured = true;
    }
    self.has_captured_local = true;
}

fn void CompilerContext.mark_scope_catch_param(&self, uint index) {
    if (index >= self.scope_depth) return;
    ScopeEntry* entry = &self.scope_stack[index];
    if (entry.kind == SCOPEMARK) return;
    entry.is_catch_param = true;
    if (entry.binding_id != 0 && entry.binding_id <= (usz)self.bindings.len) {
        self.bindings[(sz)(entry.binding_id - 1)].is_catch_param = true;
    }
}

// Resolve a variable name to its register. Searches from innermost scope out.
// Returns SCOPE_ERROR if not found or if the variable is captured (must go
// through the environment chain instead of using a register) or is in TDZ
// (must go through the env so the runtime TDZ sentinel throws ReferenceError).
// True when a with-env may be in scope for the code being compiled: either
// this function pushes one (`with` in its own body) or it was compiled inside
// an enclosing `with`, whose env record its closures capture. Every
// with-aware decision (dynamic name resolution, the withheld register and
// fused-op fast paths, SnapshotReference stores) reads this rather than the
// raw cur_with_depth, which counts only this function's own with-envs.
fn bool CompilerContext.in_with(&self) @inline {
    return self.cur_with_depth > 0 || self.outer_with;
}

fn ushort? CompilerContext.resolve_var(&self, char[] name) {
    // Inside `with`, every identifier is dynamically scoped: the with-object
    // may own the name and shadow the static binding, so force the
    // environment lookup (GETVAR walks the with-env chain at runtime).
    if (self.in_with()) {
        return SCOPE_ERROR~;
    }
    // If captured (e.g. shadowed by a let/const in an inner scope),
    // force environment lookup so the VM walks the lex_env chain.
    // Same for a `let`/`const` in its temporal dead zone: register
    // access would bypass the INITTZ sentinel and return `undefined`,
    // violating §13.3.1 / §14.3.1.2 (TDZ must throw ReferenceError
    // until the initialiser's PUTLEX/PUTLEX_C runs).
    ScopeEntry* e = self.scope_entry(name);
    if (e == null || e.is_captured || e.is_tdz) return SCOPE_ERROR~;
    return e.reg;
}

// Put the `let`, `const` and class bindings declared since scope depth `depth` back in their dead
// zone, for code that control flow can reach before their initializers ran: reads and writes take
// the checked environment route (resolve_var) until a store clears the mark again.
fn void CompilerContext.reenter_tdz(&self, uint depth) {
    for (uint i = depth; i < self.scope_depth; i++) {
        ScopeEntry* e = &self.scope_stack[i];
        if (e.kind == LET || e.kind == CONST) e.is_tdz = true;
    }
}

// Resolve a REGISTER-RESIDENT top-level `var` (is_slot_global) to its home
// register. Walks the whole scope stack (a `var` is function/global scoped,
// never block scoped), skipping SCOPEMARKs but yielding to any matching
// block-shadowing `let`/`const`, which must keep resolving through the env.
// Returns SCOPE_ERROR when shadowed or when the entry is captured/TDZ.
fn ushort? CompilerContext.resolve_slot_global(&self, char[] name) {
    // Same dynamic-scope rule as resolve_var: inside `with` the name may
    // resolve to the with-object, so never use the home register.
    if (self.in_with()) {
        return SCOPE_ERROR~;
    }
    uint i = self.scope_depth;
    while (i > 0) {
        i--;
        ScopeEntry* e = &self.scope_stack[i];
        if (e.kind == SCOPEMARK) { continue; }
        if (!str_eq(e.name, name)) { continue; }
        if (e.kind == LET || e.kind == CONST) { return SCOPE_ERROR~; }
        if (e.is_slot_global) {
            if (e.is_captured || e.is_tdz) { return SCOPE_ERROR~; }
            return e.reg;
        }
        return SCOPE_ERROR~;
    }
    return SCOPE_ERROR~;
}

// Record where the program declares each name (LexPlace). Nothing is classified when direct eval or
// `with` can reach the program's bindings by name.
fn void CompilerContext.classify_global_lexicals(&self) {
    ast::AstIndex* idx = ast::index_state;
    if (self.in_eval_code
        || (idx.res.scopes.data[1].flags & (ast::SCOPE_HAS_EVAL | ast::SCOPE_CAPTURE_ALL | ast::SCOPE_HAS_WITH)) != 0) return;
    self.global_lex_places.init_zero((sz)idx.tree.atoms.count() + 1);
    for (uint i = idx.res.func_start.data[1]; i < idx.res.func_start.data[2]; i++) {
        ast::Binding* b = &idx.res.bindings.data[idx.res.func_items.data[i]];
        bool program = b.scope == 1 || b.kind == ast::DeclKind.VAR || b.kind == ast::DeclKind.ANNEXB_VAR;
        LexPlace* p = &self.global_lex_places.data[b.name];
        LexPlace place = program ? PROGRAM : BLOCK;
        *p = *p == UNKNOWN || *p == place ? place : BOTH;
    }
}

fn LexPlace CompilerContext.global_lex_place(&self, char[] name) {
    uint atom = ast::index_state.tree.atoms.find(name);
    return atom < self.global_lex_places.len ? self.global_lex_places[atom] : UNKNOWN;
}

// True when `name` is one of the module's private top-level lexical bindings (gen_module_slots).
fn bool CompilerContext.is_private_lex_name(&self, char[] name) {
    return self.private_lex_name_idxs.len != 0 && self.private_lex_name_idxs.contains(self.add_string_constant(name));
}

// True when `name` was kept in a register by module binding resolution.
// Interned constants dedupe by content, so comparing indexes is safe.
fn bool CompilerContext.is_slot_global_name(&self, char[] name) {
    return self.is_slot_global_name_index(self.add_string_constant(name));
}

// True when the constant-pool index names a REGISTER-RESIDENT top-level var.
fn bool CompilerContext.is_slot_global_name_index(&self, uint name_idx) {
    if (self.slot_global_name_idxs.len == 0) return false;
    return self.slot_global_name_idxs.contains(name_idx);
}

// Resolve a REGISTER-RESIDENT var to its home register by constant-pool index
// (the form emit_ident_read has in hand). Recovers the name string and defers
// to resolve_slot_global, so block-shadowing is honored identically.
fn ushort? CompilerContext.resolve_slot_global_by_index(&self, uint name_idx) {
    HString* name_hstr = (HString*)self.constants[name_idx].get_heapptr();
    return self.resolve_slot_global(self.name_text(name_hstr));
}

// Resolve a variable name to its register REGARDLESS of capture status.
// Only for declaration-site checks (e.g. `var` redeclaration must reuse the
// existing binding, never re-declare and clobber the env value). Normal
// reads/writes must use resolve_var so captured locals stay env-resident.
fn ushort? CompilerContext.find_local_reg(&self, char[] name) {
    // Only VAR and param entries match. LET/CONST live in a separate lex_env, and
    // Annex B.3.3.1 step ii treats a lex-vs-var conflict as the signal to skip the
    // var binding. Returning a LET/CONST register would make
    // emit_block_scoped_fn_decls overwrite the lexical slot with the closure.
    ScopeEntry* e = self.scope_entry(name);
    if (e == null || (e.kind != ScopeKind.VAR && !e.is_param)) return SCOPE_ERROR~;
    return e.reg;
}


// True when an existing `name` binding was already declared and is
// env-resident (its value lives in an EnvRecord, not in a register the
// compiler owns). A re-`var` declaration over such a binding must walk the
// env chain to update it (PUTVAR), not write through the register and
// create a shadow DECLVAR in var_env: a sloppy catch body's `var x` that
// reuses the catch parameter (B.3.5) is the canonical case, where the
// binding lives in the catch's lex_env above the var_env; an is_captured
// hoisted `var` from a function body is a second case (the env is the
// authoritative store the moment any nested closure observes the name).
//
// The opposite case — register-resident: an uncaptured hoisted `var` or
// uncaptured formal parameter. The compiler's register IS the binding's
// storage; PUTVAR would write to var_env AND clear the source register
// (post-store decref in vm_execute.c3), leaving the next register read
// with `undefined` while var_env claims the new value. DECLVAR is correct
// there.
fn bool CompilerContext.is_existing_local_env_resident(&self, char[] name) {
    ScopeEntry* e = self.scope_entry(name);
    // A catch parameter's binding is published via PUTLEX into the
    // catch's lex_env above var_env, so any re-declaration that reuses
    // the existing register must walk the chain to update it (PUTVAR).
    // is_captured alone misses the top-level case where the force-capture
    // code is skipped — the binding is still in lex_env but is_captured
    // stays false.
    return e != null && (e.is_captured || e.is_catch_param);
}

// Whether the innermost binding of `name` is a catch parameter.
fn bool CompilerContext.names_catch_param(&self, char[] name) {
    ScopeEntry* e = self.scope_entry(name);
    return e != null && e.is_catch_param;
}

// The lowest stack index a declaration here shares a scope with: above the
// nearest marker, or the one under it when that marker opens a function body.
fn uint CompilerContext.same_scope_floor(&self) {
    uint floor = self.top_mark;
    if (floor != 0 && self.scope_stack[floor - 1].is_body_mark) floor = self.scope_stack[floor - 1].shadowed;
    return floor;
}

// Resolve `name` to its register only if it is bound in the scope a function
// declaration at the current position belongs to.
//
// A redeclaration of the same name in that scope is the very same binding, so
// the second declaration must write into the register the first one already
// uses (see function_declaration); allocating a fresh one leaves code emitted
// between the two pointing at a stale object. Stopping at a nested block's
// SCOPEMARK is what keeps that reuse from reaching an enclosing scope's
// binding, which a block-nested declaration is free to shadow.
//
// Like check_lexical_redeclares_param, the walk sees through AT MOST ONE body
// marker: hoist_decls declares the body's function names before block()
// pushes that marker, so the binding a textual-position declaration must
// reuse sits just below it.
fn ushort? CompilerContext.find_same_scope_reg(&self, char[] name) {
    ScopeEntry* e = self.scope_entry(name);
    if (e == null || e < &self.scope_stack[self.same_scope_floor()]) return SCOPE_ERROR~;
    return e.reg;
}

// True when `name` is already bound as a formal or catch PARAMETER while
// scanning outward from the current position, stopping at the first body
// mark. A catch parameter declared in an ENCLOSING catch does not count:
// is_param_name answers "the nearest binding of this name", which is what
// the var-hoist skip and the publish skip need. B.3.3.1's parameterNames
// nuance (formals exempt, catch bindings do not) is handled at publish
// time by is_formal_param_name, which walks from the formal region instead.
//
// The hoisting pass uses this for the one case where a hoisted `var` must not
// create a binding: ES2026 §10.2.11 step 27 initializes a var-declared name to
// undefined only when it is NOT already a parameter name, so
// `function f(p){ if (false) { var p = 1; } return p; }` must return the
// ARGUMENT, not undefined. Leaving the parameter's own binding in place (and
// emitting no LDUNDEF) is what keeps that value alive; declaring afresh would
// both write undefined and leave reads pointed at a second, empty slot.
//
// Gated on `is_param` rather than plain name presence: at hoist time the only
// bindings in scope ARE the parameters (the body has not been parsed), but the
// narrower test keeps this correct if that ever stops holding.
fn bool CompilerContext.is_param_name(&self, char[] name) {
    ScopeEntry* floor = &self.scope_stack[self.same_scope_floor()];
    for (ScopeEntry* e = self.scope_entry(name); e != null && e >= floor; e = self.shadowed_by(e)) {
        if (e.is_param) return true;
    }
    return false;
}

// Declare a binding for a for-in/for-of head or a destructuring declarator and
// return the register it lives in.
//
// A `var` name does NOT introduce a new binding here: it was already hoisted to
// the enclosing function scope, so this site must write into the register that
// hoisted binding owns. Calling declare_var unconditionally would allocate a
// FRESH register, leave the hoisted one holding its LDUNDEF, and (for a
// for-head) drop the new entry at the loop's pop_scope_to — so a read
// afterwards returns undefined instead of the value that was bound.
// The accompanying DECLVAR keeps the env slot correct, which is why the bug
// is invisible at global scope and for captured locals (both env-resident)
// and only bites register-resident function locals.
//
// Mirrors the reuse-or-declare handling at the plain `for (var i = ...)` and
// identifier `var` statement declaration sites. `let`/`const` DO introduce a
// fresh binding at each of these sites, so they always declare.
fn ushort CompilerContext.declare_binding_var(&self, char[] name, ScopeKind kind) {
    if (kind != ScopeKind.VAR) {
        return self.declare_var(name, kind);
    }
    // Capture-blind lookup: a captured var is still the same binding.
    ushort? existing = self.find_local_reg(name);
    if (try er = existing) {
        if (self.in_with()) self.mark_var_captured(name);
        return er;
    }
    ushort reg = self.declare_var(name, kind);
    if (self.in_with()) self.mark_var_captured(name);
    return reg;
}

// Force every read of `name` in this function through the environment, by
// marking its innermost scope entry captured. A `var` declared inside a `with`
// needs this: the with-object may own the name and swallow the store, so the
// write goes through the env (WTWR, SnapshotPutValue) and reads must do the
// same or the register keeps a value the binding never received. The capture
// scan cannot see it, a declarator at the top of a `with` body reads as a
// binder. is_captured and has_captured_local flip together, or finish()'s
// env-elision would NOP the declaration's env write (see the for-in head in
// statements.c3 for the same pairing).
fn void CompilerContext.mark_var_captured(&self, char[] name) {
    for (uint j = self.scope_depth; j > 0; j--) {
        uint idx = j - 1;
        if (self.scope_stack[idx].kind == SCOPEMARK) continue;
        if (str_eq(self.scope_stack[idx].name, name)) {
            self.mark_scope_captured(idx);
            return;
        }
    }
}

// Return the constant-pool name index for `reg`'s binding when it is a CONST
// declaration in scope_stack; return 0xFFFFFFFF otherwise. Used at every
// register-only write site (postfix INC/DEC, plain/compound/logical
// assignment) so a const violation is routed through PUTVAR_ASSIGN /
// INC_VAR or DEC_VAR instead of silently succeeding on a bare register op.
//
// Returns 0xFFFFFFFF (not 0) for "no match" because add_string_constant can
// legitimately return 0 for the very first string interned into a fresh pool,
// and the caller compares against the sentinel to decide whether to emit the
// const-checking opcode.
//
// Adds the binding's name to the constant pool on hit, which is idempotent since the same
// string always interns to the same index), so the caller's emitted opcode
// references a valid pool slot.
fn uint CompilerContext.find_const_name_idx(&self, ushort reg) {
    for (uint i = self.first_entry_reaching(reg); i < self.scope_depth; i++) {
        ScopeEntry* e = &self.scope_stack[i];
        // A register holds one binding at a time, so the first holder decides.
        if (e.kind == SCOPEMARK || e.reg != reg) continue;
        return e.kind == ScopeKind.CONST ? self.add_string_constant(e.name) : 0xFFFFFFFF;
    }
    return 0xFFFFFFFF;
}

// Check if a register is the slot of a declared local variable/let/const/param.
// Returns true if the register holds a live local binding that must NOT be
// freed by expression_statement (the binding outlives the expression).
fn bool CompilerContext.is_local_var_reg(&self, ushort reg) {
    for (uint i = self.first_entry_reaching(reg); i < self.scope_depth; i++) {
        if (self.scope_stack[i].kind != SCOPEMARK && self.scope_stack[i].reg == reg) return true;
    }
    return false;
}

// The lowest stack index whose binding register may be `reg`: reg_floor rises
// up the stack, and every entry under the first one above `reg` sits below it.
// Registers mostly rise with it, so a search by register usually ends here.
fn uint CompilerContext.first_entry_reaching(&self, ushort reg) {
    uint lo = 0;
    uint hi = self.scope_depth;
    while (lo < hi) {
        uint mid = lo + (hi - lo) / 2;
        if (self.scope_stack[mid].reg_floor > reg) { hi = mid; } else { lo = mid + 1; }
    }
    return lo;
}

// Shield a computed-member key register from GETPROP's in-place
// ToPropertyKey writeback: if the caller passes a live-local reg,
// copy it to a fresh temp so GETPROP can safely mutate the temp
// instead of the local. Any callsite emitting `GETPROP _, obj, key`
// on a caller-owned key MUST route the key through this helper first.
// Returns either the original reg (safe) or the temp copy.
fn ushort CompilerContext.shield_computed_key(&self, ushort key_reg) {
    if (!self.is_local_var_reg(key_reg)) return key_reg;
    ushort tmp = self.alloc_reg();
    self.emit_abc(Opcode.LDREG, (uint)tmp, (uint)key_reg, 0);
    return tmp;
}

// True when a bare-identifier assignment to `name` is STATICALLY RESOLVABLE,
// so the RESOLVEVAR probe and its THROW_UNRESOLVED guard are provably dead.
//
// PutValue (ES2026 §13.15.2 step 1) requires a strict assignment to observe
// whether its LHS resolves BEFORE the RHS runs, which is what those two
// instructions implement. A binding this compiler declared in the current
// function always resolves: it exists in the environment from the moment the
// scope is entered (DECLVAR / INITTZ run at function entry), so the probe can
// only ever answer "found".
//
// The TDZ entries are deliberately excluded. A `let`/`const` still holds its
// sentinel until the initialiser's PUTLEX publishes it, and reaching it early
// must throw ReferenceError; that throw comes from the access path, so the
// binding has to keep going through the guarded route while `is_tdz` is set.
// SCOPEMARK entries are skipped, and the walk stops at the first name match
// so an inner shadowing binding decides the answer, not an outer one.
fn bool CompilerContext.is_statically_resolvable_local(&self, char[] name) {
    if (self.is_global) return false;
    // Inside `with`, the with-object may own the name and shadow the static
    // binding, so resolvability is dynamic (same rule as resolve_var).
    if (self.in_with()) return false;
    uint i = self.scope_depth;
    while (i > 0) {
        i--;
        ScopeEntry* e = &self.scope_stack[i];
        if (e.kind == SCOPEMARK) continue;
        if (str_eq(e.name, name)) {
            return !e.is_tdz;
        }
    }
    return false;
}
