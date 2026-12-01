/// User-defined JavaScript classes backed by D class instances or D structs.
///
/// Ownership: the JS object owns the D object.
///  * `class T`: each JS wrapper holds the instance through a GC-scanned box in QuickJS memory;
///    when QuickJS finalizes the wrapper the box is released and the D GC may reclaim the
///    instance (later), once no other wrapper or D reference holds it.
///  * `struct T`: the instance lives in QuickJS memory (`js_malloc`, so it counts against
///    `setMemoryLimit`), no GC involved; QuickJS' finalizer runs its destructor and frees it,
///    deterministically. If `T` holds GC pointers its memory is registered with `GC.addRange`.
///    Struct classes are bound at compile time only (`method!fn`, `property!`, `build!ctor`) and
///    their functions take the receiver as `ref T`.
/// All differences between the two live in `Storage!T`; the rest of this module is shared.
/// D instances must not hold `Value`/`Context` of the same context (cycle invisible to QuickJS;
/// struct destructors also run inside QuickJS finalizers, where calling into JS is not allowed).
/// Use the `Context` argument of callbacks instead.
module quickjs_ng.jsclass;

import quickjs_ng.c_api;
import quickjs_ng.context;
import quickjs_ng.exception;
import quickjs_ng.value;
import quickjs_ng.util;
import quickjs_ng.native;
import core.memory : GC;
import core.lifetime : move, moveEmplace;
import std.traits : hasIndirections;

/// `args` is valid only during the call (see `NativeFunction`).
alias CtorFn(T) = T delegate(Context ctx, scope Value[] args);
alias MethodFn(T) = Value delegate(Context ctx, T self, scope Value[] args);
alias GetterFn(T) = Value delegate(Context ctx, T self);
alias SetterFn(T) = void delegate(Context ctx, T self, Value value);

// ---- how instances are stored: the only place where class and struct differ ----

private template Storage(T) if (is(T == class))
{
    /// Gives `jsobj` its own GC-visible box holding `obj` (freed by `finalizer`). A box per JS
    /// wrapper, not a GC root on `obj`: druntime's root set ignores duplicates, so wrapping the
    /// same D object twice would otherwise lose its only root when the first wrapper dies.
    void attach(ref Context ctx, JSValue jsobj, T obj) @trusted
    {
        if (obj is null)
            throw new JSException("a class constructor returned null", "TypeError");
        void** box = cast(void**) js_malloc(ctx.handle, (void*).sizeof);
        if (box is null)
            throw ctx.takeException(); // the JS object stays without opaque; its finalizer skips it
        *box = cast(void*) obj;
        GC.addRange(box, (void*).sizeof);
        JS_SetOpaque(jsobj, box);
    }

    /// The receiver passed to bound functions.
    T get(void* box) nothrow @nogc @trusted { return cast(T) *cast(void**) box; }

    /// What `JSClass.tryUnwrap` returns (`null`: not an instance).
    alias Unwrapped = T;
    T unwrapped(ref Value v, void* box) nothrow @nogc @trusted { return box ? get(box) : null; }
    bool isNull(T r) nothrow @nogc @safe { return r is null; }

    extern (C) void finalizer(JSRuntime* rt, JSValue val) nothrow
    {
        JSClassID cid;
        void* box = JS_GetAnyOpaque(val, &cid);
        if (box is null)
            return;
        GC.removeRange(box);
        js_free_rt(rt, box);
    }
}

