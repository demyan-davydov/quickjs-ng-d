/// High-level `Value`.
///
/// Ownership: a `Value` OWNS one reference to its JSValue (if it has a reference count).
///  * copying a `Value` calls JS_DupValue; destroying it calls JS_FreeValue;
///  * it keeps its `Context` alive, so it can never outlive it;
///  * `adopt` takes over an already-owned raw JSValue, `borrow` dups a borrowed one;
///  * `take()` hands the owned reference back to C (e.g. a native callback's return value)
///    and leaves the Value empty.
/// A default-constructed `Value` is empty (`isValid == false`).
/// Do not store Values in GC-managed class fields without destroying them explicitly:
/// the D GC does not guarantee when (or on which thread) finalizers run, and QuickJS is
/// single-threaded.
module quickjs_ng.value;

import quickjs_ng.c_api;
import quickjs_ng.context;
import quickjs_ng.exception;
import std.traits : isIntegral, isFloatingPoint, isSomeString;
import core.lifetime : move;

struct Value
{
    private Context ctx;
    private JSValue v;

    /// Takes ownership of `raw` (no dup).
    static Value adopt(ref Context ctx, JSValue raw) nothrow @nogc
    {
        Value r;
        r.ctx = ctx;
        r.v = raw;
        return r;
    }

    /// Dups `raw` (borrowed by the caller).
    static Value borrow(ref Context ctx, JSValue raw) nothrow @nogc
    {
        Value r;
        r.ctx = ctx;
        r.v = JS_DupValue(ctx.handle, raw);
        return r;
    }

    this(ref return scope Value rhs) nothrow @nogc @trusted
    {
        ctx = rhs.ctx;
        v = rhs.ctx.handle ? JS_DupValue(rhs.ctx.handle, rhs.v) : rhs.v;
    }

    ~this() nothrow @nogc @trusted
    {
        if (ctx.handle !is null)
            JS_FreeValue(ctx.handle, v);
        // `ctx` (and through it the runtime) is released after this body runs.
    }

    @property bool isValid() nothrow @nogc @safe { return ctx.handle !is null; }

    /// Raw JSValue, still owned by this Value (borrow only).
    @property JSValue raw() nothrow @nogc @safe { return v; }

    /// Releases ownership of the reference to the caller; this Value becomes empty.
    JSValue take() nothrow @nogc @safe
    {
        auto r = v;
        v = JSValue.init;
        ctx = Context.init; // drops the context reference WITHOUT freeing the value
        return r;
    }

    @property Context context() nothrow @nogc @safe { return ctx; }

    /// Borrowed raw context of this Value (null if empty), without copying the Context.
    package @property JSContext* contextHandle() nothrow @nogc @safe { return ctx.handle; }

    // ---- type predicates ----

    /// True for the result of a failed `try*` operation: the JS exception is pending in `context`.
    /// Take it with `context.takeException()` / `takeExceptionValue()`, or return this Value from a
    /// native callback to propagate it to JS. `try*` operations on it do nothing and return it.
    @property bool isException() nothrow @nogc @trusted { return isValid && JS_IsException(v); }

    @property bool isUndefined() nothrow @nogc @trusted { return JS_IsUndefined(v); }
    @property bool isNull() nothrow @nogc @trusted { return JS_IsNull(v); }
    @property bool isBool() nothrow @nogc @trusted { return JS_IsBool(v); }
    @property bool isNumber() nothrow @nogc @trusted { return JS_IsNumber(v); }
    @property bool isBigInt() nothrow @nogc @trusted { return JS_IsBigInt(v); }
    @property bool isString() nothrow @nogc @trusted { return JS_IsString(v); }
    @property bool isSymbol() nothrow @nogc @trusted { return JS_IsSymbol(v); }
    @property bool isObject() nothrow @nogc @trusted { return JS_IsObject(v); }
    @property bool isArray() nothrow @nogc @trusted { return JS_IsArray(v); }
    @property bool isError() nothrow @nogc @trusted { return JS_IsError(v); }
    @property bool isFunction() nothrow @nogc @trusted { return isValid && JS_IsFunction(ctx.handle, v); }
    @property bool isPromise() nothrow @nogc @trusted { return JS_IsPromise(v); }

    /// False for an empty Value and for an exception (nothing to operate on).
    private @property bool usable() nothrow @nogc @trusted { return isValid && !JS_IsException(v); }

