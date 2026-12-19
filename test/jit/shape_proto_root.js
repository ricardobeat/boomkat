// A nonzero shape names its object's prototype and class: objects that add the same keys in the
// same order on different prototypes take different shapes, a prototype change moves an object
// with properties to a shape of the new prototype, and optimized reads that check only the shape
// still find each object's own inherited methods. Every phase prints; jit_check compares the
// output with the interpreter's.
var bad = [];
function check(name, ok) { if (!ok) bad.push(name); }

// The same keys in the same order on two prototypes, read through each in one hot loop.
var PA = { who: function () { return "a" + this.x; } };
var PB = { who: function () { return "b" + this.x; } };
function make(p, x) { var o = Object.create(p); o.x = x; o.y = 0; return o; }
function who(o) { return o.who(); }
var objs = [make(PA, 1), make(PB, 2), make(PA, 3), make(PB, 4)];
var seen = "";
for (var i = 0; i < 40000; i++) {
  var s = who(objs[i & 3]);
  if (i < 4) seen += s + ",";
  if (s !== (((i & 1) === 0 ? "a" : "b") + objs[i & 3].x)) { check("same keys " + i, false); break; }
}
print("same keys: " + seen);

// Constructors with the same body on different prototypes.
function F(x) { this.x = x; this.link = null; }
function G(x) { this.x = x; this.link = null; }
F.prototype.inc = function () { return this.x + 1; };
G.prototype.inc = function () { return this.x + 100; };
function inc(o) { return o.inc(); }
var fsum = 0;
for (var i = 0; i < 30000; i++) fsum += inc((i & 1) ? new F(i) : new G(i));
print("constructors: " + fsum);

// Object.setPrototypeOf on an object with properties in the middle of a hot loop.
var A = { m: function () { return 1; } };
var B = { m: function () { return 2; } };
var moved = { p: 1, q: 2 };
Object.setPrototypeOf(moved, A);
var msum = 0;
for (var i = 0; i < 30000; i++) {
  if (i === 15000) Object.setPrototypeOf(moved, B);
  msum += moved.m() + moved.p;
}
check("setPrototypeOf sum", msum === 15000 * 2 + 15000 * 3);
check("setPrototypeOf keys", Object.keys(moved).join() === "p,q" && moved.q === 2);
print("setPrototypeOf: " + msum);

// Reflect.setPrototypeOf and __proto__ assignment on objects that share a shape.
var r1 = { k: 1 }, r2 = { k: 2 };
Reflect.setPrototypeOf(r1, B);
r2.__proto__ = A;
var rsum = 0;
function rm(o) { return o.m() * 10 + o.k; }
for (var i = 0; i < 20000; i++) rsum += rm((i & 1) ? r1 : r2);
print("reflect/__proto__: " + rsum);

// Object.create(p) plus properties, a literal with __proto__, and class instances.
var lit = { __proto__: A, x: 1 };
var created = Object.create(B, { x: { value: 2, enumerable: true, writable: true, configurable: true } });
class Base { constructor(v) { this.v = v; } get tag() { return "base"; } }
class Sub extends Base { constructor(v) { super(v); this.w = v * 2; } get tag() { return "sub"; } }
class Other { constructor(v) { this.v = v; } get tag() { return "other"; } }
function tagOf(o) { return o.tag + o.v; }
var tags = "";
for (var i = 0; i < 30000; i++) {
  var o = i % 3 === 0 ? new Base(i) : i % 3 === 1 ? new Sub(i) : new Other(i);
  var t = tagOf(o);
  if (i < 3) tags += t + ",";
  if (t !== (i % 3 === 0 ? "base" : i % 3 === 1 ? "sub" : "other") + i) { check("classes " + i, false); break; }
}
print("literal/create: " + lit.m() + lit.x + " " + created.m() + created.x);
print("classes: " + tags);

