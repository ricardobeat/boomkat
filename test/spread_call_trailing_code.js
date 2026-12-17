// Arguments after a spread are evaluated while the spread's elements are staged
// in the call frame. A call, getter or coercion there must not clobber them.
function check(got, want, label) {
  if (JSON.stringify(got) !== JSON.stringify(want)) {
    throw new Error(label + ": got " + JSON.stringify(got) + ", want " + JSON.stringify(want));
  }
}
function f(...a) { return a; }
function node2(t, p) { return 1; }
function q(a, b, c) { return node2("box", a); }
function deep(n) { return n ? deep(n - 1) : n; }
var big = Array.from({ length: 100 }, (_, i) => i);
var o = { get x() { deep(40); return "g"; } };

check(f(1, ...[1], q(1, 2, 3)), [1, 1, 1], "nested call");
check(f(...big, o.x).slice(-2), [99, "g"], "getter");
check(f(0, ...big, { valueOf() { deep(30); return 5; } } * 1).slice(-2), [99, 5], "coercion");
check(f(...[1], ...[deep(20), 2], `${q(1, 2, 3)}`), [1, 0, 2, "1"], "second spread and template");
check(f(...[1, 2], 3, "s", null, this === undefined), [1, 2, 3, "s", null, false], "literals");

var order = [];
function log(v) { order.push(v); return v; }
check(f(log("a"), ...[log("b")], log("c")), ["a", "b", "c"], "values in order");
check(order, ["a", "b", "c"], "evaluation order");

class C { constructor(...a) { this.a = a; } }
check(new C(1, ...[2], q(1, 2, 3)).a, [1, 2, 1], "new");
class D extends C { constructor() { super(...[3], q(1, 2, 3)); } }
check(new D().a, [3, 1], "super");
check({ m(...a) { return [this.t, ...a]; }, t: "t" }.m(...[1], q(1, 2, 3)), ["t", 1, 1], "method this");