    private Value exceptionValue() nothrow @nogc @trusted { return Value.adopt(ctx, JS_EXCEPTION); }

    /// After a failed `try*`: throws the pending exception as a `JSException`.
    private noreturn fail() @trusted
    {
        if (!isValid)
            throw new JSException("operation on an empty quickjs_ng.Value");
        throw ctx.takeException();
    }

    // ---- conversions ----

    /// Converts to bool / an integral / a floating point type using JS semantics, without throwing
    /// or allocating. Returns false if the JS conversion threw (the exception is then pending in
    /// `context`) or if this Value is empty or an exception.
    bool tryTo(T)(out T result) nothrow @nogc @trusted
        if (is(T == bool) || isIntegral!T || isFloatingPoint!T)
    {
        return usable && rawTo(ctx.handle, v, result);
    }

    /// Converts to a D type using JS semantics. Throws `JSException` if the JS conversion throws.
    T to(T)() @trusted
    {
        static if (isSomeString!T)
        {
            import std.conv : to;
            auto s = toUTF8();
            return s[].idup.to!T;
        }
        else static if (is(T == bool) || isIntegral!T || isFloatingPoint!T)
        {
            T r;
            if (!tryTo(r))
                fail();
            return r;
        }
        else
            static assert(false, "quickjs: cannot convert JS value to " ~ T.stringof);
    }

    string toString() @safe { return to!string; }

    /// `toUTF8` without throwing: on failure the result is not `isValid` and the exception is
    /// pending in `context` (unless this Value is empty).
    JSStringRef tryToUTF8() nothrow @nogc @trusted
    {
        if (!usable)
            return JSStringRef.init;
        return JSStringRef.tryConvert(ctx, v);
    }

    /// Converts to a string (JS `String(v)` semantics) WITHOUT copying it into D memory:
    /// the returned `JSStringRef` borrows QuickJS' UTF-8 bytes and releases them when destroyed.
    /// Throws `JSException` if the conversion throws (e.g. a Symbol).
    JSStringRef toUTF8() @trusted
    {
        auto s = tryToUTF8();
        if (!s.isValid)
            fail();
        return s;
    }

    // ---- properties ----

    /// Property by a pre-interned name (see `Atom`): no hashing per access.
    /// An exception Value on failure (also for an empty Atom or one of another runtime).
    Value tryGet()(auto ref const Atom name) nothrow @nogc @trusted
    {
        if (!usable)
            return this;
        if (!checkAtom(name))
            return exceptionValue();
        return Value.adopt(ctx, JS_GetProperty(ctx.handle, v, name.a));
    }

    /// Sets a property by a pre-interned name, without throwing; false on failure.
    bool trySet(T)(auto ref const Atom name, auto ref T value) @trusted
    {
        if (!usable)
            return false;
        auto x = ctx.tryMake(value);
        if (!x.usable)
            return false;
        if (!checkAtom(name))
            return false;
        return JS_SetProperty(ctx.handle, v, name.a, x.take()) >= 0;
    }

    Value opIndex()(auto ref const Atom name) @safe { return rethrown(tryGet(name)); }

    void opIndexAssign(T)(auto ref T value, auto ref const Atom name) @trusted
    {
        if (!trySet(name, value))
            failSet(value);
    }

    // An Atom is a number in ITS runtime's atom table: usable only with values of that runtime.
    // Same context (the common case) is a pointer comparison.
    private bool checkAtom(ref const Atom name) nothrow @nogc @trusted
    {
        if (name.a == 0)
        {
            ctx.throwError("operation with an empty Atom", "TypeError");
            return false;
        }
        if (!sameRuntime((cast(Atom*) &name).ctx.handle, ctx.handle))
        {
            ctx.throwError("the Atom belongs to another QuickJS runtime", "TypeError");
            return false;
        }
        return true;
    }

    /// Property by name, without throwing or allocating: an exception Value on failure.
    /// The name is passed with its length (atom), so no NUL-terminated copy.
    Value tryGet(scope const(char)[] name) nothrow @nogc @trusted
    {
        if (!usable)
            return this;
        const atom = JS_NewAtomLen(ctx.handle, name.ptr, name.length);
        if (atom == 0) // JS_ATOM_NULL: out of memory, exception pending
            return exceptionValue();
        scope (exit) JS_FreeAtom(ctx.handle, atom);
        return Value.adopt(ctx, JS_GetProperty(ctx.handle, v, atom));
    }

