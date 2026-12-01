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
import core.stdc.stdlib : malloc, free;
import core.lifetime : move, moveEmplace;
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
        if (!runtime)
            return x;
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
    // On an empty Context the try* forms return an empty Value and the plain forms throw.

    /// Evaluates a script without throwing: an exception Value on failure.
    Value tryEval(scope const(char)[] code, scope const(char)[] filename = "<eval>",
        int flags = JS_EVAL_TYPE_GLOBAL) nothrow @nogc @trusted
    {
        if (c is null)
            return Value.init;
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
        if (c is null)
            return Value.init;
        auto buf = CStr!1024(json);
        auto fn = CStr!256(filename);
        return Value.adopt(this, JS_ParseJSON(c, buf.ptr, json.length, fn.ptr));
    }

    Value parseJSON(scope const(char)[] json, scope const(char)[] filename = "<json>") @safe
    {
        return rethrown(tryParseJSON(json, filename));
    }

    // ---- value construction ----

    Value globalObject() nothrow @nogc @trusted { return c ? Value.adopt(this, JS_GetGlobalObject(c)) : Value.init; }
    Value tryNewObject() nothrow @nogc @trusted { return c ? Value.adopt(this, JS_NewObject(c)) : Value.init; }
    Value tryNewArray() nothrow @nogc @trusted { return c ? Value.adopt(this, JS_NewArray(c)) : Value.init; }
    Value newObject() @safe { return rethrown(tryNewObject()); }
    Value newArray() @safe { return rethrown(tryNewArray()); }
    Value undefined() nothrow @nogc @trusted { return Value.adopt(this, JS_UNDEFINED); }
    Value null_() nothrow @nogc @trusted { return Value.adopt(this, JS_NULL); }

    /// `make` without throwing: an exception Value on failure (a `Value` argument is returned
    /// as is, so an exception/empty Value passes through). `nothrow @nogc` for scalars, UTF-8
    /// strings, Values and arrays of those.
    Value tryMake(T)(auto ref T x) @trusted
    {
        if (c is null)
            return Value.init;
        static if (is(T == Value))
        {
            // A value of another runtime must never reach this one's C API (memory corruption);
            // other contexts of the same runtime are fine.
            if (x.isValid && !x.isException && !sameRuntime(x.contextHandle, c))
                return throwError("the value belongs to another QuickJS runtime", "TypeError");
            return x; // copy => dup
        }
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
                if (JS_SetPropertyInt64(c, arr.raw, cast(long) i, v.take()) < 0)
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
        if (c is null)
            return rethrown(Value.init);
        void* h = pin(fn); // keeps the delegate's context alive while JS owns the closure
        auto zname = CStr!128(name);
        auto f = JS_NewCClosure(c, &closureTrampoline, zname.ptr, &closureFinalizer, nargs, 0, h);
        if (JS_IsException(f))
        {
            unpin(h);
            throw takeException();
        }
        return Value.adopt(this, f);
    }

    /// Creates a JS function bound to `fn` at compile time: no GC allocation, no runtime state.
    /// `fn` is a function (not a capturing delegate) of either shape described in
    /// `quickjs_ng.native`: raw `Value fn(Context, Value thisVal, scope Value[] args)` or typed,
    /// e.g. `int add(int a, int b)`. `nargs` (the JS `length`) defaults to the typed arity.
    Value newFunction(alias fn)(scope const(char)[] name, int nargs = functionArity!fn) @safe
    {
        return rethrown(tryNewFunction!fn(name, nargs));
    }

    /// `newFunction!fn` without throwing or allocating: an exception Value on failure.
    Value tryNewFunction(alias fn)(scope const(char)[] name, int nargs = functionArity!fn) nothrow @nogc @trusted
    {
        if (c is null)
            return Value.init;
        auto zname = CStr!128(name);
        return Value.adopt(this, JS_NewCFunction2(c, &fnTramp!fn, zname.ptr, nargs,
            JSCFunctionEnum.JS_CFUNC_generic, 0));
    }

    /// Defines a global function bound at compile time (see `newFunction!fn`).
    void setGlobalFunction(alias fn)(scope const(char)[] name, int nargs = functionArity!fn) @safe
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

    /// Interns `name` as an `Atom` for repeated property access, without throwing or allocating;
    /// not `isValid` on failure (out of memory: exception pending) or on an empty Context.
    Atom tryAtom(scope const(char)[] name) nothrow @nogc @trusted
    {
        if (c is null)
            return Atom.init;
        return Atom.adopt(this, JS_NewAtomLen(c, name.ptr, name.length));
    }

    /// Interns `name` as an `Atom` for repeated property access. Throws on failure.
    Atom atom(scope const(char)[] name) @trusted
    {
        auto a = tryAtom(name);
        if (!a.isValid)
            throw takeException();
        return a;
    }

    /// Throws a JS error in this context without throwing in D and returns the exception Value:
    /// `return ctx.throwError("bad input", "TypeError");` from a native callback raises it in JS.
    /// `name`: "TypeError", "RangeError", "SyntaxError", "ReferenceError", otherwise a plain Error.
    Value throwError(scope const(char)[] message, scope const(char)[] name = "Error") nothrow @nogc @trusted
    {
        return c ? Value.adopt(this, throwJS(c, name, message)) : Value.init;
    }

    /// Takes ownership of `v`; throws if it is `JS_EXCEPTION`.
    package Value checked(JSValue v) @trusted
    {
        return rethrown(Value.adopt(this, v));
    }
}

