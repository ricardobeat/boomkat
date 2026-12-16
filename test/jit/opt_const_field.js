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