    /// Element by index, without throwing or allocating: an exception Value on failure.
    /// Indices above 2^53 are not representable as JS numbers and fail with a RangeError.
    Value tryGet(size_t i) nothrow @nogc @trusted
    {
        if (!usable)
            return this;
        if (i > maxSafeIndex)
            return ctx.throwError("index is not a safe JS integer", "RangeError");
        return Value.adopt(ctx, JS_GetPropertyInt64(ctx.handle, v, cast(long) i));
    }

    private enum size_t maxSafeIndex = (1UL << 53) - 1;

    /// Sets a property without throwing; false on failure (exception pending in `context`).
    /// `value` is converted with `Context.tryMake` (an exception Value argument fails the set).
    bool trySet(T)(scope const(char)[] name, auto ref T value) @trusted
    {
        if (!usable)
            return false;
        auto x = ctx.tryMake(value);
        if (!x.usable)
            return false;
        const atom = JS_NewAtomLen(ctx.handle, name.ptr, name.length);
        if (atom == 0)
            return false;
        scope (exit) JS_FreeAtom(ctx.handle, atom);
        return JS_SetProperty(ctx.handle, v, atom, x.take()) >= 0;
    }

    /// ditto, by index
    bool trySet(T)(size_t i, auto ref T value) @trusted
    {
        if (!usable)
            return false;
        if (i > maxSafeIndex)
        {
            ctx.throwError("index is not a safe JS integer", "RangeError");
            return false;
        }
        auto x = ctx.tryMake(value);
        if (!x.usable)
            return false;
        return JS_SetPropertyInt64(ctx.handle, v, cast(long) i, x.take()) >= 0;
    }

    Value opIndex(scope const(char)[] name) @safe { return rethrown(tryGet(name)); }
    Value opIndex(size_t i) @safe { return rethrown(tryGet(i)); }

    void opIndexAssign(T)(auto ref T value, scope const(char)[] name) @trusted
    {
        if (!trySet(name, value))
            failSet(value);
    }

    void opIndexAssign(T)(auto ref T value, size_t i) @trusted
    {
        if (!trySet(i, value))
            failSet(value);
    }

    // A failed set: the pending exception lives in this Value's context, or the argument was an
    // empty/exception Value (report that one).
    private noreturn failSet(T)(ref T value) @trusted
    {
        static if (is(T == Value))
            if (usable && !value.usable)
                value.fail();
        fail();
    }

    /// `length` of an array-like object, without throwing; false on failure.
    bool tryLength(out long n) nothrow @nogc @trusted
    {
        return usable && JS_GetLength(ctx.handle, v, &n) >= 0;
    }

    /// `length` of an array-like object.
    long length() @trusted
    {
        long n;
        if (!tryLength(n))
            fail();
        return n;
    }

    // ---- promises ----
    JSPromiseStateEnum promiseState() nothrow @nogc @trusted
    {
        return usable ? JS_PromiseState(ctx.handle, v) : JSPromiseStateEnum.JS_PROMISE_NOT_A_PROMISE;
    }

    Value promiseResult() nothrow @nogc @trusted
    {
        return usable ? Value.adopt(ctx, JS_PromiseResult(ctx.handle, v)) : this;
    }

    // ---- calls ----

    /// Calls this function with `this = undefined`, without throwing: an exception Value on
    /// failure. Arguments go through `Context.tryMake` (no GC for scalars, UTF-8 strings, Values).
    Value tryCall(Args...)(auto ref Args args) @trusted
    {
        return tryCallWithThis(JS_UNDEFINED, args);
    }

    /// Calls the method named by a pre-interned `name`, without throwing.
    Value tryCallMethod(Args...)(auto ref const Atom name, auto ref Args args) @trusted
    {
        auto f = tryGet(name);
        if (!f.usable)
            return f;
        return f.tryCallWithThis(v, args);
    }

    /// Calls the method named by a pre-interned `name`.
    Value callMethod(Args...)(auto ref const Atom name, auto ref Args args) @trusted
    {
        return rethrown(tryCallMethod(name, args));
    }

    /// Calls the method `name` of this object, without throwing.
    Value tryCallMethod(Args...)(scope const(char)[] name, auto ref Args args) @trusted
    {
        auto f = tryGet(name);
        if (!f.usable)
            return f;
        return f.tryCallWithThis(v, args);
    }