private template Storage(T) if (is(T == struct))
{
    /// Moves `obj` into QuickJS memory owned by `jsobj` (freed by `finalizer`).
    void attach(ref Context ctx, JSValue jsobj, ref T obj) @trusted
    {
        static assert(T.alignof <= 16, "quickjs: struct classes support alignment up to 16");
        void* mem = js_malloc(ctx.handle, T.sizeof); // counts against the runtime memory limit
        if (mem is null)
            throw ctx.takeException(); // the JS object stays without opaque; its finalizer skips it
        moveEmplace(obj, *cast(T*) mem);
        static if (hasIndirections!T)
            GC.addRange(mem, T.sizeof, typeid(T)); // GC pointers inside QuickJS memory
        JS_SetOpaque(jsobj, mem);
    }

    /// The receiver passed to bound functions (by `ref`: they modify the instance in place).
    ref T get(void* p) nothrow @nogc @trusted { return *cast(T*) p; }

    /// What `JSClass.tryUnwrap` returns (`isNull`: not an instance).
    alias Unwrapped = ClassRef!T;
    ClassRef!T unwrapped(ref Value v, void* p) nothrow @nogc @trusted
    {
        ClassRef!T r;
        if (p !is null)
        {
            r.p = cast(T*) p;
            r.obj = v;
        }
        return r;
    }
    bool isNull(ref ClassRef!T r) nothrow @nogc @safe { return r.isNull; }

    /// Destructor, GC range, QuickJS memory.
    extern (C) void finalizer(JSRuntime* rt, JSValue val) nothrow
    {
        JSClassID cid;
        void* p = JS_GetAnyOpaque(val, &cid);
        if (p is null)
            return;
        try
            destroy!false(*cast(T*) p);
        catch (Throwable e)
            fatalError(e);
        static if (hasIndirections!T)
            GC.removeRange(p);
        js_free_rt(rt, p);
    }
}

/// Handle for a registered class. Valid for the runtime it was registered in.
struct JSClass(T)
{
    JSClassID id;
    Value constructor;
    Value prototype;

    /// Whether `c` belongs to the runtime this class was registered in: class ids (and so the
    /// opaque payloads) are per runtime, mixing runtimes would misinterpret memory.
    private bool sameRuntime(JSContext* c) nothrow @nogc @trusted
    {
        auto own = constructor.contextHandle;
        return c !is null && own !is null && JS_GetRuntime(c) == JS_GetRuntime(own);
    }

    /// Creates a JS object that owns `obj` (for a struct: moved into QuickJS memory).
    Value wrap(Context ctx, T obj) @trusted
    {
        if (!sameRuntime(ctx.handle))
            throw new JSException("JSClass used with a context of another QuickJS runtime (or an empty one)", "TypeError");
        return createInstance(ctx, JS_GetClassProto(ctx.handle, id), id, obj);
    }

    /// The D object inside `v` (a class reference, or a `ClassRef` handle for a struct);
    /// null / `isNull` if `v` is not an instance of this class.
    Storage!T.Unwrapped tryUnwrap()(auto ref Value v) nothrow @nogc @trusted
    {
        // JS_GetOpaque checks the class id
        void* p = v.isException || !sameRuntime(v.contextHandle) ? null : JS_GetOpaque(v.raw, id);
        return Storage!T.unwrapped(v, p);
    }

    /// ditto, throwing a JS-style TypeError if `v` is not an instance.
    Storage!T.Unwrapped unwrap()(auto ref Value v) @safe
    {
        auto r = tryUnwrap(v);
        if (Storage!T.isNull(r))
            throw new JSException("object is not an instance of the expected class", "TypeError");
        return r;
    }
}

/// Access to the D struct owned by a JS object (from `JSClass!T.unwrap`). Holds a reference to
/// the JS object, so the struct stays alive as long as any copy of the handle. `ref T get()`
/// (also via `alias this`) is valid while the handle lives; with `-preview=dip1000` `@safe` code
/// cannot keep it longer.
struct ClassRef(T) if (is(T == struct))
{
    private Value obj;
    private T* p;

    @property bool isNull() const nothrow @nogc @safe { return p is null; }

    ref T get() return nothrow @nogc @trusted
    {
        assert(p !is null, "quickjs: null ClassRef");
        return *p;
    }

    alias get this;

    /// The owning JS object.
    @property Value value() nothrow @nogc @safe { return obj; }
}

/// Creates a JS object of class `id` with prototype `proto` (consumed) that owns `obj`.
private Value createInstance(T)(ref Context ctx, JSValue proto, JSClassID id, auto ref T obj) @trusted
{
    JSValue o = JS_NewObjectProtoClass(ctx.handle, proto, id);
    JS_FreeValue(ctx.handle, proto);
    auto v = ctx.checked(o);
    Storage!T.attach(ctx, v.raw, obj);
    return v;
}

