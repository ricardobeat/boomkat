// Inlined callbacks must resolve lexical names from scope entry, including
// before their declarations. Keep the callback bodies eligible for inlining.
function same(actual, expected) {
  if (actual !== expected) throw new Error("got " + actual + ", expected " + expected);
}
function referenceError(run) {
  let error;
  try { run(42); } catch (e) { error = e; }
  if (!(error instanceof ReferenceError)) {
    throw new Error(run.name + ": expected ReferenceError, got " + error);
  }
}

referenceError(function capturedRead(v) {
  const capture = () => v;
  [1].forEach(v => { { v; let v = 2; } });
});
referenceError(function read() {
  [1].forEach(v => { { v; let v = 2; } });
});
referenceError(function write() {
  [1].forEach(v => { { v = 2; let v; } });
});
referenceError(function update() {
  [1].forEach(v => { { v++; let v; } });
});
referenceError(function logicalWrite() {
  [1].forEach(v => { { v ||= 2; let v; } });
});
referenceError(function typeOf() {
  [1].forEach(v => { { typeof v; let v; } });
});
referenceError(function shorthand() {
  [1].forEach(v => { { ({v}); let v; } });
});
referenceError(function constant() {
  [1].forEach(v => { { v; const v = 2; } });
});
referenceError(function destructuringDeclaration() {
  [1].forEach(v => { { v; let {v} = {v: 2}; } });
});
referenceError(function destructuringWrite() {
  [1].forEach(v => { { [v] = [2]; let v; } });
});
referenceError(function destructuringDefault() {
  [1].forEach(v => { { let [a = v, v] = []; } });
});
referenceError(function computedPatternKey() {
  [1].forEach(v => { { let {[v]: a, v} = {}; } });
});
referenceError(function switchBody() {
  [1].forEach(v => { switch (0) { case 0: v; break; case 1: let v; } });
});
referenceError(function switchSelector() {
  [1].forEach(v => { switch (0) { case v: let v; } });
});
referenceError(function forInitializer() {
  [1].forEach(v => { for (let a = v, v = 2; false;) {} });
});
referenceError(function forPatternInitializer() {
  [1].forEach(v => { for (let [a = v] = [], v = 2; false;) {} });
});
referenceError(function forOfSource() {
  [[1]].forEach(v => { for (let v of v) {} });
});
referenceError(function forInSource() {
  [{a: 1}].forEach(v => { for (let v in v) {} });
});
referenceError(function forOfPatternSource() {
  [[[1]]].forEach(v => { for (let [v] of v) {} });
});
referenceError(function fusedForOfSource() {
  function* values(x) { yield x; }
  [1].forEach(v => { for (let v of values(v)) {} });
});
referenceError(function callerBinding() {
  let v = 42;
  [1].forEach(() => { { v; let v; } });
});

function initialized(v) {
  const capture = () => v;
  const seen = [];
  [1, 2].forEach(v => {
    same(v, seen.length / 5 + 1);
    { let v = 10; seen.push(v); v++; seen.push(v); }
    { const [v, w = v] = [20]; seen.push(v, w); }
    seen.push(v);
  });
  same(seen.join(), "10,11,20,20,1,10,11,20,20,2");
  same(capture(), 42);
}
initialized(42);

function scopeIdentity() {
  const seen = [];
  [1].forEach(v => {
    { { let v = 2; seen.push(v); } let v = 3; seen.push(v); }
    for (let v = 4; v < 5; v++) seen.push(v);
    for (let v of [5]) seen.push(v);
    seen.push(v);
  });
  same(seen.join(), "2,3,4,5,1");
}
scopeIdentity();

// Reusing predeclared entries also has to preserve const checks, class names,
// and initialization order outside the inliner.
function declarations() {
  let first = 1;
  class Middle { static value() { return first; } }
  const last = 3;
  same(Middle.value(), 1);
  same(last, 3);
  let error;
  try { last = 4; } catch (e) { error = e; }
  same(error instanceof TypeError, true);
  let [a, b = a] = [5];
  same(b, 5);
}
declarations();
