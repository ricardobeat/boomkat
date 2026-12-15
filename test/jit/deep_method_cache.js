// Populate the shared cache at a different site before warming a method call.
// The method lives two links away. Changes at either link must invalidate it.
var base = { read: function () { return this.value; } };
var middle = Object.create(base);
var item = Object.create(middle);
item.value = 3;
function prime(x) { return x.read(); }
function invoke(x) { return x.read(); }
function sum(x) {
    var total = 0;
    for (var i = 0; i < 5000; ++i) total += invoke(x);
    return total;
}
print(prime(item), sum(item));
base.read = function () { return this.value + 1; };
print(sum(item));
middle.read = function () { return 7; };
print(sum(item));
delete middle.read;
print(sum(item));
Object.setPrototypeOf(middle, { read: function () { return 11; } });
print(sum(item));
Object.defineProperty(middle, "read", {
    get: function () { return function () { return this.value - 1; }; }
});
print(sum(item));
