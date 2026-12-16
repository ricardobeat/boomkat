// Optimizing tier: loop-invariant receiver guards and bounds-check elimination.
//
// A loop whose body only reads and writes array elements and object fields (and does numeric
// work) can prove once, at the header's entry, what its accesses would otherwise test on every
// iteration:
//
//   - an element receiver register holds a dense array without indexed named properties
//     (ELEM_KNOWN), and its dense storage outlasts the loop bound, so the access's bounds
//     test is redundant (ELEM_IN_BOUNDS),
//   - a field receiver register holds an object of the shape the field access expects, plain
//     for an overwrite, so the access needs no shape guard of its own.
//
// The guards are checked before the header's body, on the way into the loop from outside it; a
// back edge goes directly to the body's label (OptCg.emit_loop_guards).
module boomkat::jit @feat(SLJIT);

import boomkat::bytecode;
import boomkat::compiler;
import boomkat::heap;
import boomkat::hobject;
import boomkat::types;
import std::collections::list;

struct OptLoopRecv {
    uint reg;
    char elem;
    uint shape;
    bool plain;
    bool shape_bad;
}

struct OptLoopField {
    uint node;
    uint reg;
    uint shape;
    bool plain;
}

struct OptLoopBound {
    bool ok;
    uint node;
    uint reg;
    char cc;
}

struct OptLoopBoundPair {
    uint reg;
    uint index_phi;
    long offset;
    long low;
}

struct OptLoopAccess {
    uint node;
    uint reg;
    uint block;
    uint index;
}

// A guard's condition codes: the branch condition the loop body executes under.
const char LOOP_COND_LT = 0;
const char LOOP_COND_LE = 1;
const char LOOP_COND_GT = 2;
const char LOOP_COND_GE = 3;
const char LOOP_COND_EQ = 4;
const char LOOP_COND_NE = 5;

// The condition of JMP_* row `row` (OptBuild.cmp_branch), as the body takes it.
fn char opt_row_cond(char row) {
    switch (row) {
        case 0: return LOOP_COND_GE;
        case 1: return LOOP_COND_GT;
        case 2: return LOOP_COND_LE;
        case 3: return LOOP_COND_LT;
        case 4: return LOOP_COND_LT;
        case 5: return LOOP_COND_LE;
        case 6: return LOOP_COND_GT;
        case 7: return LOOP_COND_GE;
        case 8: return LOOP_COND_EQ;
        default: return LOOP_COND_NE;
    }
}

fn char opt_negate_cond(char c) {
    switch (c) {
        case LOOP_COND_LT: return LOOP_COND_GE;
        case LOOP_COND_LE: return LOOP_COND_GT;
        case LOOP_COND_GT: return LOOP_COND_LE;
        case LOOP_COND_GE: return LOOP_COND_LT;
        case LOOP_COND_EQ: return LOOP_COND_NE;
        default: return LOOP_COND_EQ;
    }
}

// Whether `op` can run in a loop whose array layouts the guards assume are unchanged: no call,
// allocation, property add or other operation that could move or grow a receiver's storage.
fn bool opt_loop_safe_op(OptOp op) {
    switch (op) {
        case CONST_I32: case CONST_F64: case CONST_OBJ: case THIS:
        case CHECK_I32: case CHECK_NUM: case LOAD_CAP:
        case LOAD_ELEM: case STORE_ELEM: case LOAD_FIELD: case LOAD_LENGTH: case STORE_FIELD:
        case PHI: case STORE_VALUE: case COPY:
        case ADD_I32: case SUB_I32: case MUL_I32: case AND_I32: case OR_I32: case XOR_I32: case NOT_I32:
        case SHL_I32: case SAR_I32: case SHR_I32: case MOD_I32:
        case I32_TO_F64: case F64_TO_I32:
        case ADD_F64: case SUB_F64: case MUL_F64: case DIV_F64: case NEG_F64: case MATH:
        case LOAD_VAR: case LOAD_GLOBAL: case STORE_GLOBAL: case STEP_GLOBAL:
        case GUARD_BINDING: case GUARD_CAPTURE:
        case COPY_WINDOW: case STORE_CONST: case TYPEOF: case INSTANCEOF: case MOVE_WINDOW:
        case COMPARE: case LNOT:
        case JUMP: case BRANCH: case BRANCH_TRUTH: case EXIT: case SUNK:
            return true;
        default:
            return false;
    }
}

