# quickjs_ng guide

How to use the high-level API. Lifetimes, ownership and threading rules are in
[OWNERSHIP.md](OWNERSHIP.md); read it once before keeping `Value`s around.

```d
import quickjs_ng;
```

## Runtime, context, evaluation

```d
auto rt  = Runtime.create();          // one JS heap; not thread-safe
rt.setMemoryLimit(64 << 20);
auto ctx = rt.createContext();        // a realm (global object) inside the runtime

assert(ctx.eval("1 + 2").to!int == 3);
auto obj = ctx.parseJSON(`{"k": [10, 20]}`);
assert(obj["k"][1].to!int == 20);
```

Promise jobs run only when you ask: `rt.executePendingJobs()`.

## Values

```d
auto o = ctx.newObject();
o["name"] = "строка";                 // D -> JS: bool, integers, floats, strings, Value, arrays
o["list"] = [1, 2, 3];
assert(o["list"].length == 3);
assert(o["name"].to!string == "строка"); // JS -> D: bool, integers, floats, strings
assert(o["missing"].isUndefined);
```

`to!string` copies into GC memory. To read a string without copying use `toUTF8` (see Performance).

## Calling JS from D

```d
auto add = ctx.eval("(a, b) => a + b");
assert(add.call(40, 2).to!int == 42);
assert(ctx.eval("[3, 1, 2]").callMethod("join", "-").to!string == "3-1-2");
```

## D functions in JS

Bound at compile time (recommended: no GC, no per-call allocation). Write the function in plain
D types; arguments and the result are converted for you:

```d
int add(int a, int b) { return a + b; }
string greet(Context c, string who) { return "hi " ~ who; }   // optional leading Context

ctx.setGlobalFunction!add("add");     // JS: add(40, 2) == 42, add.length == 2
ctx.setGlobalFunction!greet("greet");
```

Typed functions: each JS argument is converted with `Value.to!P`; a missing one is `undefined`;
a `Value` parameter receives the argument as is; a `JSStringRef` parameter receives a string
without copying it. The result goes through `ctx.make` (`void` gives `undefined`). The JS `length`
of the function is the number of JS-visible parameters unless you pass `nargs`.

The "raw" shape gives full control: `Value fn(Context ctx, Value thisVal, scope Value[] args)`.
To capture local state use a delegate instead (one small GC holder per registration):

```d
int counter;
ctx.setGlobalFunction("tick", 0, (Context c, Value self, scope Value[] args) => c.make(++counter));
```

`args` lives only during the call: copy elements you keep (`Value v = args[0];`), never the slice.

## Errors

The plain API throws `JSException` (`msg`, `jsName` such as `"TypeError"`, `jsStack`):

```d
import std.exception : collectException;
auto e = collectException!JSException(ctx.eval("null.x"));
assert(e.jsName == "TypeError");
```

D exceptions thrown inside native functions become JS exceptions. A `JSException` that came from
JS during the same callback re-throws the original JS value (same object); otherwise an equivalent
error of the same class is rebuilt. A D `Error` (assert, range violation) aborts the process.

### Without exceptions: the `try*` API

Every operation has a `nothrow @nogc` `try*` form. A failure is a `Value` with `isException` set, and
the JS exception stays pending in the context, as in QuickJS. Operations on such a Value pass it
through, so a chain needs one check:

```d
auto r = ctx.tryEval("({ f: x => x * 2 })").tryGet("f").tryCall(21);
if (r.isException)
{
    auto thrown = ctx.takeExceptionValue();   // the JS value, no GC; or ctx.takeException()
}
else
{
    int v;
    r.tryTo(v);                               // bool forms: trySet, tryTo, tryLength
}
```

From a native function, raise a JS error without a D exception:

```d
Value check(Context c, Value self, scope Value[] args)
{
    if (args.length == 0)
        return c.throwError("an argument is required", "TypeError");
    return args[0];
}
```

