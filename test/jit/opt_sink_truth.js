// A truth test of an inlined constructor result must not force allocation.
function Point(x) { this.x = x; }
function test(n) {
    var sum = 0;
    for (var i = 0; i < n; ++i) {
        var p = new Point(i);
        var q = p;
        if (!q) throw "falsy object";
        if (p) sum += q.x;
    }
    return sum;
}
print(test(20000));

function negate(n) {
    var count = 0;
    for (var i = 0; i < n; ++i) {
        var p = new Point(i);
        var b = !p;
        if (b) ++count;
    }
    return count;
}
print(negate(20000));