// The window register of the receiver of element access node `n`, else NO_NODE.
fn uint opt_element_receiver(OptGraph* g, OptNode* n) {
    CompiledFunction* cf = g.fns[n.fidx].f;
    bytecode::DecodedBytecode d = bytecode::decode_bytecode(cf.code, cf.code_count, n.pc);
    if (!d.valid) return NO_NODE;
    uint reg;
    if (n.op == OptOp.LOAD_ELEM) {
        if (d.insn.op != Opcode.GETPROP && d.insn.op != Opcode.GETPROP_CACHE) return NO_NODE;
        reg = d.insn.b;
    } else {
        if (d.insn.op != Opcode.PUTPROP) return NO_NODE;
        reg = d.insn.a;
    }
    return reg + g.fns[n.fidx].reg_base;
}

// Whether the feedback of element access node `n` has met dense arrays only: no typed array,
// other object class or string, which the loop's entry guard would reject every time.
fn bool opt_elem_feedback_arrays(OptGraph* g, OptNode* n) {
    CompiledFunction* cf = g.fns[n.fidx].f;
    bytecode::DecodedBytecode d = bytecode::decode_bytecode(cf.code, cf.code_count, n.pc);
    if (!d.valid || cf.ic_entries == null) return false;
    uint at = d.next_pc - 1;
    if (!opt_elem_arrays_only(cf, at)) return false;
    if ((n.cc & ELEM_STRING) != 0) return false;
    return (((hobject::ICEntry*)cf.ic_entries)[at].feedback & hobject::FB_STRING_RECV) == 0;
}

// The window register of the receiver of LOAD_LENGTH node `n`, else NO_NODE.
fn uint opt_length_receiver(OptGraph* g, OptNode* n) {
    CompiledFunction* cf = g.fns[n.fidx].f;
    bytecode::DecodedBytecode d = bytecode::decode_bytecode(cf.code, cf.code_count, n.pc);
    if (!d.valid) return NO_NODE;
    if (d.insn.op != Opcode.GETPROPC && d.insn.op != Opcode.GETPROPC_CACHED) return NO_NODE;
    return d.insn.b + g.fns[n.fidx].reg_base;
}

// The window register of the receiver of own-field node `n` (LOAD_FIELD or STORE_FIELD), else
// NO_NODE.
fn uint opt_field_receiver(OptGraph* g, OptNode* n) {
    CompiledFunction* cf = g.fns[n.fidx].f;
    bytecode::DecodedBytecode d = bytecode::decode_bytecode(cf.code, cf.code_count, n.pc);
    if (!d.valid) return NO_NODE;
    uint reg;
    if (d.insn.op == Opcode.GETTHISC || d.insn.op == Opcode.PUTTHISC) return OPT_LOOP_THIS;
    if (n.op == OptOp.LOAD_FIELD) {
        if (d.insn.op != Opcode.GETPROPC && d.insn.op != Opcode.GETPROPC_CACHED) return NO_NODE;
        reg = d.insn.b;
    } else {
        if (d.insn.op != Opcode.PUTPROPC) return NO_NODE;
        reg = d.insn.a;
    }
    return reg + g.fns[n.fidx].reg_base;
}

// Whether node `n` of the loop writes window register `reg`.
fn bool opt_node_writes_reg(OptGraph* g, OptNode* n, uint reg) {
    if (n.home == reg) return true;
    if (!compiler::moveelim_roles_ready) compiler::moveelim_init_roles();
    CompiledFunction* cf = g.fns[n.fidx].f;
    bytecode::DecodedBytecode d = bytecode::decode_bytecode(cf.code, cf.code_count, n.pc);
    if (!d.valid) return true;
    if (compiler::moveelim_roles[d.insn.op.ordinal].a_write && d.insn.a + g.fns[n.fidx].reg_base == reg) return true;
    return false;
}