// ---- native function plumbing ----

package extern (C) nothrow:

JSValue closureTrampoline(JSContext* raw, JSValue thisVal, int argc, JSValue* argv, int magic, void* opaque)
{
    auto fn = pinned!NativeFunction(opaque);
    return guarded(raw, (ref Context ctx) {
        auto self = Value.borrow(ctx, thisVal);
        auto args = ArgBuf(ctx, argc, argv);
        return fn(move(ctx), move(self), args.slice); // moved, not copied: ctx is unused after
    });
}

void closureFinalizer(void* opaque)
{
    unpin(opaque);
}

/// Throws a new JS error `name(msg)` in `raw` and returns JS_EXCEPTION. `name` is looked up as a
/// global constructor so that built-in and custom global error classes keep their class; only
/// error classes (`Error` or a constructor whose `prototype` inherits from `Error.prototype`) are
/// used, anything else falls back to `Error`. The error is constructed directly: no 256-byte
/// formatting limit as in JS_ThrowTypeError & co, and the message is passed as is (any length).
JSValue throwJS(JSContext* raw, scope const(char)[] name, scope const(char)[] msg) @nogc
{
    JSValue m = JS_NewStringLen(raw, msg.ptr, msg.length);
    if (JS_IsException(m))
        return JS_EXCEPTION;
    scope (exit) JS_FreeValue(raw, m);
    JSValue global = JS_GetGlobalObject(raw);
    scope (exit) JS_FreeValue(raw, global);

    JSValue errorCtor = lookupConstructor(raw, global, "Error");
    if (JS_IsUndefined(errorCtor)) // Error itself was removed from the global object
        return JS_ThrowPlainError(raw, "%.*s", cast(int) msg.length, msg.ptr);
    scope (exit) JS_FreeValue(raw, errorCtor);

    JSValue ctor = JS_UNDEFINED;
    if (name.length && name != "Error")
    {
        ctor = lookupConstructor(raw, global, name);
        if (!JS_IsUndefined(ctor) && !isErrorClass(raw, ctor, errorCtor))
        {
            JS_FreeValue(raw, ctor);
            ctor = JS_UNDEFINED;
        }
    }
    scope (exit) JS_FreeValue(raw, ctor);
    JSValue err = JS_CallConstructor(raw, JS_IsUndefined(ctor) ? errorCtor : ctor, 1, &m);
    if (JS_IsException(err))
        return JS_EXCEPTION; // the constructor threw: that exception is pending
    return JS_Throw(raw, err);
}

/// Whether `ctor.prototype instanceof Error` (TypeError, custom `class E extends Error`, ...).
/// A failed check counts as "no" and its exception is cleared.
private bool isErrorClass(JSContext* raw, JSValue ctor, JSValue errorCtor) @nogc
{
    JSValue proto = JS_GetPropertyStr(raw, ctor, "prototype");
    if (JS_IsException(proto))
    {
        JS_FreeValue(raw, JS_GetException(raw));
        return false;
    }
    const r = JS_IsInstanceOf(raw, proto, errorCtor);
    JS_FreeValue(raw, proto);
    if (r < 0)
        JS_FreeValue(raw, JS_GetException(raw));
    return r == 1;
}

