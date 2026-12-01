/// High-level `Context`.
///
/// Ownership: `Context` is a counted handle (JS_DupContext / JS_FreeContext) and also holds
/// a `Runtime` copy. `Value`s hold a `Context` copy, so contexts outlive their values and
/// runtimes outlive their contexts - destruction order can never be wrong.
module quickjs_ng.context;

import quickjs_ng.c_api;
import quickjs_ng.exception;
import quickjs_ng.runtime;
import quickjs_ng.value;
import quickjs_ng.util;
import quickjs_ng.native;
import core.stdc.stdlib : calloc, free;
import core.exception : onOutOfMemoryError;
import std.traits : isIntegral, isFloatingPoint, isSomeString, isArray;

/// Signature of D functions callable from JavaScript.
/// `args` is valid only during the call (it lives on the native stack): copy the elements
/// you want to keep (`Value v = args[0];`), never the slice itself.
alias NativeFunction = Value delegate(Context ctx, Value thisVal, scope Value[] args);

struct Context
{
    private JSContext* c;
    private Runtime rt;

    /// Creates a context in `runtime`; empty (`!ctx`) if QuickJS fails (out of memory).
    package static Context tryCreate(ref Runtime runtime) nothrow @nogc @trusted
    {
        Context x;
        x.c = JS_NewContext(runtime.handle);
        if (x.c !is null)
            x.rt = runtime;
        return x;
    }

    /// Wraps a raw context (counted: dups it). For native callbacks.
    package static Context fromRaw(JSContext* raw) nothrow @nogc
    {
        Context x;
        x.c = JS_DupContext(raw);
        x.rt = Runtime.fromRaw(JS_GetRuntime(raw));
        return x;
    }

    this(ref return scope Context rhs) nothrow @nogc @trusted
    {
        c = rhs.c ? JS_DupContext(rhs.c) : null;
        rt = rhs.rt;
    }

    ~this() nothrow @nogc @trusted
    {
        if (c !is null)
            JS_FreeContext(c);
        c = null;
    }

    bool opCast(T : bool)() const nothrow @nogc @safe { return c !is null; }

    /// Raw handle (borrowed).
    @property JSContext* handle() nothrow @nogc @safe { return c; }
    @property Runtime runtime() nothrow @nogc @safe { return rt; }

    // ---- evaluation ----
    //
    // Every operation has a `try*` form that neither throws nor allocates GC memory: on failure
    // it returns a Value with `isException` set and the JS exception pending in this context.
    // The plain forms are `rethrown(try*(...))`: they throw that exception as a `JSException`.

    /// Evaluates a script without throwing: an exception Value on failure.
    Value tryEval(scope const(char)[] code, scope const(char)[] filename = "<eval>",
        int flags = JS_EVAL_TYPE_GLOBAL) nothrow @nogc @trusted
    {
        // JS_Eval needs a NUL-terminated buffer: inline for short code, malloc otherwise.
        auto buf = CStr!1024(code);
        auto fn = CStr!256(filename);
        return Value.adopt(this, JS_Eval(c, buf.ptr, code.length, fn.ptr, flags));
    }

    /// Evaluates a script. Throws `JSException` on a JS exception.
    Value eval(scope const(char)[] code, scope const(char)[] filename = "<eval>",
        int flags = JS_EVAL_TYPE_GLOBAL) @safe
    {
        return rethrown(tryEval(code, filename, flags));
    }

    /// Evaluates ES module code without throwing (returns the completion promise/value).
    Value tryEvalModule(scope const(char)[] code, scope const(char)[] filename = "<module>") nothrow @nogc @safe
    {
        return tryEval(code, filename, JS_EVAL_TYPE_MODULE);
    }

    /// Evaluates ES module code (returns the module's completion promise/value).
    Value evalModule(scope const(char)[] code, scope const(char)[] filename = "<module>") @safe
    {
        return eval(code, filename, JS_EVAL_TYPE_MODULE);
    }