// Whether the cache of own-field node `n` has been filled: an empty one names no real shape (a
// proxy's would match it), which only the access's own guard may meet, to leave and reoptimize.
fn bool opt_field_warm(OptGraph* g, OptNode* n) {
    CompiledFunction* cf = g.fns[n.fidx].f;
    bytecode::DecodedBytecode d = bytecode::decode_bytecode(cf.code, cf.code_count, n.pc);
    if (!d.valid || cf.ic_entries == null) return false;
    hobject::ICEntry* ic = &((hobject::ICEntry*)cf.ic_entries)[d.next_pc - 1];
    return (void*)ic.key.borrow() != null;
}

// Whether any node of the loop (member blocks) writes window register `reg`.
fn bool opt_loop_writes_reg(OptGraph* g, bool* member, uint reg) {
    if (reg == OPT_LOOP_THIS) return false;
    foreach (pos, &blk : g.blocks) {
        if (!member[pos]) continue;
        for (uint i = blk.first; i < blk.end; i++) {
            if (opt_node_writes_reg(g, &g.nodes[i], reg)) return true;
        }
    }
    return false;
}

// The step by which back-edge moves of `phi` change it, when every back edge into header `h`
// moves it from ADD_I32(phi, constant) with the same positive constant; else 0. Also returns
// whether a forward edge into `h` moves it and whether all back edges do.
fn uint opt_phi_delta(OptGraph* g, uint phi, uint h, uint nblocks, bool* member, bool* forward) {
    long delta = 0;
    bool seen_forward = false;
    bool seen_back = false;
    for (uint p = 0; p < nblocks; p++) {
        OptBlock* pb = &g.blocks[p];
        for (uint e = 0; e < pb.succ_count; e++) {
            if (pb.succ[e] != h) continue;
            bool found = false;
            bool ok = true;
            for (uint k = 0; k < pb.move_count[e]; k++) {
                OptMove m = g.moves[(sz)(pb.move_first[e] + k)];
                if (m.dst != phi) continue;
                found = true;
                if (member[p]) {
                    seen_back = true;
                    uint up = g.copied(m.src);
                    if (up == NO_NODE || g.nodes[up].op != OptOp.ADD_I32) { ok = false; break; }
                    uint c = NO_NODE;
                    if (g.nodes[up].a == phi) { c = g.nodes[up].b; }
                    else if (g.nodes[up].b == phi) { c = g.nodes[up].a; }
                    if (c == NO_NODE || g.nodes[c].op != OptOp.CONST_I32 || g.nodes[c].imm <= 0) { ok = false; break; }
                    if (delta == 0) { delta = g.nodes[c].imm; }
                    else if (delta != g.nodes[c].imm) { ok = false; break; }
                } else {
                    seen_forward = true;
                }
            }
            if (!ok) return 0;
            if (member[p] && !found) return 0;
        }
    }
    if (forward != null) *forward = seen_forward;
    if (!seen_back || !seen_forward) return 0;
    return (uint)delta;
}

// Mark every back-edge increment of induction phi `iv` (ADD_I32(iv, positive constant), found by
// `opt_phi_delta`) so it skips its own OVERFLOW exit (OptCg.emit_addsub, `n.cc != 0`): the same
// flag as a `|0`-truncated add, since a sum proven never to leave int32 range is identical either
// way.
fn void opt_mark_iv_overflow_safe(OptGraph* g, uint iv, uint h, uint nblocks, bool* member) {
    for (uint p = 0; p < nblocks; p++) {
        if (!member[p]) continue;
        OptBlock* pb = &g.blocks[p];
        for (uint e = 0; e < pb.succ_count; e++) {
            if (pb.succ[e] != h) continue;
            for (uint k = 0; k < pb.move_count[e]; k++) {
                OptMove m = g.moves[(sz)(pb.move_first[e] + k)];
                if (m.dst != iv) continue;
                uint up = g.copied(m.src);
                if (up != NO_NODE && g.nodes[up].op == OptOp.ADD_I32) g.nodes[up].cc = 1;
            }
        }
    }
}

