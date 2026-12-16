// Own properties of constant objects read as constants (OptBuild.const_field): a namespace path
// `NS.A.make` folds under a watch on each slot, which every later change must undo.
var NS = { A: { make: function (x) { return x + 1; }, scale: 3 } };
function call(x) { return NS.A.make(x); }
function scaled(x) { return x * NS.A.scale; }
function hot(f) { var s = 0; for (var i = 0; i < 3000; i++) s += f(i); return s; }

print(hot(call), hot(scaled));
NS.A.make = function (x) { return x * 2; };
print(call(5), hot(call));
NS.A.scale = 4;
print(scaled(5), hot(scaled));
NS.A = { make: function (x) { return -x; }, scale: 5 };
print(call(5), scaled(5), hot(call), hot(scaled));
Object.defineProperty(NS.A, "make", { get: function () { return function (x) { return x - 1; }; } });
print(call(5), hot(call));
delete NS.A.make;
NS.A.extra = 1;
NS.A.make = function (x) { return x + 100; };
print(call(5), hot(call));

// A constructor reached through a namespace, whose prototype then changes.
var Lib = { P: function (x) { this.x = x; } };
Lib.P.prototype.get = function () { return this.x; };
function build(x) { return new Lib.P(x).get(); }
print(hot(build));
Lib.P.prototype.get = function () { return this.x * 10; };
print(build(2), hot(build));
Lib.P.prototype = { get: function () { return -this.x; } };
print(build(2), hot(build));
Lib.P = function (x) { this.x = x + 1; };
Lib.P.prototype.get = function () { return this.x; };
print(build(2), hot(build));

// Class.create: a constructor shared by every class reads `this.initialize` from the prototype of
// the object it builds (OptBuild.fresh_field), which the class's watched `prototype` names.
var Class = { create: function () { return function () { this.initialize.apply(this, arguments); }; } };
var G = { V: Class.create(), W: Class.create() };
G.V.prototype = { initialize: function (x) { this.x = x; }, get: function () { return this.x; } };
G.W.prototype = { initialize: function (x) { this.x = -x; }, get: function () { return this.x; } };
function makeV(x) { return new G.V(x).get(); }
function makeW(x) { return new G.W(x).get(); }
print(hot(makeV), hot(makeW));
G.V.prototype.initialize = function (x) { this.x = x * 3; };
print(makeV(2), hot(makeV));
G.V.prototype = { initialize: function (x) { this.x = x + 7; }, get: function () { return this.x; } };
print(makeV(2), hot(makeV));
var Own = function () { this.initialize = function (x) { this.x = x - 7; }; this.initialize.apply(this, arguments); };
Own.prototype = { initialize: function (x) { this.x = x; }, get: function () { return this.x; } };
var NS2 = { Own: Own };
function makeOwn(x) { return new NS2.Own(x).get(); }
print(hot(makeOwn));
var Swap = function () { Object.setPrototypeOf(this, G.W.prototype); this.initialize.apply(this, arguments); };
Swap.prototype = G.V.prototype;
var NS3 = { Swap: Swap };
function makeSwap(x) { return new NS3.Swap(x).get(); }
print(hot(makeSwap));
delete G.W.prototype.initialize;
G.W.prototype.initialize = function (x) { this.x = 1; };
print(makeW(9), makeSwap(9), hot(makeW), hot(makeSwap));

// A number is guarded, not watched: a changed enumeration value fails the guard, and a counter
// that changes at every call stops being folded at its site.
var Dir = { NONE: 0, FORWARD: 1, BACKWARD: 2.5 };
function dirSum(i) { return (i & 1 ? Dir.FORWARD : Dir.NONE) + Dir.BACKWARD; }
print(hot(dirSum));
Dir.FORWARD = 7;
print(dirSum(1), hot(dirSum));
Dir.BACKWARD = "x";
print(dirSum(1), dirSum(2));
var Ctr = { n: 0 };
function tick(i) { Ctr.n++; return Ctr.n + i; }
print(hot(tick), hot(tick), Ctr.n);
