// Reject the exact allocation that would install a class's lexical binding.
module compiler_scope_failures;

import boomkat::ast;
import boomkat::compiler;
import boomkat::heap;
import boomkat::lexer;
import std::io;
import std::core::string;

alias Reallocator = fn void*(void*, void*, usz);
Reallocator saved_realloc;
void* rejected_buffer;
uint failures;

fn void* fail_scope_growth(void* user, void* old, usz size) {
    if (old == rejected_buffer) { failures++; return null; }
    return saved_realloc(user, old, size);
}

fn void test_failure(bool expression, bool shadow, bool scope_index) {
    Heap* hp = heap::create(null, null, null, null, null)!!;
    defer hp.destroy();
    char[] source = expression ? "(class Target {})" : "class Target {}";
    ast::AstIndex* idx = ast::index_begin(source, hp, {});
    defer ast::index_end(idx);
    assert(idx.use);
    uint node;
    for (uint i = 1; i < idx.tree.node_count(); i++) {
        if (idx.tree.tags.data[i] == (expression ? ast::NodeTag.CLASS_EXPR : ast::NodeTag.CLASS_DECL)) node = i;
    }
    assert(node != 0);
    Lexer lex = lexer::lexer_init(source, hp);
    defer lex.free_arena();
    CompilerContext ctx;
    ctx.init(&lex, hp);
    defer ctx.cleanup();

    // Warm the scope index, optionally with a binding a failed declaration
    // must not mistake for the class's own name.
    char[] outer_name = shadow ? "Target" : "outer";
    ushort outer = ctx.declare_var(outer_name, compiler::ScopeKind.LET);
    ctx.emit_var_store(outer, ctx.add_string_constant(outer_name), true, false);
    uint outer_id = ctx.scope_entry(outer_name).binding_id;
    if (scope_index) {
        @pool() {
            uint capacity = ctx.name_top_cap;
            for (uint i = 0; i < capacity; i++) ctx.add_string_constant(string::tformat("padding%d", i));
        };
        rejected_buffer = ctx.name_top;
    } else {
        while (ctx.scope_depth < ctx.scope_cap) ctx.push_scope_marker();
        rejected_buffer = ctx.scope_stack;
    }
    saved_realloc = hp.realloc_func;
    hp.realloc_func = &fail_scope_growth;
    uint before = failures;
    bool failed;
    if (catch err = ctx.gen_class(node)) {
        assert(err == compiler::COMPILE_ERROR);
        failed = true;
    }
    hp.realloc_func = saved_realloc;
    assert(failed && failures > before);
    assert(lex.err_msg[0] != 0);
    char[] expected = scope_index ? "out of memory growing the scope index" : "out of memory growing the scope stack";
    assert(lex.err_msg[:expected.len] == expected);
    ScopeEntry* outer_entry = ctx.scope_entry(outer_name);
    assert(outer_entry != null && outer_entry.binding_id == outer_id && !outer_entry.is_tdz);

    // A failed compile must leave the heap usable by a subsequent compile.
    Lexer retry = lexer::lexer_init("class Healthy {}", hp);
    defer retry.free_arena();
    compiler::compile(&retry, hp)!!;
}

fn void main() {
    test_failure(false, false, false);
    test_failure(true, false, false);
    test_failure(false, true, false);
    test_failure(true, true, false);
    test_failure(false, false, true);
    test_failure(true, false, true);
    io::printn("compiler scope allocation failures: PASS (6 cases)");
}
