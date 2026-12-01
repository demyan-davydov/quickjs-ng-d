# Ownership, lifetimes and threading

The rules behind the high-level API. How to use it: [GUIDE.md](GUIDE.md).

| Type | Owns | Copy | Destroy |
|---|---|---|---|
| `Runtime` | counted `JSRuntime` | refcount++ | refcount--, `JS_FreeRuntime` at 0 |
| `Context` | `JS_DupContext` reference + a `Runtime` copy | `JS_DupContext` | `JS_FreeContext` |
| `Value` | one `JS_DupValue` reference + a `Context` copy | `JS_DupValue` | `JS_FreeValue` |
| `JSStringRef` | one reference to QuickJS' UTF-8 bytes + a `Context` copy | `JS_DupCString` | `JS_FreeCString` |
| `Atom` | one atom reference + a `Context` copy | `JS_DupAtom` | `JS_FreeAtom` |
| `ClassRef!S` | a `Value` of the JS object owning the struct | `Value` copy | `Value` destroy |

## Lifetimes
- Destruction order cannot be wrong: every handle keeps its `Context`, a `Context` keeps its
  `Runtime`. A context lives until the last handle derived from it dies.
- Values and handles are bound to their runtime: a Value, `Atom` or `JSClass` of another runtime is
  rejected with a TypeError. Contexts of the same runtime may share them.
- Empty handles (`Runtime.init`, `Context.init`, a failed `tryCreate*`) never crash: `try*` forms
  return an empty Value / do nothing, throwing forms throw `JSException`.
- Raw handles are borrowed: `Value.raw`, `Context.handle`, `Runtime.handle`, `Atom.raw`. Do not free
  them or keep them past the owning D object. `Value.adopt` takes an owned raw JSValue, `Value.borrow`
  dups a borrowed one, `value.take()` gives the owned reference back to C and empties the Value.
- Borrowed views live only as long as their owner: the `scope Value[] args` of a native callback
  (during the call; copy elements or `args.dup`), `JSStringRef.opSlice`/`ptr` (while that copy lives),
  `ClassRef.get` (while the handle lives). With `-preview=dip1000`, `@safe` code cannot let them escape.
- `JSStringRef` copies share the bytes through QuickJS' own refcount (`JS_DupCString`, an extension in
  `ext/quickjs_ext.c`); each copy keeps its context alive.

## Objects owned by JS
- D class instances: each JS wrapper keeps the instance reachable for the D GC (a small box in
  QuickJS memory registered with `GC.addRange`, released by the QuickJS finalizer), so one D object
  may be wrapped several times. The D GC reclaims it later, once nothing references it.
- D struct instances: live in QuickJS memory (`js_malloc`, counted by `setMemoryLimit`); the
  destructor runs in the QuickJS finalizer as soon as the JS object dies (refcount) or is collected
  (cycles), at runtime teardown at the latest. Structs with GC pointers are registered with
  `GC.addRange` meanwhile. Alignment up to 16.
- Finalizers run inside QuickJS: struct destructors must not call into JS.
- Cycles QuickJS cannot see leak: D objects, delegates and struct instances must not hold a
  `Value`/`Context` of their own context. Use the `Context` argument passed to callbacks instead.
- Native functions: compile-time bound ones hold no state. Delegate-based ones pin the delegate
  (one GC root) until JS frees the function; module loaders until the runtime is freed.

## Errors across the boundary
- JS exceptions become `JSException` (plain strings, no JS handles: safe to keep and let the GC
  collect). Nothing unwinds through C frames: native callbacks convert a D `Exception` into a JS
  exception; a D `Error` (assert, range violation, ...) prints a message and aborts the process.
- A `JSException` leaving a native callback re-throws the ORIGINAL JS value when it was taken
  during that callback and is the last exception taken in that runtime: while native callbacks run,
  the runtime keeps one reference to the last taken exception, released when the outermost callback
  returns (outside callbacks nothing is kept, so thrown objects die normally). Otherwise (e.g.
  created in D) the error is rebuilt: `jsName` is used if it names a global error class (`Error` or
  a subclass), else `Error`; the message is kept in full.
- In the `try*` API a failure is a Value with `isException` set and the exception pending in its
  context. It is a one-shot signal: once the exception was taken, throwing from that Value reports
  "no pending JS exception" (or the newer pending one, if another operation failed since).

## Threads and the GC
- QuickJS is not thread-safe and the refcounts here are non-atomic: use a runtime and everything
  derived from it from one thread at a time.
- Do not store `Value`/`Context` (or other handles) in GC-managed class fields unless you destroy
  them explicitly: GC finalizer timing and thread are unspecified. Prefer stack/struct ownership.
- Calls, `eval`, property access and native-callback arguments do not allocate GC memory. Remaining
  GC use: `JSException`, `to!string`, delegate registrations and D class instances; each has a
  GC-free alternative (`try*`, `toUTF8`, compile-time binding, struct classes).
- `@safe`: the high-level API is callable from `@safe` code; `Value.adopt`/`borrow` and the whole
  `c_api` stay `@system`. The library does not set `-preview=dip1000` for you (a sourceLibrary's
  dflags would apply to your whole project); CI runs the tests in both modes. Under dip1000 a
  callback typed `Value[] a` (without `scope`) no longer converts to `NativeFunction`.

## Leak checks
`runtime.setDumpFlags(JS_DUMP_LEAKS)` makes `JS_FreeRuntime` print leaked objects and strings (it
does not fail the process). The tests use it, and CI fails when such a report appears.