`Runtime.tryCreate` / `rt.tryCreateContext` return empty handles on failure; operations on empty
handles never crash (try forms return empty, throwing forms throw).

## Performance

Run `cd bench && dub run --build=release --compiler=ldc2` for the numbers on your machine.

- **Property names in hot loops:** intern once, about 2x faster reads.
  ```d
  auto x = ctx.atom("x");
  foreach (i; 0 .. 1000) { o[x] = i; auto v = o[x]; }
  ```
  Equal Atoms mean equal names (QuickJS compares full strings); `ctx.atom("5")` is index 5.
- **Strings without copying:** `toUTF8` borrows QuickJS' bytes (copies share them by refcount):
  ```d
  auto s = ctx.eval("'hello'").toUTF8();
  assert(s == "hello");                       // s[] is const(char)[], s.ptr is NUL-terminated
  size_t len(JSStringRef str) { return str.length; }   // string arguments without copying
  ```
- **Native functions:** typed compile-time binding is the cheapest; raw and delegate ones convert
  every argument to a `Value`.
- **Values:** a `Value` copy updates three refcounts (value, context, runtime); pass them by `ref`
  in your own hot code.

## Classes

Backed by a D class (instances live in GC memory, kept alive by their JS wrappers):

```d
class Point { double x, y; this(double x, double y) { this.x = x; this.y = y; } }
Point makePoint(double x, double y) { return new Point(x, y); }
double norm2(Point p) { return p.x * p.x + p.y * p.y; }

auto cls = ctx.defineClass!Point("Point")
    .method!norm2("norm2")
    .property!((Point p) => p.x)("x")
    .build!makePoint("Point");            // JS: new Point(3, 4).norm2() == 25

Point d = cls.unwrap(ctx.eval("new Point(1, 2)"));
auto wrapped = cls.wrap(ctx, new Point(5, 6));
```

Backed by a D struct (no GC: the instance lives in QuickJS memory, counts against the memory
limit, and its destructor runs as soon as the JS object dies). Receivers are `ref`:

```d
struct Vec { double x, y; }
Vec makeVec(double x, double y) { return Vec(x, y); }
void scale(ref Vec v, double k) { v.x *= k; v.y *= k; }

auto vcls = ctx.defineClass!Vec("Vec").method!scale("scale").build!makeVec("Vec");
auto h = vcls.unwrap(ctx.eval("new Vec(1, 2)"));   // ClassRef!Vec: keeps the object alive
h.x = 10;
```

Calling a class without `new`, or a method on an object of another class, throws a JS `TypeError`;
JS subclasses (`class Q extends Point`) work. A struct class built with `build()` (no constructor)
cannot be created from JS; create instances from D with `vcls.wrap(ctx, Vec(1, 2))`.
Delegate-based `method`, `property` and constructors exist for D classes too, when you need
captured state.

## Modules

```d
string[string] files = ["lib.js": "export const six = 6;"];
rt.setModuleLoader((string name) => name in files ? files[name] : null);
ctx.runModule(`import { six } from "lib.js"; globalThis.r = six * 7;`, "main.js");

ctx.defineNativeModule("native", ["answer"], (ref NativeExports ex) { ex.set("answer", 42); });
auto ns = ctx.importModule("native");
```

The loader gets normalized names (relative imports are resolved against the importer) and runs
once per module per context; returning `null` makes the import fail with a `ReferenceError`.
A native module's `init` runs lazily, on its first import. `runModule` / `importModule` run all
pending jobs of the runtime and unwrap the completion promise: a rejection throws, a promise that
never settles (an unresolved top-level `await`) is an error.

## @safe and dip1000

The high-level API is callable from `@safe` code. Compile your project with `-preview=dip1000`
and write callbacks `@safe` to have the compiler reject borrowed data escaping (`args`,
`JSStringRef` slices, `ClassRef` references). Write callbacks with `scope Value[] args`.