/// Creates the JS object for a constructor call (honours `new.target`, so JS subclasses work).
private Value newInstance(T)(ref Context ctx, JSValue newTarget, JSClassID id, auto ref T obj)
{
    JSValue proto = JS_GetPropertyStr(ctx.handle, newTarget, "prototype");
    if (JS_IsException(proto))
        throw ctx.takeException(); // e.g. a throwing getter on new.target (re-thrown unchanged)
    if (!JS_IsObject(proto))
    {
        JS_FreeValue(ctx.handle, proto);
        proto = JS_GetClassProto(ctx.handle, id);
    }
    return createInstance(ctx, proto, id, obj);
}

// ---- trampolines: the class id travels in the C function's `magic` (16-bit, see native.d) ----

private extern (C) nothrow
{
    /// Compile-time bound constructor (JS_CFUNC_constructor_magic: QuickJS rejects calls
    /// without `new` itself).
    JSValue ctorTrampA(T, alias fn)(JSContext* raw, JSValue newTarget, int argc, JSValue* argv, int magic)
    {
        return guarded(raw, (ref Context ctx) {
            static if (isRawCtor!(fn, T))
            {
                auto args = ArgBuf(ctx, argc, argv);
                T obj = fn(ctx, args.slice);
            }
            else
                T obj = invokeTyped!fn(ctx, argc, argv);
            return newInstance(ctx, newTarget, decodeClassId(magic), obj);
        });
    }

    /// Compile-time bound method, getter or setter.
    JSValue methodTrampA(T, alias fn)(JSContext* raw, JSValue thisVal, int argc, JSValue* argv, int magic)
    {
        static assert(checkStructSelf!(fn, T));
        void* p = JS_GetOpaque2(raw, thisVal, decodeClassId(magic)); // TypeError on mismatch
        if (p is null)
            return JS_EXCEPTION;
        return guarded(raw, (ref Context ctx) {
            static if (isRawMethod!(fn, T))
            {
                auto args = ArgBuf(ctx, argc, argv);
                return fn(move(ctx), Storage!T.get(p), args.slice);
            }
            else
                return invokeToJS!fn(ctx, argc, argv, Storage!T.get(p));
        });
    }

    /// Struct class built without `build!ctor`: not constructible from JS.
    JSValue noCtorTramp(JSContext* raw, JSValue newTarget, int argc, JSValue* argv, int magic)
    {
        return JS_ThrowTypeError(raw, "this class cannot be constructed from JS");
    }

    // Delegate-based members (classes only): the delegate is pinned in the closure's opaque.

    JSValue ctorTrampD(T)(JSContext* raw, JSValue newTarget, int argc, JSValue* argv, int magic, void* opaque)
    {
        auto ctor = pinned!(CtorFn!T)(opaque);
        return guarded(raw, (ref Context ctx) {
            if (!JS_IsFunction(raw, newTarget))
                throw new JSException("class constructor cannot be invoked without 'new'", "TypeError");
            if (ctor is null)
                throw new JSException("this class cannot be constructed from JS", "TypeError");
            auto args = ArgBuf(ctx, argc, argv);
            T obj = ctor(ctx, args.slice);
            return newInstance(ctx, newTarget, decodeClassId(magic), obj);
        });
    }

    JSValue methodTrampD(T)(JSContext* raw, JSValue thisVal, int argc, JSValue* argv, int magic, void* opaque)
    {
        void* p = JS_GetOpaque2(raw, thisVal, decodeClassId(magic));
        if (p is null)
            return JS_EXCEPTION;
        auto fn = pinned!(MethodFn!T)(opaque);
        return guarded(raw, (ref Context ctx) {
            auto args = ArgBuf(ctx, argc, argv);
            return fn(move(ctx), Storage!T.get(p), args.slice);
        });
    }

    JSValue getterTrampD(T)(JSContext* raw, JSValue thisVal, int argc, JSValue* argv, int magic, void* opaque)
    {
        void* p = JS_GetOpaque2(raw, thisVal, decodeClassId(magic));
        if (p is null)
            return JS_EXCEPTION;
        auto fn = pinned!(GetterFn!T)(opaque);
        return guarded(raw, (ref Context ctx) => fn(move(ctx), Storage!T.get(p)));
    }

    JSValue setterTrampD(T)(JSContext* raw, JSValue thisVal, int argc, JSValue* argv, int magic, void* opaque)
    {
        void* p = JS_GetOpaque2(raw, thisVal, decodeClassId(magic));
        if (p is null)
            return JS_EXCEPTION;
        auto fn = pinned!(SetterFn!T)(opaque);
        return guarded(raw, (ref Context ctx) {
            auto v = argc > 0 ? Value.borrow(ctx, argv[0]) : ctx.undefined();
            fn(move(ctx), Storage!T.get(p), move(v));
            return Value.init;
        });
    }

    void unpinFinalizer(void* opaque)
    {
        unpin(opaque);
    }
}