/// `global[name]` if it is a constructor, else undefined (a failed lookup is cleared).
private JSValue lookupConstructor(JSContext* raw, JSValue global, scope const(char)[] name) @nogc
{
    const atom = JS_NewAtomLen(raw, name.ptr, name.length);
    if (atom == 0)
    {
        JS_FreeValue(raw, JS_GetException(raw));
        return JS_UNDEFINED;
    }
    JSValue v = JS_GetProperty(raw, global, atom);
    JS_FreeAtom(raw, atom);
    if (JS_IsException(v))
    {
        JS_FreeValue(raw, JS_GetException(raw));
        return JS_UNDEFINED;
    }
    if (!JS_IsConstructor(raw, v))
    {
        JS_FreeValue(raw, v);
        return JS_UNDEFINED;
    }
    return v;
}

/// Converts a D Throwable that reached a native callback into a pending JS exception and
/// returns JS_EXCEPTION: a `JSException` re-throws its original JS value when the runtime still
/// holds it (same object for JS), otherwise an error rebuilt from `jsName`/`msg`; another
/// `Exception` becomes a plain Error; an `Error` aborts (see `fatalError`).
JSValue throwToJS(JSContext* raw, Throwable t)
{
    if (auto je = cast(JSException) t)
    {
        JSValue orig;
        if (Runtime.takeStashedException(JS_GetRuntime(raw), je.jsToken, orig))
            return JS_Throw(raw, orig);
        return throwJS(raw, je.jsName, je.msg);
    }
    if (cast(Exception) t)
        return throwJS(raw, "", t.msg);
    fatalError(t);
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

/// Pops the pending exception of `c` and converts it. The JS value is kept by the runtime
/// (`stashException`) so that it can be re-thrown unchanged (see `throwToJS`).
JSException makeException(JSContext* c) nothrow
{
    static JSException plain(string msg) nothrow
    {
        try
            return new JSException(msg);
        catch (Throwable)
            assert(0, "out of memory creating JSException");
    }
    if (c is null)
        return plain("operation on an empty quickjs_ng.Context");
    if (!JS_HasException(c))
        return plain("no pending JS exception (an exception Value is a one-shot signal: "
            ~ "its exception was already taken)");
    JSValue ex = JS_GetException(c);
    auto e = exceptionFromValue(c, ex);
    e.jsToken = Runtime.stashException(c, ex); // takes `ex`
    return e;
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
JSValue guarded(JSContext* raw, scope Value delegate(ref Context ctx) body) nothrow
{
    auto rt = JS_GetRuntime(raw);
    Runtime.enterCallback(rt);
    scope (exit) Runtime.leaveCallback(rt);
    try
    {
        auto ctx = Context.fromRaw(raw);
        Value r = body(ctx);
        if (!r.isValid)
            return JS_UNDEFINED;
        if (!r.isException && !sameRuntime(r.contextHandle, raw))
            return throwJS(raw, "TypeError", "a native function returned a value of another QuickJS runtime");
        return r.take();
    }
    catch (Throwable t)
        return throwToJS(raw, t);
}

/// Arguments of a native call as owned `Value`s, without GC allocation: up to 8 live in an
/// uninitialized inline buffer (on the caller's stack), more go to malloc memory. Only the `n`
/// constructed Values are destroyed. `slice` is valid while the ArgBuf lives.
struct ArgBuf
{
    private enum inlineCount = 8;
    private align(Value.alignof) ubyte[Value.sizeof * inlineCount] small = void;
    private Value* heap;
    private size_t n;

    @disable this(this);

    this(ref Context ctx, int argc, JSValue* argv) nothrow @nogc @trusted
    {
        const count = argc > 0 ? argc : 0;
        Value* base = cast(Value*) small.ptr;
        if (count > inlineCount)
        {
            heap = cast(Value*) malloc(count * Value.sizeof);
            if (heap is null)
                onOutOfMemoryError();
            base = heap;
        }
        foreach (i; 0 .. count)
        {
            auto v = Value.borrow(ctx, argv[i]);
            moveEmplace(v, base[i]);
            n = i + 1; // constructed so far
        }
    }

    ~this() nothrow @nogc @trusted
    {
        foreach (ref v; slice())
            destroy!false(v);
        if (heap !is null)
            free(heap);
    }

    Value[] slice() return nothrow @nogc @trusted
    {
        return (heap !is null ? heap : cast(Value*) small.ptr)[0 .. n];
    }
}
