// Numeric globals no store cache writes fold as watched constants (OptBuild.binding_entry with
// `numbers`); any change after compilation must fire the watch, and a global a cached store
// writes is guarded instead.
var K = 3;
let L = 5;
var count = 0;
function hot(f) { var s = 0; for (var i = 0; i < 3000; i++) s += f(i); return s; }
function useK(i) { return i * K + L; }
function tick(i) { count++; return count + K; }

print(hot(useK), hot(tick), count);
// A store from a site no cache was filled for, after the reader compiled.
function setK(v) { K = v; }
setK(4);
print(useK(2), hot(useK));
function setL(v) { L = v; }
setL(-1);
print(useK(2), hot(useK));
K++;
print(useK(2), hot(useK), hot(tick), count);
K = 2.5;
print(useK(2), hot(useK));

// Configurable globals: created by eval and by a property store, then deleted and redefined.
(0, eval)("var E = 7");
globalThis.G = 11;
function useEG(i) { return (i & 1) ? E : G; }
print(hot(useEG));
delete globalThis.E;
try { useEG(1); } catch (e) { print(e.name); }
globalThis.E = 8;
print(useEG(1), hot(useEG));
Object.defineProperty(globalThis, "G", { value: 12, writable: false });
print(useEG(2), hot(useEG));
Object.defineProperty(globalThis, "G", { get: function () { return 13; } });
print(useEG(2), hot(useEG));