    Value tryParseJSON(scope const(char)[] json, scope const(char)[] filename = "<json>") nothrow @nogc @trusted
    {
        auto buf = CStr!1024(json);
        auto fn = CStr!256(filename);
        return Value.adopt(this, JS_ParseJSON(c, buf.ptr, json.length, fn.ptr));
    }

    Value parseJSON(scope const(char)[] json, scope const(char)[] filename = "<json>") @safe
    {
        return rethrown(tryParseJSON(json, filename));
    }

    // ---- value construction ----

    Value globalObject() nothrow @nogc @trusted { return Value.adopt(this, JS_GetGlobalObject(c)); }
    Value tryNewObject() nothrow @nogc @trusted { return Value.adopt(this, JS_NewObject(c)); }
    Value tryNewArray() nothrow @nogc @trusted { return Value.adopt(this, JS_NewArray(c)); }
    Value newObject() @safe { return rethrown(tryNewObject()); }
    Value newArray() @safe { return rethrown(tryNewArray()); }
    Value undefined() nothrow @nogc @trusted { return Value.adopt(this, JS_UNDEFINED); }
    Value null_() nothrow @nogc @trusted { return Value.adopt(this, JS_NULL); }

    /// `make` without throwing: an exception Value on failure (a `Value` argument is returned
    /// as is, so an exception/empty Value passes through). `nothrow @nogc` for scalars, UTF-8
    /// strings, Values and arrays of those.
    Value tryMake(T)(auto ref T x) @trusted
    {
        static if (is(T == Value))
            return x; // copy => dup
        else static if (is(T == typeof(null)))
            return null_();
        else static if (is(T == bool))
            return Value.adopt(this, JS_NewBool(c, x));
        else static if (isIntegral!T)
        {
            static if (T.sizeof <= 4 && __traits(isUnsigned, T) == false)
                return Value.adopt(this, JS_NewInt32(c, x));
            else static if (__traits(isUnsigned, T))
                return Value.adopt(this, JS_NewUint64(c, x));
            else
                return Value.adopt(this, JS_NewInt64(c, x));
        }
        else static if (isFloatingPoint!T)
            return Value.adopt(this, JS_NewFloat64(c, x));
        else static if (isSomeString!T)
        {
            static if (is(immutable typeof(x[0]) == immutable char))
                return Value.adopt(this, JS_NewStringLen(c, x.ptr, x.length)); // UTF-8: no copy
            else
            {
                import std.conv : to;
                string s = x.to!string;
                return Value.adopt(this, JS_NewStringLen(c, s.ptr, s.length));
            }
        }
        else static if (isArray!T)
        {
            auto arr = tryNewArray();
            if (arr.isException)
                return arr;
            foreach (i, ref e; x)
            {
                auto v = tryMake(e);
                if (!v.isValid || v.isException)
                    return v;
                if (JS_SetPropertyUint32(c, arr.raw, cast(uint) i, v.take()) < 0)
                    return Value.adopt(this, JS_EXCEPTION);
            }
            return arr;
        }
        else
            static assert(false, "quickjs: cannot convert " ~ T.stringof ~ " to a JS value");
    }

    /// Converts a D value: bool, integers, floating point, strings, `Value`, arrays of those,
    /// `typeof(null)`. Throws `JSException` on failure (and for an empty or exception Value).
    Value make(T)(auto ref T x) @safe
    {
        return rethrown(tryMake(x));
    }

    /// Creates a JS function backed by a D delegate.
    /// D exceptions thrown by `fn` become JS exceptions (`JSException` keeps its error class;
    /// others become plain Errors). Do not let the delegate capture a `Context`/`Value`
    /// of this same context: that creates a reference cycle QuickJS cannot see (leak).
    Value newFunction(scope const(char)[] name, int nargs, NativeFunction fn) @trusted
    {
        import core.memory : GC;
        auto h = new Holder(fn);
        GC.addRoot(cast(void*) h); // keep delegate context alive while JS owns the closure
        auto zname = CStr!128(name);
        auto f = JS_NewCClosure(c, &closureTrampoline, zname.ptr, &closureFinalizer,
            nargs, 0, cast(void*) h);
        if (JS_IsException(f))
        {
            GC.removeRoot(cast(void*) h);
            throw takeException();
        }
        return Value.adopt(this, f);
    }

