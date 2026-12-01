/// High-level `Runtime`.
///
/// Ownership: `Runtime` is a reference-counted handle. Copying it increments a counter;
/// the underlying `JSRuntime` is freed when the last copy is destroyed. Every `Context`
/// keeps a `Runtime` copy, so a runtime always outlives its contexts.
/// QuickJS is not thread-safe: use a runtime (and everything created from it) from one
/// thread at a time.
module quickjs_ng.runtime;

import quickjs_ng.c_api;
import quickjs_ng.context;
import quickjs_ng.exception;
import core.stdc.stdlib : malloc, free;
import core.atomic : atomicOp;

// Exception tokens are unique per process (not per runtime): a JSException of one runtime must
// never match the stashed exception of another one.
private shared ulong tokenCounter;

struct Runtime
{
    private static struct Payload
    {
        JSRuntime* rt;
        size_t refs;
        // The last JS exception converted to a JSException while a native callback runs (owned
        // reference), so that the same JS value can be re-thrown if that JSException propagates
        // back into JS. Released when the outermost callback returns.
        JSValue lastException;
        ulong lastToken;
        int callbackDepth;
    }

    private Payload* p;

    /// Creates a new runtime. Throws on out-of-memory.
    static Runtime create() @trusted
    {
        auto r = tryCreate();
        if (!r)
            throw new JSException("JS_NewRuntime failed (out of memory)");
        return r;
    }

    /// Creates a new runtime without throwing; empty (`!rt`) on out-of-memory.
    static Runtime tryCreate() nothrow @nogc @trusted
    {
        Runtime r;
        auto rt = JS_NewRuntime();
        if (rt is null)
            return r;
        auto pl = cast(Payload*) malloc(Payload.sizeof);
        if (pl is null)
        {
            JS_FreeRuntime(rt);
            return r;
        }
        pl.rt = rt;
        pl.refs = 1;
        pl.lastException = JS_UNDEFINED;
        pl.lastToken = 0;
        pl.callbackDepth = 0;
        JS_SetRuntimeOpaque(rt, pl); // lets native callbacks recover a Runtime handle
        r.p = pl;
        return r;
    }

    /// Recovers a (counted) handle from a raw `JSRuntime*` created by `create`.
    package static Runtime fromRaw(JSRuntime* rt) nothrow @nogc
    {
        Runtime r;
        r.p = cast(Payload*) JS_GetRuntimeOpaque(rt);
        if (r.p) ++r.p.refs;
        return r;
    }

    this(ref return scope Runtime rhs) nothrow @nogc @trusted
    {
        p = rhs.p;
        if (p) ++p.refs;
    }

    ~this() nothrow @nogc @trusted
    {
        if (p !is null && --p.refs == 0)
        {
            JS_FreeValueRT(p.rt, p.lastException);
            JS_FreeRuntime(p.rt);
            free(p);
        }
        p = null;
    }

    bool opCast(T : bool)() const nothrow @nogc @safe { return p !is null; }

    /// Raw handle (borrowed; valid while any copy of this Runtime lives).
    @property JSRuntime* handle() nothrow @nogc @trusted { return p ? p.rt : null; }

    // ---- exception identity across native callbacks (raw-runtime helpers, no refcounting) ----

    private static Payload* payloadOf(JSRuntime* rt) nothrow @nogc @trusted
    {
        return rt !is null ? cast(Payload*) JS_GetRuntimeOpaque(rt) : null;
    }

    /// A native callback starts running in `rt`.
    package static void enterCallback(JSRuntime* rt) nothrow @nogc @trusted
    {
        if (auto pl = payloadOf(rt))
            ++pl.callbackDepth;
    }