// Arrays and plain objects that get the same named keys.
var arr = [1, 2, 3]; arr.name = "arr"; arr.size = 3;
var plain = {}; plain.name = "plain"; plain.size = 3;
function nameOf(o) { return o.name + o.size + (o.length === undefined ? "" : "#" + o.length); }
var names = "";
for (var i = 0; i < 20000; i++) {
  var n = nameOf((i & 1) ? arr : plain);
  if (i < 2) names += n + ",";
}
print("array/plain: " + names + Array.isArray(arr) + arr.map(function (x) { return x * 2; }).join());

// A proxy whose target has the same shape as a plain object.
var target = { name: "t", size: 1 };
var proxy = new Proxy(target, { get: function (t, k) { return k === "name" ? "proxied" : t[k]; } });
var twin = { name: "twin", size: 1 };
var pn = "";
for (var i = 0; i < 20000; i++) {
  var v = nameOf((i & 1) ? proxy : twin);
  if (i < 2) pn += v + ",";
}
print("proxy: " + pn);

// Prototype changes on empty objects and on a prototype other objects inherit through.
var e1 = {};
Object.setPrototypeOf(e1, A);
e1.z = 5;
var mid = { m: function () { return 7; } };
var leaf = Object.create(mid);
leaf.a = 1;
var lsum = 0;
for (var i = 0; i < 20000; i++) {
  if (i === 10000) Object.setPrototypeOf(mid, B);
  lsum += leaf.m();
}
print("empty/chain: " + e1.m() + e1.z + " " + lsum);

// One shape's objects first share a prototype, then another arrives: hot reads that took the
// shared prototype for granted must see the second.
var Q1 = { m: function () { return 1; } };
var Q2 = { m: function () { return 2; } };
function mk(proto) { var o = Object.create(proto); o.x = 1; o.y = 2; return o; }
function qsum(objs) { var t = 0; for (var k = 0; k < objs.length; k++) t += objs[k].m() + objs[k].x; return t; }
var q1s = [];
for (var i = 0; i < 64; i++) q1s.push(mk(Q1));
var qs = 0;
for (var i = 0; i < 2000; i++) qs += qsum(q1s);
var mixed = q1s.slice(0, 32);
for (var i = 0; i < 32; i++) mixed.push(mk(Q2));
for (var i = 0; i < 2000; i++) qs += qsum(mixed);
check("hint flip", qs === 2000 * 64 * 2 + 2000 * (32 * 2 + 32 * 3));
// The same on a prototype change of one object already on the shape.
var r1 = mk(Q1);
var rs1 = 0;
for (var i = 0; i < 20000; i++) {
  if (i === 10000) Object.setPrototypeOf(r1, Q2);
  rs1 += r1.m();
}
check("hint setproto", rs1 === 10000 + 20000);

// One constructor shared by subclasses: its stores see objects of every subclass prototype.
function QBase(k) { this.kind = k; this.a = 1; }
var qsubs = [];
for (var i = 0; i < 8; i++) {
  (function (n) {
    function Sub(k) { QBase.call(this, k); this.c = n; }
    Sub.prototype = Object.create(QBase.prototype);
    Sub.prototype.who = function () { return n; };
    qsubs.push(Sub);
  })(i);
}
var qb = 0;
for (var i = 0; i < 40000; i++) { var o = new qsubs[i % 8](i); qb += o.who() - o.c + o.a; }
check("shared base", qb === 40000);

// A second realm's objects with the same keys as this realm's.
if (typeof $262 !== "undefined" && typeof $262.createRealm === "function") {
  var other = $262.createRealm().global;
  var foreign = other.eval("({ x: 1, y: 2 })");
  var local = { x: 1, y: 2 };
  check("realm proto", Object.getPrototypeOf(foreign) !== Object.getPrototypeOf(local));
  var rs = 0;
  for (var i = 0; i < 20000; i++) rs += ((i & 1) ? foreign : local).hasOwnProperty("x") ? 1 : 0;
  check("realm reads", rs === 20000);
}

print(bad.length === 0 ? "shape_proto_root ok" : "shape_proto_root FAIL " + bad.join(","));
