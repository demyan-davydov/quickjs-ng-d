/// Compile-time binding of D functions to JavaScript (`newFunction!fn`, `method!fn`, ...).
///
/// The function is a template argument, so the C trampoline is generated per function and
/// needs no runtime state: no holder object, no GC closure, no GC root. Such functions must
/// not capture local state (use a delegate with the runtime `newFunction` for that).
///
/// Two accepted shapes:
///  * raw:   `Value fn(Context ctx, Value thisVal, scope Value[] args)` (methods:
///           `Value fn(Context ctx, T self, scope Value[] args)`), exactly like the delegate API;
///  * typed: any parameter list, optionally starting with `Context` (and, for methods, then the
///           receiver `T self`); the remaining parameters are the JS arguments, converted with
///           `Value.to!P` (a `Value` parameter receives the argument as is; a missing argument
///           is `undefined`; a `JSStringRef` parameter receives the string without copying it).
///           The result goes through `Context.make` (`void` => `undefined`).
module quickjs_ng.native;

import quickjs_ng.c_api;
import quickjs_ng.context;
import quickjs_ng.value;
import std.meta : staticMap;
import core.lifetime : move;
import std.traits : isIntegral, isFloatingPoint;
import std.traits : Parameters, ParameterStorageClass, ParameterStorageClassTuple, ReturnType, Unqual;

package:

/// Raw shape of a free function.
enum isRawFunction(alias fn) = Parameters!fn.length == 3
    && is(Parameters!fn[0] == Context) && is(Parameters!fn[1] == Value)
    && is(Parameters!fn[2] == Value[]) && is(ReturnType!fn == Value);

/// Raw shape of a method of class `T` (for a struct `T`: `ref T self`).
enum isRawMethod(alias fn, T) = Parameters!fn.length == 3
    && is(Parameters!fn[0] == Context) && is(Unqual!(Parameters!fn[1]) == T)
    && is(Parameters!fn[2] == Value[]) && is(ReturnType!fn == Value);

/// For a struct-backed class the receiver must be taken by `ref`: a copy would be modified.
template checkStructSelf(alias fn, T)
{
    static if (is(T == struct))
    {
        enum selfIndex = takesContext!fn ? 1 : 0;
        static assert(Parameters!fn.length > selfIndex
            && (ParameterStorageClassTuple!fn[selfIndex] & ParameterStorageClass.ref_),
            "quickjs: `" ~ __traits(identifier, fn) ~ "` must take the receiver as `ref "
            ~ T.stringof ~ "` (or `ref const`)");
    }
    enum checkStructSelf = true;
}

/// Raw shape of a constructor of class `T`.
enum isRawCtor(alias fn, T) = Parameters!fn.length == 2
    && is(Parameters!fn[0] == Context) && is(Parameters!fn[1] == Value[]) && is(ReturnType!fn : T);

private enum takesContext(alias fn) = Parameters!fn.length > 0 && is(Parameters!fn[0] == Context);

/// Number of JS-visible parameters of a typed function (`selfParams` = 1 for methods).
template jsArity(alias fn, size_t selfParams)
{
    enum jsArity = cast(int) (Parameters!fn.length - (takesContext!fn ? 1 : 0) - selfParams);
}

/// Default JS `length` of a bound free function / method of `T` / constructor of `T`:
/// 0 for the raw shapes, the number of JS-visible parameters for typed ones.
enum functionArity(alias fn) = isRawFunction!fn ? 0 : jsArity!(fn, 0);
/// ditto
enum methodArity(alias fn, T) = isRawMethod!(fn, T) ? 0 : jsArity!(fn, 1);
/// ditto
enum ctorArity(alias fn, T) = isRawCtor!(fn, T) ? 0 : jsArity!(fn, 0);

private P argAs(P)(ref Context ctx, JSValue raw)
{
    static if (is(P == JSStringRef))
        return JSStringRef.convert(ctx, raw); // borrowed UTF-8, no D copy
    else static if (is(P == bool) || isIntegral!P || isFloatingPoint!P)
    {
        // straight from the raw argument: no Value, no refcount traffic
        P r;
        if (!rawTo(ctx.handle, raw, r))
            throw ctx.takeException();
        return r;
    }
    else
    {
        auto v = Value.borrow(ctx, raw);
        static if (is(P == Value))
            return v;
        else
            return v.to!P;
    }
}

/// Calls a typed `fn` with arguments converted from `argv`; `self` is the receiver (0 or 1 value).
auto invokeTyped(alias fn, Self...)(ref Context ctx, int argc, JSValue* argv, auto ref Self self)
{
    alias P = Parameters!fn;
    enum first = (takesContext!fn ? 1 : 0) + Self.length;
    alias JSP = staticMap!(Unqual, P[first .. $]); // `ref const JSStringRef` => mutable local
    JSP vals;
    static foreach (i; 0 .. JSP.length)
        vals[i] = argAs!(JSP[i])(ctx, i < argc ? argv[i] : JS_UNDEFINED);
    static if (takesContext!fn)
        return fn(ctx, self, vals);
    else
        return fn(self, vals);
}

/// `invokeTyped` plus conversion of the result to a `Value` (empty `Value` => `undefined`).
Value invokeToJS(alias fn, Self...)(ref Context ctx, int argc, JSValue* argv, auto ref Self self)
{
    static if (is(ReturnType!fn == void))
    {
        invokeTyped!fn(ctx, argc, argv, self);
        return Value.init;
    }
    else static if (is(ReturnType!fn == Value))
        return invokeTyped!fn(ctx, argc, argv, self);
    else
        return ctx.make(invokeTyped!fn(ctx, argc, argv, self));
}

/// Class ids are 16-bit in QuickJS; the C function `magic` is int16: store the bits as is.
int encodeClassId(JSClassID id) nothrow @nogc @safe
{
    assert(id <= ushort.max);
    return cast(short) cast(ushort) id;
}

JSClassID decodeClassId(int magic) nothrow @nogc @safe
{
    return cast(ushort) cast(short) magic;
}

extern (C) nothrow:

/// Trampoline of a free function bound by `newFunction!fn`.
JSValue fnTramp(alias fn)(JSContext* raw, JSValue thisVal, int argc, JSValue* argv)
{
    return guarded(raw, (ref Context ctx) {
        static if (isRawFunction!fn)
        {
            auto self = Value.borrow(ctx, thisVal);
            auto args = ArgBuf(ctx, argc, argv);
            return fn(move(ctx), move(self), args.slice); // moved, not copied: ctx is unused after
        }
        else
            return invokeToJS!fn(ctx, argc, argv);
    });
}
