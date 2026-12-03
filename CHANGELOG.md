# Changelog

## 0.2.1 (bundles QuickJS-NG v0.18.0)

- New extension `JS_RequestInterruptPoll(ctx)` (`c_api`): makes the next interrupt check call the
  handler. A handler that returns true calls it to keep the interrupt: the `Promise` constructor
  turns the interrupt of its executor into a rejection, and a loop of such promises never ended.

## 0.2.0 (bundles QuickJS-NG v0.18.0)

Focus: no hidden GC allocations, a `nothrow @nogc` core, `@safe`, and faster native calls.
Guide: [GUIDE.md](GUIDE.md); rules: [OWNERSHIP.md](OWNERSHIP.md).

### Breaking changes (upgrading from 0.1.x)

- **Native callbacks receive `scope Value[] args`.** The slice now lives on the native stack and is
  valid only during the call: copy the elements you keep (`Value v = args[0];`) or `args.dup`.
  Old lambdas typed `Value[] a` still compile, except with `-preview=dip1000`: write `scope Value[] a`.
- **A D `Error` in a native callback aborts the process** (prints the message and location) instead
  of becoming a JS exception: unwinding an `Error` through QuickJS' C frames was undefined behavior.
  D `Exception`s still become JS exceptions.
- **`ClassBuilder` is a non-copyable struct** (was a class): chain calls or keep it in a local
  variable; pass it by `ref`.
- **`defineClass` stores the class name as a slice:** it must stay valid until `build()` (string
  literals and `string`s always are).
- **Using an empty `Value`, `Context` or `Runtime` throws `JSException`** (operations on
  `Value.init` used to dereference null; `try*` forms return empty instead).
- **Values, `Atom`s and `JSClass`es are bound to their runtime:** passing one to another runtime is a
  `TypeError` (it used to corrupt memory). Contexts of the same runtime may still share them.
- **`runModule` on a promise that never settles** throws a JS `Error` (`jsName == "Error"`) instead of
  a D-side exception with an empty `jsName`. The message is unchanged.
- **String-name parameters are `const(char)[]`** (were `string`): existing calls compile unchanged.

### New

- `try*` API: `nothrow @nogc` forms of every operation (`tryEval`, `tryGet`, `trySet`, `tryCall`,
  `tryTo`, `tryToUTF8`, `tryRunModule`, `Runtime.tryCreate`, ...). A failure is a `Value` with
  `isException`; `ctx.takeExceptionValue()`, `ctx.hasException`, `ctx.throwError(msg, name)`.
- Compile-time binding without GC: `ctx.setGlobalFunction!fn(name)`, `newFunction!fn`, and on classes
  `method!fn`, `property!(get[, set])`, `build!ctor`; typed shapes such as `int add(int, int)`.
- Struct classes: `defineClass!S` for a D `struct`, instances in QuickJS memory (counted by the memory
  limit), deterministic destructors, `JSClass!S.unwrap` returns a `ClassRef!S`.
- Strings without copying: `Value.toUTF8()` returns a refcounted `JSStringRef` (copyable, `writeln`-able).
- `Atom`: pre-interned property names (`ctx.atom("x")`, `v[x]`), about 2x faster property access.
- A `JSException` leaving a native callback re-throws the original JS value (same object) when it
  was taken during that callback; rebuilt errors keep the full message and their error class.
- The high-level API is usable from `@safe` code; with `-preview=dip1000` the compiler rejects
  escaping `args`, `JSStringRef` slices and `ClassRef` references.
- `bench/`: binding overhead micro-benchmarks.

### Fixes

- Wrapping one D object in several JS objects no longer drops its GC root when the first wrapper dies.
- Indices above `uint.max` address the right element (they wrapped around).
- A throwing `new.target.prototype` getter in a class constructor propagates instead of leaving a
  stale pending exception.
- Error messages longer than 255 bytes are no longer truncated.

### Build and CI

- The vendored `quickjs.c` is compiled through `ext/quickjs_ext.c`, which adds `JS_DupCString`;
  the vendored sources stay unmodified.
- CI also runs the tests with `-preview=dip1000`, and fails when QuickJS reports leaks.

## 0.1.1

First release: low-level C API binding, `Runtime`/`Context`/`Value`/`JSException`, classes, modules,
static build on Linux, macOS and Windows.