// Whether `phi` in header `h` is loop-invariant: every back edge moves it from itself.
fn bool opt_loop_invariant_phi(OptGraph* g, uint phi, uint h, uint nblocks, bool* member) {
    bool seen_back = false;
    for (uint p = 0; p < nblocks; p++) {
        OptBlock* pb = &g.blocks[p];
        for (uint e = 0; e < pb.succ_count; e++) {
            if (pb.succ[e] != h) continue;
            bool found = false;
            for (uint k = 0; k < pb.move_count[e]; k++) {
                OptMove m = g.moves[(sz)(pb.move_first[e] + k)];
                if (m.dst != phi) continue;
                found = true;
                if (member[p]) {
                    seen_back = true;
                    if (m.src != phi) return false;
                }
            }
            if (member[p] && !found) return false;
        }
    }
    return seen_back;
}

// The constant initial value of phi `phi` at header `h` on its forward edges into the loop;
// false when there is none or the forward edges disagree.
fn bool opt_phi_forward_init(OptGraph* g, uint phi, uint h, uint nblocks, bool* member, long* init) {
    bool seen = false;
    long value = 0;
    for (uint p = 0; p < nblocks; p++) {
        if (member[p]) continue;
        OptBlock* pb = &g.blocks[p];
        for (uint e = 0; e < pb.succ_count; e++) {
            if (pb.succ[e] != h) continue;
            bool found = false;
            for (uint k = 0; k < pb.move_count[e]; k++) {
                OptMove m = g.moves[(sz)(pb.move_first[e] + k)];
                if (m.dst != phi) continue;
                found = true;
                if (g.nodes[m.src].op != OptOp.CONST_I32 || g.nodes[m.src].imm < 0) return false;
                if (seen && g.nodes[m.src].imm != value) return false;
                value = g.nodes[m.src].imm;
                seen = true;
            }
            if (!found) return false;
        }
    }
    if (!seen) return false;
    *init = value;
    return true;
}

// The base node and constant offset of element index node `node`, through additions and
// subtractions of constants (index = base + offset).
fn bool opt_index_base(OptGraph* g, uint node, uint* base, long* offset) {
    uint n = g.copied(node);
    long off = 0;
    for (uint depth = 0; depth < 4; depth++) {
        if (n == NO_NODE) return false;
        OptNode* nd = &g.nodes[n];
        if (nd.op != OptOp.ADD_I32 && nd.op != OptOp.SUB_I32) break;
        uint other = NO_NODE;
        long value = 0;
        if (nd.b != NO_NODE && g.nodes[nd.b].op == OptOp.CONST_I32 && g.nodes[nd.a].op != OptOp.CONST_I32) {
            other = nd.a;
            value = g.nodes[nd.b].imm;
            if (nd.op == OptOp.SUB_I32) value = -value;
        } else if (nd.op == OptOp.ADD_I32 && nd.a != NO_NODE && g.nodes[nd.a].op == OptOp.CONST_I32 && g.nodes[nd.b].op != OptOp.CONST_I32) {
            other = nd.b;
            value = g.nodes[nd.a].imm;
        } else {
            break;
        }
        off += value;
        n = g.copied(other);
    }
    *base = n;
    *offset = off;
    return true;
}

// Whether node `n` has its value at every OSR entry into a block of the loop other than its
// header: a constant, or a value the entry loads from the window (OptCg.emit_osr_entries). Such
// an entry proves the loop's guards itself (OptGraph.osr_guards), from the values it loads.
fn bool opt_osr_has(OptGraph* g, bool* member, uint h, uint n) {
    if (n == NO_NODE || g.nodes[n].is_const()) return true;
    foreach (pos, &blk : g.blocks) {
        if (!member[pos] || pos == h || !blk.osr) continue;
        bool found = false;
        for (uint k = 0; k < blk.osr_count && !found; k++) found = g.dirty[(sz)(blk.osr_first + k)].node == n;
        if (!found) return false;
    }
    return true;
}

// The receiver entry of `reg` in `receivers`, adding one when absent.
fn uint opt_loop_recv(List{OptLoopRecv}* receivers, uint reg) {
    for (uint i = 0; i < receivers.len(); i++) {
        if ((*receivers)[i].reg == reg) return i;
    }
    OptLoopRecv r = { .reg = reg, .elem = 0, .shape = heap::SHAPE_NONE };
    receivers.push(r);
    return (uint)receivers.len() - 1;
}

