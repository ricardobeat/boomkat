// A field write, and a `this` read and write, compiled for one receiver shape exit when a second
// own shape with the same property arrives: the rebuild joins the entry's own shapes (set_poly)
// instead of banning the site, as a polymorphic read already does (opt_site_ban.js). Every phase
// keeps its result either way; this checks the value, --opt-log checks the policy.
function writeX(o, v) { o.x = v; return o.x; }
// Kind k is an object with k leading properties before x: a shape of its own, all sharing a
// writable own "x".
function mk(kind, i) {
    var o = {};
    for (var k = 0; k < kind; k++) o["p" + k] = k;
    o.x = i;
    return o;
}
var total = 0;
for (var phase = 0; phase < 6; phase++) {
    for (var i = 0; i < 3000; i++) total += writeX(mk(phase < 1 ? 0 : i % (phase + 1), i), i * 2);
}
print(total);

// `this` reads and writes through a fused GETTHISC/PUTTHISC, across constructors that add the
// property at different points, so some instances meet it while others still lack it.
function A() { this.v = 1; }
A.prototype.bump = function () { this.v = this.v + 1; return this.v; };
function B() { this.u = 0; this.v = 2; }
B.prototype.bump = A.prototype.bump;
function C() { this.u = 0; this.w = 0; this.v = 3; }
C.prototype.bump = A.prototype.bump;
var t2 = 0;
for (var i = 0; i < 6000; i++) t2 += (new A()).bump();
for (var i = 0; i < 6000; i++) {
    var o = (i % 3 === 0) ? new A() : (i % 3 === 1) ? new B() : new C();
    t2 += o.bump();
}
print(t2);
