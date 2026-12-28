/*---
flags: [noStrict]
---*/
// An element store must not define an element an array cannot take: a non-extensible array has no
// new elements, and a non-writable length keeps every index at or past it out (§10.4.2.1).
const failures = [];
function check(name, got, want) {
  if (got !== want) failures.push(name + ": got " + got + ", want " + want);
}
function put(a, k, v) { a[k] = v; return a; }
function putStrict(a, k, v) { "use strict"; a[k] = v; return a; }
function state(a) { return a.length + "[" + Object.keys(a).join(",") + "]"; }

for (let round = 0; round < 2000; round++) {
  const closed = Object.preventExtensions([1, 2]);
  put(closed, 2, 3);
  put(closed, 0, 9);
  check("closed dense", state(closed), "2[0,1]");
  check("closed update", closed[0], 9);

  const closedHoles = Object.preventExtensions(new Array(3));
  put(closedHoles, 1, 1);
  put(closedHoles, 5, 1);
  check("closed holes", state(closedHoles), "3[]");

  const fixed = new Array(2);
  Object.defineProperty(fixed, "length", { writable: false });
  put(fixed, 0, 1);
  put(fixed, 2, 1);
  check("fixed holes", state(fixed), "2[0]");

  const fixedDense = [1, 2];
  Object.defineProperty(fixedDense, "length", { writable: false });
  put(fixedDense, 2, 3);
  put(fixedDense, 1, 5);
  check("fixed dense", state(fixedDense), "2[0,1]");
  check("fixed update", fixedDense[1], 5);

  let threw = 0;
  try { putStrict(Object.preventExtensions([1]), 1, 2); } catch (e) { threw += e instanceof TypeError; }
  const strictFixed = [1];
  Object.defineProperty(strictFixed, "length", { writable: false });
  try { putStrict(strictFixed, 1, 2); } catch (e) { threw += e instanceof TypeError; }
  check("strict throws", threw, 2);

  const open = put(put([1], 1, 2), 3, 4);
  check("open append", state(open), "4[0,1,3]");
}

if (failures.length) throw new Error(failures.slice(0, 5).join("\n"));
print("array fixed store: OK");