/// Fluent builder: `ctx.defineClass!Point("Point", ctor).method(...).property(...).build("Point")`.
/// A plain struct (no GC allocation); use it as a temporary chain or as a local variable.
/// For a `struct T` only the compile-time members (`method!`, `property!`, `build!`/`build`) exist.
struct ClassBuilder(T) if (is(T == class) || is(T == struct))
{
    private Context ctx;
    private const(char)[] name;
    private JSClassID id;
    private Value proto;
    private CtorFn!T ctorFn;

    @disable this(this);

    this(Context c, const(char)[] className, CtorFn!T ctor) @trusted
    {
        if (!c)
            throw new JSException("operation on an empty quickjs_ng.Context");
        ctx = c;
        name = className;
        ctorFn = ctor;
        JS_NewClassID(ctx.runtime.handle, &id);
        auto cname = CStr!128(name); // JS_NewClass copies it into an atom
        JSClassDef def;
        def.class_name = cname.ptr;
        def.finalizer = &Storage!T.finalizer;
        if (JS_NewClass(ctx.runtime.handle, id, &def) < 0)
            throw ctx.takeException();
        proto = ctx.newObject();
        // the context keeps its own reference to the prototype
        JS_SetClassProto(ctx.handle, id, JS_DupValue(ctx.handle, proto.raw));
    }

    /// A C function for this class: the class id goes in `magic`.
    private Value cfunc(scope const(char)[] n, int nargs, JSCFunctionMagic f,
        JSCFunctionEnum cproto = JSCFunctionEnum.JS_CFUNC_generic_magic) @trusted
    {
        auto zn = CStr!128(n);
        return ctx.checked(JS_NewCFunctionMagic(ctx.handle, f, zn.ptr, nargs, cproto, encodeClassId(id)));
    }

    /// Method bound at compile time (no GC allocation): raw
    /// `Value fn(Context, T self, scope Value[] args)` or typed, e.g. `double fn(T self, double k)`
    /// (an optional leading `Context` is allowed; for a struct `T` the receiver is `ref T self`).
    /// See `quickjs_ng.native`.
    ref ClassBuilder method(alias fn)(scope const(char)[] n, int nargs = methodArity!(fn, T)) return @safe
    {
        proto[n] = cfunc(n, nargs, &methodTrampA!(T, fn));
        return this;
    }

    /// Read-only accessor bound at compile time: `R getter(T self)` (optionally `Context` first).
    ref ClassBuilder property(alias getter)(scope const(char)[] n) return @safe
    {
        defineAccessor(n, cfunc(n, 0, &methodTrampA!(T, getter)), ctx.undefined());
        return this;
    }

    /// Read-write accessor bound at compile time: `setter(T self, V value)` (optionally `Context` first).
    ref ClassBuilder property(alias getter, alias setter)(scope const(char)[] n) return @safe
    {
        defineAccessor(n, cfunc(n, 0, &methodTrampA!(T, getter)), cfunc(n, 1, &methodTrampA!(T, setter)));
        return this;
    }

