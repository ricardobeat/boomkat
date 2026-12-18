// Stores through variable caches filled before the binding they store to is watched.
var G = { v: 1 };
var H = { v: 10 };
var N = 0;
// A global stored by PUTGLOBAL and by sloppy eval's PUTVAR, both warmed before any watch.
function put(x) { G = x; }
var putEval = eval("(function (x) { G = x; })");
function bump() { N++; }
for (var i = 0; i < 5000; i++) { put(G); putEval(G); bump(); }
// Optimized readers fold G and watch it.
function rd() { return G.v; }
function warm() { var s = 0; for (var i = 0; i < 20000; i++) s += rd(); return s; }
print(warm());
// Each store must fire the watch: rd() sees the new object at once.
put(H); print(warm());
putEval(G); print(warm());
put({ v: 3 }); print(rd(), warm());
for (var i = 0; i < 300; i++) bump();
print(N);