    /// Calls this function with `this = undefined`.
    Value call(Args...)(auto ref Args args) @trusted { return rethrown(tryCall(args)); }

    /// Calls the method `name` of this object.
    Value callMethod(Args...)(scope const(char)[] name, auto ref Args args) @trusted
    {
        return rethrown(tryCallMethod(name, args));
    }

    private Value tryCallWithThis(Args...)(JSValue thisRaw, auto ref Args args) @trusted
    {
        if (!usable)
            return this;
        Value[Args.length] conv;
        JSValue[Args.length] rawArgs;
        static foreach (i, A; Args)
        {
            static if (is(A == Value))
            {
                // borrowed as is: the argument outlives the call, no copy needed
                if (!args[i].usable)
                    return args[i]; // exception (pending) or an empty argument
                if (!sameRuntime(args[i].ctx.handle, ctx.handle))
                    return ctx.throwError("the value belongs to another QuickJS runtime", "TypeError");
                rawArgs[i] = args[i].v;
            }
            else
            {
                conv[i] = ctx.tryMake(args[i]);
                if (!conv[i].usable)
                    return conv[i]; // exception (pending) or an empty argument
                rawArgs[i] = conv[i].raw;
            }
        }
        return Value.adopt(ctx, JS_Call(ctx.handle, v, thisRaw, cast(int) Args.length,
            Args.length ? rawArgs.ptr : null));
    }
}

/// Whether two raw contexts belong to the same runtime. The common case (same context) is a
/// pointer comparison; only different contexts cost the C calls.
package bool sameRuntime(JSContext* a, JSContext* b) nothrow @nogc @trusted
{
    return a is b || (a !is null && b !is null && JS_GetRuntime(a) == JS_GetRuntime(b));
}

/// Converts a borrowed raw value to bool / integral / floating point with JS semantics,
/// without throwing; false if the conversion threw (exception pending in `c`).
package bool rawTo(T)(JSContext* c, JSValue v, out T result) nothrow @nogc @trusted
    if (is(T == bool) || isIntegral!T || isFloatingPoint!T)
{
    static if (is(T == bool))
    {
        const r = JS_ToBool(c, v);
        if (r < 0) return false;
        result = r != 0;
    }
    else static if (isIntegral!T)
    {
        long x;
        if (JS_ToInt64Ext(c, &x, v) < 0) return false;
        result = cast(T) x;
    }
    else
    {
        double d;
        if (JS_ToFloat64(c, &d, v) < 0) return false;
        result = cast(T) d;
    }
    return true;
}

/// Throwing side of the API: returns `r`, or throws its pending exception (or reports an empty
/// Value). Every throwing operation is `rethrown(tryOperation(...))`.
package Value rethrown(Value r) @trusted
{
    if (!r.isValid)
        throw new JSException("operation on an empty quickjs_ng.Value or Context");
    if (JS_IsException(r.v))
        throw r.ctx.takeException();
    return move(r); // a returned parameter is otherwise copied (one dup + free per call)
}

/// UTF-8 contents of a JS value converted to a string, owned by QuickJS (see `Value.toUTF8`).
/// No GC allocation. Reference-counted by QuickJS itself: a copy shares the same bytes (one
/// refcount increment, no malloc) and the last copy releases them (`JS_FreeCString`).
/// `s[]` is valid while `s` (that copy) lives; with `-preview=dip1000` the compiler rejects
/// keeping it longer in `@safe` code. Use `s.idup` for an independent D `string`.
/// Native functions bound at compile time may take a `JSStringRef` parameter (by value or `ref`)
/// to receive a string argument without copying the bytes.
struct JSStringRef
{
    private Context ctx;
    private const(char)* p;
    private size_t len;

    /// Copy: shares the bytes (QuickJS refcount via `JS_DupCString`) and the context.
    this(ref return scope JSStringRef rhs) nothrow @nogc @trusted
    {
        ctx = rhs.ctx;
        len = rhs.len;
        p = rhs.p !is null ? JS_DupCString(rhs.ctx.handle, rhs.p) : null;
    }

    /// ditto, from a const instance. The refcounts it bumps live in QuickJS, outside `rhs`.
    this(ref return scope const JSStringRef rhs) nothrow @nogc @trusted
    {
        this(*cast(JSStringRef*) &rhs);
    }