    /// Creates a JS function bound to `fn` at compile time: no GC allocation, no runtime state.
    /// `fn` is a function (not a capturing delegate) of either shape described in
    /// `quickjs_ng.native`: raw `Value fn(Context, Value thisVal, scope Value[] args)` or typed,
    /// e.g. `int add(int a, int b)`. `nargs` (the JS `length`) defaults to the typed arity.
    Value newFunction(alias fn)(scope const(char)[] name,
        int nargs = defaultArity!(fn, 0, isRawFunction!fn)) @safe
    {
        return rethrown(tryNewFunction!fn(name, nargs));
    }

    /// `newFunction!fn` without throwing or allocating: an exception Value on failure.
    Value tryNewFunction(alias fn)(scope const(char)[] name,
        int nargs = defaultArity!(fn, 0, isRawFunction!fn)) nothrow @nogc @trusted
    {
        auto zname = CStr!128(name);
        return Value.adopt(this, JS_NewCFunction2(c, &fnTramp!fn, zname.ptr, nargs,
            JSCFunctionEnum.JS_CFUNC_generic, 0));
    }

    /// Defines a global function bound at compile time (see `newFunction!fn`).
    void setGlobalFunction(alias fn)(scope const(char)[] name,
        int nargs = defaultArity!(fn, 0, isRawFunction!fn)) @safe
    {
        auto g = globalObject();
        g[name] = newFunction!fn(name, nargs);
    }

    /// Defines a global function.
    void setGlobalFunction(scope const(char)[] name, int nargs, NativeFunction fn) @safe
    {
        auto g = globalObject();
        g[name] = newFunction(name, nargs, fn);
    }

    // ---- exceptions ----

    /// Removes the pending JS exception from the context and returns it as a D exception.
    JSException takeException() @trusted { return makeException(c); }

    /// Whether a JS exception is pending (e.g. after a failed `try*` operation).
    bool hasException() nothrow @nogc @trusted { return c !is null && JS_HasException(c); }

    /// Removes the pending JS exception and returns the thrown JS value (empty if none).
    /// The nothrow/@nogc counterpart of `takeException`.
    Value takeExceptionValue() nothrow @nogc @trusted
    {
        if (!hasException())
            return Value.init;
        return Value.adopt(this, JS_GetException(c));
    }

    /// Throws a JS error in this context without throwing in D and returns the exception Value:
    /// `return ctx.throwError("bad input", "TypeError");` from a native callback raises it in JS.
    /// `name`: "TypeError", "RangeError", "SyntaxError", "ReferenceError", otherwise a plain Error.
    Value throwError(scope const(char)[] message, scope const(char)[] name = "Error") nothrow @nogc @trusted
    {
        return Value.adopt(this, throwJS(c, name, message));
    }

    /// Takes ownership of `v`; throws if it is `JS_EXCEPTION`.
    package Value checked(JSValue v) @trusted
    {
        return rethrown(Value.adopt(this, v));
    }
}

// ---- native function plumbing ----

private final class Holder
{
    NativeFunction fn;
    this(NativeFunction f) { fn = f; }
}

package extern (C) nothrow:

JSValue closureTrampoline(JSContext* raw, JSValue thisVal, int argc, JSValue* argv, int magic, void* opaque)
{
    auto h = cast(Holder) opaque;
    try
    {
        auto ctx = Context.fromRaw(raw);
        auto self = Value.borrow(ctx, thisVal);
        auto args = ArgBuf(ctx, argc, argv);
        Value r = h.fn(ctx, self, args.slice);
        if (!r.isValid)
            return JS_UNDEFINED;
        return r.take();
    }
    catch (JSException e)
        return throwJS(raw, e.jsName, e.msg);
    catch (Exception e)
        return throwJS(raw, "", e.msg);
    catch (Throwable e)
        fatalError(e);
}

void closureFinalizer(void* opaque)
{
    import core.memory : GC;
    GC.removeRoot(opaque);
}

