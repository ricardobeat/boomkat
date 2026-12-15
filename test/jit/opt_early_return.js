// The try blocks prevent whole-body inlining. A guarded direct call can
// still return its tested argument or a constant before setting up a frame.
var effects = 0;
function choose(x) {
    if (x < 0) return x;
    try { effects++; return x + 1; } catch (e) { return 0; }
}
function limit(unused, x) {
    if (x >= -2) return -7;
    try { effects++; return x; } catch (e) { return 0; }
}
function run(n, offset) {
    var sum = 0;
    for (var i = 0; i < n; i++) {
        sum = (sum + choose(i - offset)) | 0;
        sum = (sum + limit(i, i - 4)) | 0;
    }
    return sum;
}
print(run(6000, 6000), effects);
print(run(20, 10), effects);
choose = function (x) { effects++; return 42; };
print(run(20, 10), effects);

// Exercise the second argument at its own direct call site.
function constants(n) {
    var sum = 0;
    for (var i = 0; i < n; i++) sum = (sum + limit(i, i - 4)) | 0;
    return sum;
}
print(constants(6000), effects);