    /// Converts a borrowed raw value; not `isValid` on failure (exception pending in `ctx`).
    package static JSStringRef tryConvert(ref Context ctx, JSValue raw) nothrow @nogc @trusted
    {
        JSStringRef r;
        r.p = JS_ToCStringLen(ctx.handle, &r.len, raw);
        if (r.p !is null)
            r.ctx = ctx;
        return r;
    }

    /// Converts a borrowed raw value. Throws `JSException` on failure.
    package static JSStringRef convert(ref Context ctx, JSValue raw) @trusted
    {
        auto r = tryConvert(ctx, raw);
        if (r.p is null)
            throw ctx.takeException();
        return r;
    }

    /// False for a default-constructed JSStringRef and for a failed `tryToUTF8`.
    @property bool isValid() const nothrow @nogc @safe { return p !is null; }

    ~this() nothrow @nogc @trusted
    {
        if (p !is null)
            JS_FreeCString(ctx.handle, p);
    }

    // `return` (not `return scope`) ties the result to the address of this struct, so dip1000
    // rejects letting it outlive the struct, even through an intermediate variable.

    /// The UTF-8 bytes (no terminating NUL in the slice).
    const(char)[] opSlice() const return nothrow @nogc @trusted { return p[0 .. len]; }

    /// NUL-terminated pointer for C APIs; valid while this struct lives.
    @property const(char)* ptr() const return nothrow @nogc @safe { return p; }

    @property size_t length() const nothrow @nogc @safe { return len; }

    bool opEquals(scope const(char)[] s) const nothrow @nogc @safe { return this[] == s; }

    /// An independent copy in GC memory.
    string idup() const @safe { return this[].idup; }

    /// For `writeln` / `format`: writes the bytes without allocating.
    void toString(scope void delegate(scope const(char)[]) sink) const { sink(this[]); }
}

/// A property name interned once in its runtime's atom table (from `Context.atom`), for repeated
/// property access without hashing the name every time: `auto x = ctx.atom("x"); v[x] = 1; v[x]`.
/// QuickJS resolves names to atoms by full string comparison (hash collisions included), so two
/// Atoms are equal exactly when their names are. Reference-counted (`JS_DupAtom`/`JS_FreeAtom`);
/// keeps its context alive. Usable only with Values of the same runtime (else a TypeError).
/// Numeric names such as "5" denote the same property as index 5.
struct Atom
{
    private Context ctx;
    private JSAtom a; // 0 (JS_ATOM_NULL): empty

    package static Atom adopt(ref Context ctx, JSAtom a) nothrow @nogc @safe
    {
        Atom r;
        if (a != 0)
        {
            r.ctx = ctx;
            r.a = a;
        }
        return r;
    }

    this(ref return scope Atom rhs) nothrow @nogc @trusted
    {
        ctx = rhs.ctx;
        a = rhs.a != 0 ? JS_DupAtom(rhs.ctx.handle, rhs.a) : 0;
    }

    /// ditto, from a const instance. The refcount it bumps lives in QuickJS, outside `rhs`.
    this(ref return scope const Atom rhs) nothrow @nogc @trusted
    {
        this(*cast(Atom*) &rhs);
    }

    ~this() nothrow @nogc @trusted
    {
        if (a != 0)
            JS_FreeAtom(ctx.handle, a);
    }

    /// False for a default-constructed Atom and for a failed `Context.tryAtom`.
    @property bool isValid() const nothrow @nogc @safe { return a != 0; }

    /// The raw atom (borrowed).
    @property JSAtom raw() const nothrow @nogc @safe { return a; }

    /// The name, borrowed from QuickJS (not `isValid` on failure or for an empty Atom).
    JSStringRef name() const nothrow @nogc @trusted
    {
        JSStringRef r;
        if (a == 0)
            return r;
        auto self = cast(Atom*) &this; // the context copy only bumps QuickJS-side refcounts
        r.p = JS_AtomToCStringLen(self.ctx.handle, &r.len, a);
        if (r.p !is null)
            r.ctx = self.ctx;
        return r;
    }

    bool opEquals()(auto ref const Atom rhs) const nothrow @nogc @trusted
    {
        if (a != rhs.a)
            return false;
        return sameRuntime((cast(Atom*) &this).ctx.handle, (cast(Atom*) &rhs).ctx.handle);
    }

    /// Equal Atoms have equal atom numbers, so the number is a valid hash (Atoms can be AA keys).
    size_t toHash() const nothrow @nogc @safe { return a; }
}