    private void defineAccessor(scope const(char)[] n, Value g, Value s) @trusted
    {
        const atom = JS_NewAtomLen(ctx.handle, n.ptr, n.length);
        if (atom == 0)
            throw ctx.takeException();
        scope (exit) JS_FreeAtom(ctx.handle, atom);
        // getter/setter are consumed by the call
        if (JS_DefinePropertyGetSet(ctx.handle, proto.raw, atom, g.take(), s.take(),
                JS_PROP_CONFIGURABLE | JS_PROP_ENUMERABLE) < 0)
            throw ctx.takeException();
    }

    /// Like `build`, with the constructor bound at compile time (no GC allocation): raw
    /// `T fn(Context, scope Value[] args)` or typed, e.g. `T fn(double x, double y)`.
    /// The `defineClass` delegate constructor, if any, is ignored.
    JSClass!T build(alias ctor)(scope const(char)[] globalName = null) @safe
    {
        return finish(cfunc(name, ctorArity!(ctor, T), &ctorTrampA!(T, ctor),
            JSCFunctionEnum.JS_CFUNC_constructor_magic), globalName);
    }

    private JSClass!T finish(Value ctor, scope const(char)[] globalName) @trusted
    {
        JS_SetConstructorBit(ctx.handle, ctor.raw, true);
        if (JS_SetConstructor(ctx.handle, ctor.raw, proto.raw) < 0)
            throw ctx.takeException();
        if (globalName.length)
            ctx.globalObject()[globalName] = ctor;
        return JSClass!T(id, ctor, proto);
    }

    static if (is(T == struct))
    {
        /// A struct class without a JS constructor: `new T()` throws a TypeError; create
        /// instances from D with `JSClass!T.wrap`.
        JSClass!T build(scope const(char)[] globalName = null) @safe
        {
            return finish(cfunc(name, 0, &noCtorTramp, JSCFunctionEnum.JS_CFUNC_constructor_magic),
                globalName);
        }
    }

    // ---- delegate-based members: classes only ----
    static if (is(T == class)):

    /// A closure calling pinned delegate `dg` (unpinned when JS frees the function).
    private Value closure(D)(scope const(char)[] n, int nargs, D dg, JSCClosure tramp) @trusted
    {
        void* h = pin(dg);
        auto zn = CStr!128(n);
        auto f = JS_NewCClosure(ctx.handle, tramp, zn.ptr, &unpinFinalizer, nargs, encodeClassId(id), h);
        if (JS_IsException(f))
        {
            unpin(h);
            throw ctx.takeException();
        }
        return Value.adopt(ctx, f);
    }

    ref ClassBuilder method(scope const(char)[] n, int nargs, MethodFn!T fn) return @safe
    {
        proto[n] = closure(n, nargs, fn, &methodTrampD!T);
        return this;
    }

    /// Accessor property; pass `null` as setter for read-only.
    ref ClassBuilder property(scope const(char)[] n, GetterFn!T getter, SetterFn!T setter = null) return @safe
    {
        auto g = closure(n, 0, getter, &getterTrampD!T);
        auto s = setter !is null ? closure(n, 1, setter, &setterTrampD!T) : ctx.undefined();
        defineAccessor(n, g, s);
        return this;
    }

    /// Creates the constructor function; optionally defines it as a global.
    JSClass!T build(scope const(char)[] globalName = null) @safe
    {
        return finish(closure(name, 0, ctorFn, &ctorTrampD!T), globalName);
    }
}

/// `name` must stay valid until `build()` (string literals and `string`s always do).
ClassBuilder!T defineClass(T)(Context ctx, const(char)[] name, CtorFn!T ctor = null) @safe
    if (is(T == class))
{
    return ClassBuilder!T(ctx, name, ctor);
}

/// A class backed by a D struct living in QuickJS memory (see the module documentation).
ClassBuilder!T defineClass(T)(Context ctx, const(char)[] name) @safe
    if (is(T == struct))
{
    return ClassBuilder!T(ctx, name, null);
}
