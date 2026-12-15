function update(a, i) {
    a[i] += 2;
    return a[i]++;
}
var a = [0, 1], t = new Int32Array(2);
for (var i = 0; i < 2000; i++) {
    update(a, i & 1);
    update(t, i & 1);
}
// Each compound access must coerce its key just once, including on exit.
var calls = 0;
var key = { toString: function () { calls++; return "1"; } };
var old = update(a, key);
print(old === 3003 && calls === 2 && a[1] === 3004 && t[1] === 3000
    ? "opt_compound_index ok" : "opt_compound_index FAIL");
