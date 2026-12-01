/// User-defined JavaScript classes backed by D class instances.
///
/// Ownership: the JS object owns the D object. While the JS object is alive the D object is
/// registered as a GC root; when QuickJS finalizes the JS object the root is removed and the
/// D GC may reclaim the instance. D instances must not hold `Value`/`Context` of the same
/// context (cycle invisible to QuickJS) - use the `Context` argument of callbacks instead.
module quickjs_ng.jsclass;

import quickjs_ng.c_api;
import quickjs_ng.context;
import quickjs_ng.exception;
import quickjs_ng.value;
import quickjs_ng.util;
import quickjs_ng.native;
import core.memory : GC;

/// `args` is valid only during the call (see `NativeFunction`).
alias CtorFn(T) = T delegate(Context ctx, scope Value[] args);
alias MethodFn(T) = Value delegate(Context ctx, T self, scope Value[] args);
alias GetterFn(T) = Value delegate(Context ctx, T self);
alias SetterFn(T) = void delegate(Context ctx, T self, Value value);

private final class Holder(T)
{
    JSClassID id;
    CtorFn!T ctor;
    MethodFn!T method;
    GetterFn!T getter;
    SetterFn!T setter;
}

/// Handle for a registered class. Valid for the runtime it was registered in.
struct JSClass(T)
{
    JSClassID id;
    Value constructor;
    Value prototype;

    /// Creates a JS object that owns `obj`.
    Value wrap(Context ctx, T obj) @trusted
    {
        auto proto = JS_GetClassProto(ctx.handle, id);
        auto o = JS_NewObjectProtoClass(ctx.handle, proto, id);
        JS_FreeValue(ctx.handle, proto);
        auto v = ctx.checked(o);
        attach(v.raw, obj);
        return v;
    }

    /// Returns the D object or null if `v` is not an instance of this class.
    T tryUnwrap(Value v) nothrow @nogc @trusted // JS_GetOpaque checks the class id
    {
        return cast(T) JS_GetOpaque(v.raw, id);
    }

    /// Returns the D object or throws a JS-style TypeError.
    T unwrap(Value v) @safe
    {
        auto t = tryUnwrap(v);
        if (t is null)
            throw new JSException("object is not an instance of the expected class", "TypeError");
        return t;
    }
}

private void attach(T)(JSValue jsobj, T obj) nothrow @nogc
{
    GC.addRoot(cast(void*) obj);
    JS_SetOpaque(jsobj, cast(void*) obj);
}

/// Creates the JS object for a constructor call (honours `new.target`, so JS subclasses work).
private Value newInstance(T)(ref Context ctx, JSContext* raw, JSValue newTarget, JSClassID id, T obj)
{
    JSValue proto = JS_GetPropertyStr(raw, newTarget, "prototype");
    if (!JS_IsObject(proto))
    {
        JS_FreeValue(raw, proto);
        proto = JS_GetClassProto(raw, id);
    }
    JSValue o = JS_NewObjectProtoClass(raw, proto, id);
    JS_FreeValue(raw, proto);
    auto v = ctx.checked(o);
    attach(v.raw, obj);
    return v;
}

private extern (C) nothrow
{
    void classFinalizer(JSRuntime* rt, JSValue val)
    {
        JSClassID cid;
        void* p = JS_GetAnyOpaque(val, &cid);
        if (p !is null)
            GC.removeRoot(p);
    }

    void holderFinalizer(void* opaque)
    {
        GC.removeRoot(opaque);
    }

    JSValue ctorTramp(T)(JSContext* raw, JSValue newTarget, int argc, JSValue* argv, int magic, void* opaque)
    {
        auto h = cast(Holder!T) opaque;
        return guarded(raw, (Context ctx) {
            if (!JS_IsFunction(raw, newTarget))
                throw new JSException("class constructor cannot be invoked without 'new'", "TypeError");
            if (h.ctor is null)
                throw new JSException("this class cannot be constructed from JS", "TypeError");
            auto args = ArgBuf(ctx, argc, argv);
            T obj = h.ctor(ctx, args.slice);
            return newInstance(ctx, raw, newTarget, h.id, obj);
        });
    }

    // ---- compile-time bound trampolines: the class id travels in `magic`, no opaque state ----

    JSValue ctorTrampA(T, alias fn)(JSContext* raw, JSValue newTarget, int argc, JSValue* argv, int magic)
    {
        // JS_CFUNC_constructor_magic: QuickJS itself rejects calls without `new`
        return guarded(raw, (Context ctx) {
            static if (isRawCtor!(fn, T))
            {
                auto args = ArgBuf(ctx, argc, argv);
                T obj = fn(ctx, args.slice);
            }
            else
                T obj = invokeTyped!fn(ctx, argc, argv);
            return newInstance(ctx, raw, newTarget, decodeClassId(magic), obj);
        });
    }

    JSValue methodTrampA(T, alias fn)(JSContext* raw, JSValue thisVal, int argc, JSValue* argv, int magic)
    {
        void* p = JS_GetOpaque2(raw, thisVal, decodeClassId(magic)); // TypeError on mismatch
        if (p is null)
            return JS_EXCEPTION;
        return guarded(raw, (Context ctx) {
            static if (isRawMethod!(fn, T))
            {
                auto args = ArgBuf(ctx, argc, argv);
                return fn(ctx, cast(T) p, args.slice);
            }
            else
                return invokeToJS!fn(ctx, argc, argv, cast(T) p);
        });
    }


    JSValue methodTramp(T)(JSContext* raw, JSValue thisVal, int argc, JSValue* argv, int magic, void* opaque)
    {
        auto h = cast(Holder!T) opaque;
        void* p = JS_GetOpaque2(raw, thisVal, h.id); // throws TypeError itself on mismatch
        if (p is null)
            return JS_EXCEPTION;
        return guarded(raw, (Context ctx) {
            auto args = ArgBuf(ctx, argc, argv);
            return h.method(ctx, cast(T) p, args.slice);
        });
    }

    JSValue getterTramp(T)(JSContext* raw, JSValue thisVal, int argc, JSValue* argv, int magic, void* opaque)
    {
        auto h = cast(Holder!T) opaque;
        void* p = JS_GetOpaque2(raw, thisVal, h.id);
        if (p is null)
            return JS_EXCEPTION;
        return guarded(raw, (Context ctx) => h.getter(ctx, cast(T) p));
    }

    JSValue setterTramp(T)(JSContext* raw, JSValue thisVal, int argc, JSValue* argv, int magic, void* opaque)
    {
        auto h = cast(Holder!T) opaque;
        void* p = JS_GetOpaque2(raw, thisVal, h.id);
        if (p is null)
            return JS_EXCEPTION;
        return guarded(raw, (Context ctx) {
            h.setter(ctx, cast(T) p, argc > 0 ? Value.borrow(ctx, argv[0]) : ctx.undefined());
            return Value.init;
        });
    }
}