// Analyze the loop whose header is block `h`. `block_of` maps nodes to blocks.
fn void OptGraph.plan_loop(&self, uint h, uint[] block_of, bool* member, uint[] work) {
    uint nblocks = (uint)self.blocks.len();
    OptBlock* hb = &self.blocks[h];
    if (hb.fidx != 0 || !hb.header) return;
    mem::clear(member, nblocks);
    member[h] = true;
    uint sp = 0;
    bool back = false;
    for (uint u = 0; u < nblocks; u++) {
        OptBlock* ub = &self.blocks[u];
        bool to_h = false;
        for (uint e = 0; e < ub.succ_count; e++) if (ub.succ[e] == h) to_h = true;
        if (!to_h || h > u) continue;
        back = true;
        if (u != h && !member[u]) { member[u] = true; work[sp++] = u; }
    }
    if (!back) return;
    while (sp > 0) {
        uint x = work[--sp];
        for (uint p = 0; p < nblocks; p++) {
            if (member[p]) continue;
            OptBlock* pb = &self.blocks[p];
            for (uint e = 0; e < pb.succ_count; e++) {
                if (pb.succ[e] != x) continue;
                member[p] = true;
                work[sp++] = p;
                break;
            }
        }
    }
    // The loop's code must not run anything that could move or grow an array.
    foreach (pos, &blk : self.blocks) {
        if (!member[pos]) continue;
        for (uint i = blk.first; i < blk.end; i++) {
            OptNode* n = &self.nodes[i];
            if (n.fidx != 0 || !opt_loop_safe_op(n.op)) return;
        }
    }
    // Element accesses whose receiver stays in its window slot through the loop.
    List{OptLoopAccess} acc;
    acc.init(mem);
    defer acc.free();
    List{OptLoopRecv} receivers;
    receivers.init(mem);
    defer receivers.free();
    foreach (pos, &blk : self.blocks) {
        if (!member[pos]) continue;
        for (uint i = blk.first; i < blk.end; i++) {
            OptNode* n = &self.nodes[i];
            if (n.op != OptOp.LOAD_ELEM && n.op != OptOp.STORE_ELEM) continue;
            if (n.c != NO_NODE) continue;
            uint reg = opt_element_receiver(self, n);
            if (reg == NO_NODE) continue;
            if (!opt_elem_feedback_arrays(self, n)) continue;
            if (opt_loop_writes_reg(self, member, reg)) continue;
            OptLoopAccess a = { .node = i, .reg = reg, .block = (uint)pos, .index = n.a };
            acc.push(a);
            uint ri = opt_loop_recv(&receivers, reg);
            char need = n.op == OptOp.STORE_ELEM ? ELEM_ARRAY_STORE : ELEM_ARRAY;
            if (receivers[ri].elem < need) receivers[ri].elem = need;
        }
    }
    // Own-field accesses whose receiver stays in its window slot through the loop.
    List{OptLoopField} fields;
    fields.init(mem);
    defer fields.free();
    foreach (pos, &blk : self.blocks) {
        if (!member[pos]) continue;
        for (uint i = blk.first; i < blk.end; i++) {
            OptNode* n = &self.nodes[i];
            if (n.op != OptOp.LOAD_FIELD && n.op != OptOp.STORE_FIELD) continue;
            if (n.b != NO_NODE || n.cc != 0) continue;
            if (n.poly == 0) continue;
            OptPoly* poly = &self.polys[(sz)(n.poly - 1)];
            if (poly.count != 1 || !opt_field_warm(self, n)) continue;
            uint reg = opt_field_receiver(self, n);
            if (reg == NO_NODE) continue;
            if (opt_loop_writes_reg(self, member, reg)) continue;
            OptLoopField f = { .node = i, .reg = reg, .shape = poly.shape[0], .plain = n.op == OptOp.STORE_FIELD ? !n.plain : n.plain };
            fields.push(f);
            uint ri = opt_loop_recv(&receivers, reg);
            if (receivers[ri].shape == heap::SHAPE_NONE && !receivers[ri].shape_bad) {
                receivers[ri].shape = f.shape;
            } else if (receivers[ri].shape != f.shape) {
                receivers[ri].shape_bad = true;
            }
            if (f.plain) receivers[ri].plain = true;
        }
    }
    foreach (f : fields) {
        uint ri = opt_loop_recv(&receivers, f.reg);
        if (receivers[ri].shape_bad) continue;
        if (receivers[ri].elem != 0 && receivers[ri].plain) { receivers[ri].shape_bad = true; continue; }
        OptNode* n = &self.nodes[f.node];
        n.cc = 1;
        if (n.op == OptOp.STORE_FIELD) n.plain = true;
    }
    if (receivers.len() == 0) return;

    // The loop's branch condition and induction variable, for a bounds proof.
    OptLoopBound bound = { .node = NO_NODE, .reg = NO_NODE };
    uint iv = NO_NODE;
    long iv_init = 0;
    uint iv_delta = 0;
    uint br = NO_NODE;
    for (uint i = hb.first; i < hb.end; i++) {
        if (self.nodes[i].op == OptOp.BRANCH && self.nodes[i].imm == (long)OptRep.INT32.ordinal) br = i;
    }
    if (br != NO_NODE) {
        OptNode* bn = &self.nodes[br];
        int body_edge = -1;
        for (uint e = 0; e < hb.succ_count && e < 2; e++) {
            uint t = hb.succ[e];
            if (t != h && t < nblocks && member[t]) {
                if (body_edge >= 0) { body_edge = -2; } else { body_edge = (int)e; }
            }
        }
        if (body_edge >= 0) {
            char cond = opt_row_cond(bn.cc);
            if (body_edge == 1) cond = opt_negate_cond(cond);
            uint x = NO_NODE;
            uint y = NO_NODE;
            if (cond == LOOP_COND_LT || cond == LOOP_COND_LE) { x = bn.a; y = bn.b; }
            else if (cond == LOOP_COND_GT || cond == LOOP_COND_GE) { x = bn.b; y = bn.a; }
            if (x != NO_NODE && y != NO_NODE) {
                uint phi = self.copied(x);
                uint bnode = self.copied(y);
                bool fwd = false;
                uint delta = 0;
                long init = 0;
                bool ok = phi != NO_NODE && bnode != NO_NODE && phi >= hb.first && phi < hb.end
                    && self.nodes[phi].op == OptOp.PHI && self.nodes[phi].rep == OptRep.INT32;
                if (ok) {
                    delta = opt_phi_delta(self, phi, h, nblocks, member, &fwd);
                    ok = delta != 0 && fwd && opt_phi_forward_init(self, phi, h, nblocks, member, &init);
                }
                if (ok) {
                    uint bbb = block_of[bnode];
                    char cc = cond == LOOP_COND_LE ? 2 : 1;
                    if (self.nodes[bnode].op == OptOp.CONST_I32) {
                        bound = { .ok = true, .node = bnode, .reg = NO_NODE, .cc = cc };
                    } else if (bbb != NO_NODE && bbb == h && self.nodes[bnode].op == OptOp.LOAD_LENGTH && self.nodes[bnode].b == NO_NODE) {
                        uint breg = opt_length_receiver(self, &self.nodes[bnode]);
                        if (breg != NO_NODE && !opt_loop_writes_reg(self, member, breg)) {
                            bound = { .ok = true, .node = NO_NODE, .reg = breg, .cc = cc };
                        }
                    } else if (bbb != NO_NODE && bbb == h && self.nodes[bnode].op == OptOp.PHI && self.nodes[bnode].rep == OptRep.INT32
                        && opt_loop_invariant_phi(self, bnode, h, nblocks, member)) {
                        bound = { .ok = true, .node = bnode, .reg = NO_NODE, .cc = cc };
                    } else if (bbb != NO_NODE && bbb < h && self.nodes[bnode].rep == OptRep.INT32) {
                        bound = { .ok = true, .node = bnode, .reg = NO_NODE, .cc = cc };
                    }
                    if (bound.ok) {
                        iv = phi;
                        iv_init = init;
                        iv_delta = delta;
                        // A constant bound proves the increment itself cannot leave int32 range:
                        // the largest pre-increment value the body still runs on is the bound
                        // (less one for `<`), and `delta` more of that fits in int32 too.
                        if (bound.node != NO_NODE && bound.reg == NO_NODE && self.nodes[bound.node].op == OptOp.CONST_I32) {
                            long limit = self.nodes[bound.node].imm;
                            long max_pre = bound.cc == 2 ? limit : limit - 1;
                            if (max_pre + (long)delta <= (long)int::max) {
                                opt_mark_iv_overflow_safe(self, phi, h, nblocks, member);
                            }
                        }
                    }
                }
            }
        }
    }

    // Element accesses in the loop body whose index is an induction variable that advances the
    // same amount as the loop's own, so the bound bounds the index too.
    List{OptLoopBoundPair} pairs;
    pairs.init(mem);
    defer pairs.free();
    foreach (a : acc) {
        OptNode* n = &self.nodes[a.node];
        n.cc |= ELEM_KNOWN;
        if (!bound.ok || a.block == h || !member[a.block]) continue;
        uint base = NO_NODE;
        long coff = 0;
        if (!opt_index_base(self, a.index, &base, &coff)) continue;
        uint iphi = NO_NODE;
        if (base == iv) {
            iphi = iv;
        } else if (base != NO_NODE && base >= hb.first && base < hb.end && self.nodes[base].op == OptOp.PHI && self.nodes[base].rep == OptRep.INT32) {
            bool fwd = false;
            uint d = opt_phi_delta(self, base, h, nblocks, member, &fwd);
            if (d != 0 && d == iv_delta && fwd) iphi = base;
        }
        if (iphi == NO_NODE) continue;
        if (!opt_osr_has(self, member, h, iphi) || !opt_osr_has(self, member, h, iv) || !opt_osr_has(self, member, h, bound.node)) continue;
        // An index that starts below zero reads before the array: the access keeps its own test.
        if (iphi == iv && iv_init + coff < 0) continue;
        n.cc |= ELEM_IN_BOUNDS;
        long offset = iv_init + (bound.cc == 1 ? 1 : 0) - coff;
        bool dup = false;
        foreach (p : pairs) if (p.reg == a.reg && p.index_phi == iphi && p.offset == offset && p.low == coff) dup = true;
        if (!dup) pairs.push({ .reg = a.reg, .index_phi = iphi, .offset = offset, .low = coff });
    }
    uint first = (uint)self.loop_guards.len();
    foreach (r : receivers) {
        uint shape = r.shape_bad ? heap::SHAPE_NONE : r.shape;
        if (r.elem == 0 && shape == heap::SHAPE_NONE) continue;
        OptLoopGuard lg = { .reg = r.reg, .elem = r.elem, .bounds = false, .shape = shape, .plain = r.plain && shape != heap::SHAPE_NONE };
        self.loop_guards.push(lg);
    }
    // The receiver guards above prove each array; these add its bounds.
    foreach (p : pairs) {
        OptLoopGuard lg = { .reg = p.reg, .bounds = true, .bound_reg = bound.reg, .bound_node = bound.node,
            .index_phi = p.index_phi, .bound_offset = p.offset, .low = p.low, .iv = iv,
            .bound_le = bound.cc == 2, .shape = heap::SHAPE_NONE };
        self.loop_guards.push(lg);
    }
    hb.guard_first = first;
    hb.guard_count = (uint)self.loop_guards.len() - first;
    if (hb.guard_count == 0) return;
    // An OSR entry into the loop past its header proves the guards there too.
    foreach (pos, &blk : self.blocks) {
        if (member[pos] && pos != h && blk.osr) self.osr_guards.push({ .block = (uint)pos, .header = h });
    }
}

// Plan the guards of every loop in the graph.
fn void OptGraph.plan_loops(&self) {
    uint nblocks = (uint)self.blocks.len();
    uint count = (uint)self.nodes.len();
    if (nblocks == 0 || count == 0) return;
    uint[] block_of = mem::new_array(uint, count);
    bool[] member = mem::new_array(bool, nblocks);
    uint[] work = mem::new_array(uint, nblocks);
    defer { mem::free(block_of); mem::free(member); mem::free(work); }
    for (uint i = 0; i < count; i++) block_of[i] = NO_NODE;
    foreach (pos, &blk : self.blocks) {
        for (uint i = blk.first; i < blk.end; i++) block_of[i] = (uint)pos;
    }
    for (uint h = 0; h < nblocks; h++) {
        if (self.blocks[h].header) self.plan_loop(h, block_of, member, work);
    }
}