    /// A native callback returns: when the outermost one does, the stashed exception (if any)
    /// is released, so thrown objects are not kept alive longer than the callbacks that saw them.
    package static void leaveCallback(JSRuntime* rt) nothrow @nogc @trusted
    {
        auto pl = payloadOf(rt);
        if (pl is null || --pl.callbackDepth > 0)
            return;
        pl.callbackDepth = 0;
        JSValue v = pl.lastException;
        pl.lastException = JS_UNDEFINED;
        pl.lastToken = 0;
        JS_FreeValueRT(rt, v);
    }

    /// Takes `ex` (an owned reference from context `c`): inside a native callback it is kept as
    /// the last taken exception and its process-unique token returned; otherwise (no callback
    /// could re-throw it) it is released and 0 returned.
    package static ulong stashException(JSContext* c, JSValue ex) nothrow @nogc @trusted
    {
        auto pl = payloadOf(JS_GetRuntime(c));
        if (pl is null || pl.callbackDepth <= 0)
        {
            JS_FreeValue(c, ex);
            return 0;
        }
        JSValue old = pl.lastException;
        pl.lastException = ex;
        pl.lastToken = atomicOp!"+="(tokenCounter, 1);
        JS_FreeValueRT(pl.rt, old);
        return pl.lastToken;
    }

    /// Gives back (ownership of) the exception stashed in `rt` if `token` identifies it.
    package static bool takeStashedException(JSRuntime* rt, ulong token, out JSValue ex) nothrow @nogc @trusted
    {
        auto pl = payloadOf(rt);
        if (pl is null || token == 0 || token != pl.lastToken)
            return false;
        ex = pl.lastException;
        pl.lastException = JS_UNDEFINED;
        pl.lastToken = 0;
        return true;
    }

    /// Creates a context. Throws `JSException` if QuickJS fails (out of memory) or this
    /// Runtime is empty.
    Context createContext() @trusted
    {
        if (p is null)
            throw new JSException("operation on an empty quickjs_ng.Runtime");
        auto ctx = Context.tryCreate(this);
        if (!ctx)
            throw new JSException("JS_NewContext failed");
        return ctx;
    }

    /// Creates a context without throwing; empty (`!ctx`) on failure.
    Context tryCreateContext() nothrow @nogc @safe { return Context.tryCreate(this); }

    // On an empty Runtime the following do nothing (and isJobPending is false).
    void setMemoryLimit(size_t bytes) nothrow @nogc @trusted { if (p) JS_SetMemoryLimit(p.rt, bytes); }
    void setMaxStackSize(size_t bytes) nothrow @nogc @trusted { if (p) JS_SetMaxStackSize(p.rt, bytes); }
    void setGCThreshold(size_t bytes) nothrow @nogc @trusted { if (p) JS_SetGCThreshold(p.rt, bytes); }
    void runGC() nothrow @nogc @trusted { if (p) JS_RunGC(p.rt); }
    /// Enables QuickJS leak reports printed by JS_FreeRuntime (testing aid).
    void setDumpFlags(ulong flags) nothrow @nogc @trusted { if (p) JS_SetDumpFlags(p.rt, flags); }

    bool isJobPending() nothrow @nogc @trusted { return p !is null && JS_IsJobPending(p.rt); }

    /// Runs all pending promise jobs without throwing. Returns the number executed, or -1 if a
    /// job threw: the exception is then pending in `failed` (the job's context).
    int tryExecutePendingJobs(out Context failed) nothrow @nogc @trusted
    {
        if (p is null)
            return 0;
        int n;
        for (;;)
        {
            JSContext* c;
            const r = JS_ExecutePendingJob(handle, &c);
            if (r == 0)
                return n;
            if (r < 0)
            {
                failed = Context.fromRaw(c);
                return -1;
            }
            ++n;
        }
    }

    /// Runs all pending promise jobs. Returns the number executed;
    /// throws `JSException` if a job threw.
    int executePendingJobs() @trusted
    {
        Context failed;
        const n = tryExecutePendingJobs(failed);
        if (n < 0)
            throw failed.takeException();
        return n;
    }
}