/// Fluent builder: `ctx.defineClass!Point("Point", ctor).method(...).property(...).build("Point")`.
/// A plain struct (no GC allocation); use it as a temporary chain or as a local variable.
struct ClassBuilder(T) if (is(T == class))
{
    private Context ctx;
    private const(char)[] name;
    private JSClassID id;
    private Value proto;
    private CtorFn!T ctorFn;

    @disable this(this);

    this(Context c, const(char)[] className, CtorFn!T ctor) @trusted
    {
        ctx = c;
        name = className;
        ctorFn = ctor;
        JS_NewClassID(ctx.runtime.handle, &id);
        auto cname = CStr!128(name); // JS_NewClass copies it into an atom
        JSClassDef def;
        def.class_name = cname.ptr;
        def.finalizer = &classFinalizer;
        if (JS_NewClass(ctx.runtime.handle, id, &def) < 0)
            throw ctx.takeException();
        proto = ctx.newObject();
        // the context keeps its own reference to the prototype
        JS_SetClassProto(ctx.handle, id, JS_DupValue(ctx.handle, proto.raw));
    }

    private Value closure(scope const(char)[] n, int nargs, Holder!T h, JSCClosure fn) @trusted
    {
        GC.addRoot(cast(void*) h);
        auto zn = CStr!128(n);
        auto f = JS_NewCClosure(ctx.handle, fn, zn.ptr, &holderFinalizer, nargs, 0, cast(void*) h);
        if (JS_IsException(f))
        {
            GC.removeRoot(cast(void*) h);
            throw ctx.takeException();
        }
        return Value.adopt(ctx, f);
    }

    private Value cfunc(scope const(char)[] n, int nargs, JSCFunctionMagic f,
        JSCFunctionEnum cproto = JSCFunctionEnum.JS_CFUNC_generic_magic) @trusted
    {
        auto zn = CStr!128(n);
        return ctx.checked(JS_NewCFunctionMagic(ctx.handle, f, zn.ptr, nargs, cproto, encodeClassId(id)));
    }

    /// Method bound at compile time (no GC allocation): raw
    /// `Value fn(Context, T self, scope Value[] args)` or typed, e.g. `double fn(T self, double k)`
    /// (an optional leading `Context` is allowed). See `quickjs_ng.native`.
    ref ClassBuilder method(alias fn)(scope const(char)[] n,
        int nargs = defaultArity!(fn, 1, isRawMethod!(fn, T))) return @safe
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

    ref ClassBuilder method(scope const(char)[] n, int nargs, MethodFn!T fn) return @safe
    {
        auto h = new Holder!T;
        h.id = id;
        h.method = fn;
        proto[n] = closure(n, nargs, h, &methodTramp!T);
        return this;
    }

    /// Accessor property; pass `null` as setter for read-only.
    ref ClassBuilder property(scope const(char)[] n, GetterFn!T getter, SetterFn!T setter = null) return @trusted
    {
        auto gh = new Holder!T;
        gh.id = id;
        gh.getter = getter;
        auto g = closure(n, 0, gh, &getterTramp!T);
        Value s;
        if (setter !is null)
        {
            auto sh = new Holder!T;
            sh.id = id;
            sh.setter = setter;
            s = closure(n, 1, sh, &setterTramp!T);
        }
        else
            s = ctx.undefined();
        defineAccessor(n, g, s);
        return this;
    }

    /// Creates the constructor function; optionally defines it as a global.
    JSClass!T build(scope const(char)[] globalName = null) @trusted
    {
        auto h = new Holder!T;
        h.id = id;
        h.ctor = ctorFn;
        return finish(closure(name, 0, h, &ctorTramp!T), globalName);
    }

    /// Like `build`, with the constructor bound at compile time (no GC allocation): raw
    /// `T fn(Context, scope Value[] args)` or typed, e.g. `T fn(double x, double y)`.
    /// The `defineClass` delegate constructor, if any, is ignored.
    JSClass!T build(alias ctor)(scope const(char)[] globalName = null) @safe
    {
        return finish(cfunc(name, defaultArity!(ctor, 0, isRawCtor!(ctor, T)), &ctorTrampA!(T, ctor),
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
}

/// `name` must stay valid until `build()` (string literals and `string`s always do).
ClassBuilder!T defineClass(T)(Context ctx, const(char)[] name, CtorFn!T ctor = null) @safe
{
    return ClassBuilder!T(ctx, name, ctor);
}