JSValue throwJS(JSContext* raw, scope const(char)[] name, scope const(char)[] msg) @nogc
{
    // "%.*s" takes the D slice as is: no NUL-terminated copy needed.
    const int n = cast(int) msg.length;
    auto m = msg.ptr;
    switch (name)
    {
        case "TypeError": return JS_ThrowTypeError(raw, "%.*s", n, m);
        case "RangeError": return JS_ThrowRangeError(raw, "%.*s", n, m);
        case "SyntaxError": return JS_ThrowSyntaxError(raw, "%.*s", n, m);
        case "ReferenceError": return JS_ThrowReferenceError(raw, "%.*s", n, m);
        default: return JS_ThrowPlainError(raw, "%.*s", n, m);
    }
}

// ---- exception extraction (raw level) ----
package extern (D):

/// Converts a JS value to a D string without throwing; clears any exception it causes.
string rawToString(JSContext* c, JSValue v) nothrow
{
    size_t len;
    const(char)* s = JS_ToCStringLen(c, &len, v);
    if (s is null)
    {
        JS_FreeValue(c, JS_GetException(c));
        return "";
    }
    string r = s[0 .. len].idup;
    JS_FreeCString(c, s);
    return r;
}

string rawPropString(JSContext* c, JSValue obj, const(char)* prop) nothrow
{
    JSValue v = JS_GetPropertyStr(c, obj, prop);
    scope (exit) JS_FreeValue(c, v);
    if (JS_IsException(v))
    {
        JS_FreeValue(c, JS_GetException(c));
        return "";
    }
    return JS_IsUndefined(v) ? "" : rawToString(c, v);
}

/// Pops the pending exception of `c` and converts it.
JSException makeException(JSContext* c) nothrow
{
    JSValue ex = JS_GetException(c);
    scope (exit) JS_FreeValue(c, ex);
    return exceptionFromValue(c, ex);
}

/// Converts a (borrowed) thrown JS value into a D exception.
JSException exceptionFromValue(JSContext* c, JSValue ex) nothrow
{
    string name, msg, stack;
    if (JS_IsError(ex))
    {
        name = rawPropString(c, ex, "name");
        msg = rawPropString(c, ex, "message");
        stack = rawPropString(c, ex, "stack");
    }
    else
        msg = rawToString(c, ex);
    try
        return new JSException(msg, name, stack);
    catch (Throwable)
        assert(0, "out of memory creating JSException");
}

/// Runs `body` with a counted Context for native callbacks; converts every D Throwable into a
/// pending JS exception. Returns the owned JSValue result (JS_UNDEFINED for an empty Value).
JSValue guarded(JSContext* raw, scope Value delegate(Context ctx) body) nothrow
{
    try
    {
        auto ctx = Context.fromRaw(raw);
        Value r = body(ctx);
        return r.isValid ? r.take() : JS_UNDEFINED;
    }
    catch (JSException e)
        return throwJS(raw, e.jsName, e.msg);
    catch (Exception e)
        return throwJS(raw, "", e.msg);
    catch (Throwable e)
        fatalError(e);
}

/// Arguments of a native call as owned `Value`s, without GC allocation: up to 8 live inline
/// (on the caller's stack), more go to malloc memory. `slice` is valid while the ArgBuf lives.
struct ArgBuf
{
    private Value[8] small;
    private Value* heap;
    private size_t n;

    @disable this(this);

    this(ref Context ctx, int argc, JSValue* argv) nothrow @nogc @trusted
    {
        n = argc > 0 ? argc : 0;
        if (n > small.length)
        {
            // zeroed memory == empty Values, so assigning into it is safe
            heap = cast(Value*) calloc(n, Value.sizeof);
            if (heap is null)
                onOutOfMemoryError();
        }
        auto s = slice();
        foreach (i; 0 .. n)
            s[i] = Value.borrow(ctx, argv[i]);
    }

    ~this() nothrow @nogc @trusted
    {
        if (heap !is null)
        {
            foreach (ref v; heap[0 .. n])
                destroy!false(v);
            free(heap);
        }
    }

    Value[] slice() return nothrow @nogc @trusted
    {
        return heap !is null ? heap[0 .. n] : small[0 .. n];
    }
}
