# Ownership rules (high-level API)

| Type | Owns | Copy | Destroy |
|---|---|---|---|
| `Runtime` | counted `JSRuntime` | refcount++ | refcount--, `JS_FreeRuntime` at 0 |
| `Context` | `JS_DupContext` reference + a `Runtime` copy | `JS_DupContext` | `JS_FreeContext` |
| `Value` | one `JS_DupValue` reference + a `Context` copy | `JS_DupValue` | `JS_FreeValue` |

Consequences
- Destruction order cannot be wrong: a `Value` keeps its `Context`, a `Context` keeps its `Runtime`.
  "Context destroyed before its Values" is impossible; the context just lives until the last Value dies.
- `Value.adopt(ctx, raw)` takes an owned raw JSValue; `Value.borrow` dups a borrowed one;
  `value.take()` gives the owned reference back to C and empties the Value.
- `Value.raw` / `Context.handle` / `Runtime.handle` are borrowed: do not free them, do not
  keep them past the owning D object.
- JS exceptions become `JSException` (plain strings, no JS handles). Nothing unwinds through
  C frames: native callbacks convert every D `Exception` into a JS exception; a D `Error`
  (assert, range violation, ...) prints a message and aborts the process.
- A `JSException` that propagates out of a native callback re-throws the ORIGINAL JS value
  (same object, class, properties) when it is the last exception taken in that runtime (the
  runtime keeps one reference to it). Otherwise, e.g. created in D, the error is rebuilt: `jsName`
  is looked up as a global constructor (fallback `Error`), the message is kept in full.
- Empty handles (`Runtime.init`, `Context.init`, a failed `tryCreate*`) never crash: `try*` forms
  return an empty Value / do nothing, throwing forms throw `JSException`.
- Values and classes are bound to their runtime: passing a Value of another runtime (as an argument,
  property value, callback result) or using a `JSClass` with another runtime's context is rejected
  with a TypeError. Contexts of the same runtime may share Values.
- The `scope Value[] args` slice passed to native callbacks lives on the native stack and is
  valid only during the call: keep copies of elements (`Value v = args[0];`) or `args.dup`,
  never the slice. Write callbacks as `(Context c, Value self, scope Value[] a) => ...`.
- Calls, `eval`, property access and native-callback arguments do not allocate GC memory
  (temporary C strings and >8 arguments use inline buffers or malloc). Remaining GC use:
  `JSException` (use the `try*` API instead, below), `to!string` (use `toUTF8`), delegate-based native functions (one holder per registration;
  compile-time bound ones have none, see below) and D class instances.
- Cycles QuickJS cannot see leak: do not capture a `Context`/`Value` of context X in a delegate
  registered as a function in X. Use the `Context` argument passed to the delegate instead.
- Threads: QuickJS is not thread-safe. Refcounts here are non-atomic: use a runtime and everything
  derived from it from one thread at a time.
- Do not store `Value`/`Context` in GC-managed class fields unless you destroy them explicitly:
  GC finalizer timing/thread is unspecified. Prefer stack/struct ownership or `destroy()`.
- Leak check: `runtime.setDumpFlags(JS_DUMP_LEAKS)` makes `JS_FreeRuntime` print leaked objects and
  strings (it does not fail the process); used in tests, and CI fails when such a report appears.

## @safe and dip1000
- The high-level API (`Runtime`, `Context`, `Value`, classes, modules) is callable from `@safe`
  code. Raw-handle entry points stay `@system`: `Value.adopt`/`borrow` and the whole `c_api`.
- Compile your project with `-preview=dip1000` and write callbacks `@safe` to have the compiler
  reject keeping the `args` slice. The library does not set this flag for you (a sourceLibrary's
  dflags would apply to your whole project). CI runs the tests in both modes.
- Under dip1000 a callback typed `Value[] a` (without `scope`) no longer converts to
  `NativeFunction`; add `scope`.

## Compile-time binding (`quickjs_ng.native`)
- `ctx.setGlobalFunction!fn(name)`, `ctx.newFunction!fn(name)`, and on classes `method!fn(name)`,
  `property!(getter)(name)`, `property!(getter, setter)(name)`, `build!ctor(globalName)` bind a
  D function at compile time: no holder, no GC closure, no GC root, nothing allocated per call.
- `fn` is a function, not a capturing delegate (use the delegate overloads to capture state).
- Raw shape, same as the delegate API: `Value fn(Context, Value thisVal, scope Value[] args)`
  (methods: `Value fn(Context, T self, scope Value[] args)`; constructors: `T fn(Context, scope Value[] args)`).
- Typed shape: e.g. `int add(int a, int b)`, `double norm2(Vec self)`, `void setX(Vec self, double x)`,
  `Vec make(double x, double y)`; an optional leading `Context` parameter. JS arguments are converted
  with `Value.to!P` (missing ones are `undefined`; a `Value` parameter gets the argument as is;
  a `JSStringRef` parameter, by value or `ref`, gets the string without copying its bytes),
  the result with `Context.make` (`void` => `undefined`). The JS `length` defaults to the typed arity.
- For classes the class id travels in the C function's `magic`; calling a `build!ctor` constructor
  without `new` is rejected by QuickJS with a `TypeError`.

