// Loop-entry receiver and bounds guards in the optimizing tier: loops over arrays whose indices
// and receivers are proven at the header's entry, with sparse arrays, growing stores, non-array
// receivers, strings, derived induction variables and receivers rebound or reshaped inside loops.
var out = [];

function copy(a, b, n) {
  for (var i = 0; i < n; i++) a[i] = b[i];
  return a.length;
}
var src = [1, 2, 3, 4];
for (var q = 0; q < 3000; q++) copy([0, 0, 0, 0], src, 4);
var a = [0, 0, 0, 0];
out.push(copy(a, src, 4), a.join());
out.push(copy([0], src, 4));
var sparse = [0, 0];
sparse.length = 4;
out.push(copy(sparse, src, 4), sparse.join());

function inc(x, w, start) {
  var cur = start;
  for (var i = 1; i <= w; i++) { x[cur] = x[cur] + 1; cur++; }
  return cur;
}
var b = [0, 0, 0, 0];
for (var q = 0; q < 3000; q++) inc(b, 2, 1);
out.push(b.join());
var c = [0, 0, 0, 0, 0];
out.push(inc(c, 2, 3), c.join());

function advance(x, pos, w) {
  for (var i = 1; i <= w; i++) x[++pos] = i * 10;
  return pos;
}
var d = [0, 0, 0, 0, 0];
for (var q = 0; q < 3000; q++) advance(d, 0, 2);
out.push(d.join());
var e = [0, 0, 0, 0, 0];
out.push(advance(e, 0, 3), e.join());

function sumstr(s) {
  var t = 0;
  for (var i = 0; i < s.length; i++) t += s.charCodeAt(i);
  return t;
}
for (var q = 0; q < 3000; q++) sumstr("abcde");
out.push(sumstr("abcde"));

function obj(a, b, n) {
  for (var i = 0; i < n; i++) {
    a[i] = i;
    if (i === 1) a = b;
  }
  return a.join();
}
var x = [0, 0, 0, 0], y = [9, 9, 9, 9];
for (var q = 0; q < 3000; q++) obj(x, y, 4);
out.push(obj(x, y, 4), x.join());

function growLoop(a, n) {
  for (var i = 0; i < n; i++) {
    a[i] = i;
    if (i === 1) a.push(9);
  }
  return a.join();
}
for (var q = 0; q < 3000; q++) growLoop([0, 0], 4);
out.push(growLoop([0, 0], 4));

function acc(o, n) {
  var s = 0;
  for (var i = 0; i < n; i++) { s += o.x; o.x = o.x + 1; }
  return s;
}
for (var q = 0; q < 3000; q++) { var o = { x: 0 }; acc(o, 3); }
var o = { x: 0 };
out.push(acc(o, 3), o.x);

function C(x) { this.x = x; }
C.prototype.acc = function (n) {
  var s = 0;
  for (var i = 0; i < n; i++) { s += this.x; this.x = this.x + 1; }
  return s;
};
for (var q = 0; q < 3000; q++) new C(0).acc(3);
var tc = new C(0);
out.push(tc.acc(3), tc.x);

function reshape(o, n) {
  var s = 0;
  for (var i = 0; i < n; i++) {
    if (i === 1) { delete o.x; o.x = 5; }
    s += o.x;
  }
  return s;
}
for (var q = 0; q < 3000; q++) reshape({ x: 2 }, 3);
out.push(reshape({ x: 2 }, 3));

// Accesses of one loop with different offsets: each array's bounds hold for its own index.
function offsets(a, b, n) {
  var s = 0;
  for (var i = 0; i < n; i++) { s = a[i]; s = b[i + 1000]; }
  return s;
}
var big = [];
for (var k = 0; k < 1100; k++) big.push(k);
for (var q = 0; q < 3000; q++) offsets([0, 0, 0, 0], big, 4);
out.push(offsets([0, 0, 0, 0], big, 4), offsets([0, 0, 0, 0], [1, 2, 3, 4], 4));

// An index below the induction variable starts negative.
function below(a, n) {
  var s = 0;
  for (var i = 0; i < n; i++) s = a[i - 1];
  return s;
}
var named = [1, 2, 3, 4];
named.foo = 7;
for (var q = 0; q < 3000; q++) below([1, 2, 3, 4], 4);
out.push(below([1, 2, 3, 4], 4), below(named, 1));

// Typed arrays and a loop that does not run keep the optimized code.
function sum(t, n) {
  var s = 0;
  for (var i = 0; i < n; i++) s += t[i];
  return s;
}
var f64 = new Float64Array([1, 2, 3, 4]);
for (var q = 0; q < 3000; q++) { sum(f64, 4); sum([1, 2], 0); }
out.push(sum(f64, 4), sum([1, 2], 0));

// A receiver the entry guard rejects: the baseline loop that continues may come back through an
// OSR entry into the body, past the header, which must prove the guards as well.
function pread(o, n) {
  var s = 0;
  for (var i = 0; i < n; i++) s += o.a + o.a;
  return s;
}
for (var q = 0; q < 3000; q++) pread({ a: 1 }, 4);
out.push(pread(new Proxy({ a: 2 }, {}), 20000), pread({ b: 0, a: 3 }, 20000));
function copyLong(a, b, n) {
  for (var i = 0; i < n; i++) a[i] = b[i];
  return a[n - 1];
}
var la = new Array(20000).fill(0), lb = new Array(20000).fill(5);
for (var q = 0; q < 3000; q++) copyLong([0, 0], [1, 2], 2);
out.push(copyLong(la, lb, 20000), copyLong([0], lb, 20000));

// An induction increment bounded by a constant compare cannot leave int32 range and skips its own
// overflow check; a bound close enough to INT32_MAX that the increment itself could still overflow
// keeps it, so the value correctly widens to a double past the boundary.
function countToConst() {
  var i = 0;
  for (; i < 1000; i++) {}
  return i;
}
for (var q = 0; q < 3000; q++) countToConst();
out.push(countToConst());

function overflowAtBound() {
  var i = 2147483644;
  for (; i < 2147483647; i += 2) {}
  return i;
}
for (var q = 0; q < 3000; q++) overflowAtBound();
out.push(overflowAtBound());

print(out.join(" "));
