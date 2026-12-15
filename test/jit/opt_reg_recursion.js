// A function calling itself in register mode (OptBuild.self_reg_calls): deep recursion past the
// register depth bound, which declines to framed calls, and exits deep inside the recursion.
function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
function depth(n) { return n == 0 ? 0 : 1 + depth(n - 1); }
function sum(n, k) { return n == 0 ? k : sum(n - 1, k + n); }
var t = 0;
for (var i = 0; i < 30; i++) t += fib(18);
print(t, fib(20));
for (var i = 0; i < 50; i++) t += depth(1000);
print(t, depth(3000));
for (var i = 0; i < 50; i++) t = sum(400, 0);
print(t, sum(300, 0.5), sum(500, 1e9 * 3));

// A register return feeds an immediate integer check. A fractional leaf
// forces a boxed return and an exit in its caller, then integers resume.
function triangular(n, seed) {
    if (n <= 0) return seed;
    return triangular(n - 1, seed) + n;
}
var total = 0;
for (var j = 0; j < 4000; j++) total += triangular(16, 0);
print(total, triangular(16, 0.5), triangular(16, -200), triangular(16, 2147483640));

// Negative first arguments must sign-extend on recursive entry. Fractional
// arguments and deep calls still use the ordinary frame checks.
function climb(n) { return n >= 0 ? n : 1 + climb(n + 1); }
var steps = 0;
for (var j = 0; j < 4000; j++) steps += climb(-32);
print(steps, climb(-1000), climb(-12.5));

// An overflow after a deferred return must restore the result without
// replaying any calls. A later boxed return resumes at the same addition.
var visits = 0;
function countUp(n, x) {
    visits++;
    if (n === 0) return x;
    return countUp(n - 1, x) + 1;
}
var t2 = 0;
for (var j = 0; j < 6000; j++) t2 += countUp(12, 1);
print(t2, visits, countUp(12, 2147483640), visits, countUp(12, 0.5), visits, countUp(12, "a"), visits);

// An immediate constant return may avoid a frame. A write on the same
// branch must still execute for every leaf, including after optimization.
function constantLeaf(n) {
    if (n <= 3) return -7;
    return constantLeaf(n - 1) + constantLeaf(n - 2);
}
var leaves = 0;
function effectLeaf(n) {
    if (n < 2) { leaves++; return n; }
    return effectLeaf(n - 1) + effectLeaf(n - 2);
}
for (var j = 0; j < 30; j++) { constantLeaf(18); effectLeaf(13); }
print(constantLeaf(20), effectLeaf(14), leaves);