## Errors without exceptions (`try*` API)
- Every operation has a `nothrow @nogc` form: `Runtime.tryCreate`, `rt.tryCreateContext`,
  `ctx.tryEval` / `tryEvalModule` / `tryParseJSON` / `tryNewObject` / `tryNewArray` / `tryMake` /
  `tryNewFunction!fn`, `v.tryGet` / `trySet` / `tryCall` / `tryCallMethod` / `tryTo` / `tryToUTF8` /
  `tryLength`, `rt.tryExecutePendingJobs`, `ctx.tryRunModule` / `tryImportModule` / `trySettle`.
- A failure is a `Value` with `isException` set; the JS exception stays pending in its context
  (as in QuickJS itself). `try*` calls on such a Value do nothing and return it, so a chain
  `ctx.tryEval(...).tryGet("x").tryCall(1)` needs one check at the end. Boolean forms
  (`trySet`, `tryTo`, `tryLength`) return false; `tryToUTF8` returns a non-`isValid` JSStringRef.
- Inspect / clear it with `ctx.hasException`, `ctx.takeExceptionValue()` (the thrown JS value,
  no GC) or `ctx.takeException()` (a `JSException`).
- From a native callback, `return ctx.throwError("msg", "TypeError");` raises a JS error without a
  D exception, and returning an exception Value (e.g. a failed `tryEval`) propagates it.
- The throwing API is the same operations followed by `throw ctx.takeException()` on failure.
  Using an empty `Value` there throws a `JSException` (it used to be a null dereference).
- An exception Value is a one-shot signal: once its exception was taken, throwing from it reports
  "no pending JS exception" (or the newer pending one, if another operation failed since).

## Pre-interned property names (`Atom`)
- Property access by a string name interns it into an atom on every call (hashing; about half the
  cost of a property read). For hot paths intern once: `auto x = ctx.atom("x");` then `v[x]`,
  `v[x] = 1`, `v.tryGet(x)`, `v.trySet(x, 1)`, `v.callMethod(x, ...)`.
- QuickJS resolves names by full string comparison, so equal Atoms mean equal names (hash
  collisions are handled inside QuickJS). Numeric names ("5") denote the same property as index 5.
- An Atom is reference-counted, keeps its context alive and is valid only in its runtime: using it
  with a Value of another runtime (or using an empty Atom) is a TypeError.

## Strings without copying (`JSStringRef`)
- `auto s = value.toUTF8();` converts like JS `String(value)` and borrows QuickJS' UTF-8 bytes:
  `s[]` is a `const(char)[]`, `s.ptr` is NUL-terminated, `s.idup` makes a GC copy.
- Copies share the bytes through QuickJS' own refcount (`JS_DupCString`, one increment, no malloc);
  the last copy releases them (`JS_FreeCString`). Each copy keeps its context alive.
  `writeln(s)` / `format("%s", s)` work.
- `s[]` is valid only while that copy lives. With `-preview=dip1000`, `@safe` code cannot let it escape.

## Classes (`quickjs_ng.jsclass`)
- `ctx.defineClass!T(name, ctor).method(...).property(...).build("Global")` registers a JS class
  backed by a D `class T`. The class id lives in the runtime; the prototype is kept by the context.
- The JS object owns its D instance: each JS wrapper keeps the instance reachable for the D GC
  (a small box in QuickJS memory registered with `GC.addRange`, released by the QuickJS finalizer),
  so one D object may be wrapped several times. Use `JSClass!T.wrap/unwrap/tryUnwrap` to cross the boundary.
- D instances must not store `Value`/`Context` of the same context (invisible cycle => leak).
- Calling a class without `new`, or a method on a foreign receiver, throws a JS `TypeError`.

## Struct classes (no GC)
- `ctx.defineClass!S("S").method!fn(...).property!(get, set)(...).build!ctor("S")` with a D `struct S`:
  the instance lives in QuickJS memory (`js_malloc`), so it counts against `setMemoryLimit`;
  QuickJS' finalizer runs `S`'s destructor and frees it as soon as the JS object dies (refcount)
  or is collected (cycles), and at runtime teardown at the latest.
- Functions take the receiver as `ref S` / `ref const S` (by value is a compile error).
  Only compile-time binding exists for struct classes. `build()` without a ctor makes a class that
  JS cannot construct; create instances from D with `cls.wrap(ctx, S(...))` (moved in).
- `cls.unwrap(v)` returns a `ClassRef!S`: it holds the JS object (so the struct stays alive) and
  gives `ref S` access (also via `alias this`); with dip1000 the `ref` cannot outlive the handle.
- If `S` contains GC pointers (strings, arrays, class references), its memory is registered with
  `GC.addRange` while the JS object lives. Alignment up to 16 is supported.
- The destructor runs inside a QuickJS finalizer: it must not call into JS.

## Modules (`quickjs_ng.jsmodule`)
- `rt.setModuleLoader(name => source)` supplies ES module source from D (return `null` => `ReferenceError`);
  QuickJS caches modules per context, so the loader runs once per module name.
- `ctx.defineNativeModule(name, exports, init)` registers a module implemented in D; `init` runs lazily
  on first import. Its delegate lives in a closure stored as the module's private value (freed with the module).
- `settle` / `runModule` / `importModule` (and their `try*` forms) run ALL pending jobs of the runtime,
  not only those of the module (QuickJS has one job queue per runtime).
- `ctx.runModule(code)` / `ctx.importModule(name)` run pending jobs and unwrap the completion promise:
  a rejection becomes a `JSException`; a still-pending promise (unresolved top-level await) is an error.
