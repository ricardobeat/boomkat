// A store compiled for a shape before an object of that shape was watched (OptBuild.const_field,
// fresh_field, watched_method) must still reach the watch: the first watch moves the holder to a
// shape of its own, which the store's cache and optimized guard no longer match. Old objects take
// the store's plain path, which no barrier diverts.
var NS = { a: { v: 1 }, n: 0 };
var other = { a: { v: 1 }, n: 0 };
var two = { v: 2 };
function churn() { var keep; for (var i = 0; i < 300000; i++) keep = [i, { i: i }]; return keep; }
churn(); churn();
function st(o, x) { o.a = x; }
function loop(o, q, n) { for (var i = 0; i < n; i++) st(o, q); }
loop(other, two, 20000);
function rd() { return NS.a.v; }
function warm() { var s = 0; for (var i = 0; i < 20000; i++) s += rd(); return s; }
print(warm());
loop(NS, two, 1);
print(rd(), warm());

// The same through a prototype's method, which a fresh object's read folds.
function C() { this.k = 1; }
C.prototype.m = function () { return 1; };
function D() { this.k = 1; }
D.prototype.m = function () { return 1; };
var three = function () { return 3; };
churn();
function setm(p, f) { p.m = f; }
function loop2(p, f, n) { for (var i = 0; i < n; i++) setm(p, f); }
loop2(D.prototype, D.prototype.m, 20000);
function make() { return new C().m(); }
function warm2() { var s = 0; for (var i = 0; i < 20000; i++) s += make(); return s; }
print(warm2());
loop2(C.prototype, three, 1);
print(make(), warm2());

// A number over the watched object, through the same compiled store.
var NS3 = { a: { v: 1 }, n: 0 };
var other3 = { a: { v: 1 }, n: 0 };
churn();
function st3(o, x) { o.a = x; }
function loop3(o, q, n) { for (var i = 0; i < n; i++) st3(o, q); }
loop3(other3, two, 20000);
function rd3() { return NS3.a.v; }
function warm3() { var s = 0; for (var i = 0; i < 20000; i++) s += rd3(); return s; }
print(warm3());
loop3(NS3, 7, 1);
print(rd3(), warm3());

// A store, then a read of the same binding, in one body.
var NS4 = { a: { v: 1 } };
var one = NS4.a;
function both(x) { NS4.a = x; return NS4.a.v; }
function warm4(x) { var s = 0; for (var i = 0; i < 20000; i++) s += both(x); return s; }
print(warm4(one), warm4(two), warm4(one));

// A counter kept beside constants: its store ends the watches on the holder, whose reads stay right.
var K = { obj: { v: 5 }, count: 0 };
function useK() { K.count++; return K.obj.v; }
function warm5() { var s = 0; for (var i = 0; i < 20000; i++) s += useK(); return s; }
print(warm5(), K.count);
K.obj = { v: 6 };
print(warm5(), K.count, useK());
