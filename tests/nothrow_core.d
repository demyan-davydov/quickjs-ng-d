module nothrow_core;

import quickjs_ng;
import core.memory : GC;
import std.exception : collectException;

private:

/// Everything from runtime creation to error inspection, statically `@nogc nothrow`.
int pipeline() @nogc nothrow @safe
{
    auto rt = Runtime.tryCreate();
    if (!rt) return 1;
    auto ctx = rt.tryCreateContext();
    if (!ctx) return 2;

    // success path: eval, property, call, conversions
    auto obj = ctx.tryEval("({ k: 20, twice(x) { return x * 2; }, s: 'строка' })");
    int k;
    if (!obj.tryGet("k").tryTo(k) || k != 20) return 3;
    int r;
    if (!obj.tryCallMethod("twice", 21).tryTo(r) || r != 42) return 4;
    {
        auto s = obj.tryGet("s").tryToUTF8();
        if (!s.isValid || s[] != "строка") return 5;
    }
    if (!obj.trySet("n", 5) || !obj.trySet("t", "text")) return 6;
    long len;
    if (!ctx.tryEval("[1,2,3]").tryLength(len) || len != 3) return 7;
    int[3] nums = [1, 2, 3]; // static array: no GC
    auto arr = ctx.tryMake(nums);
    if (arr.isException || !arr.tryGet(2).tryTo(k) || k != 3) return 8;

    // failure path: the exception travels through the chain, nothing throws in D
    auto bad = ctx.tryEval("undefinedVariable").tryGet("x").tryCall(1);
    if (!bad.isException || !ctx.hasException) return 9;
    auto ex = ctx.takeExceptionValue();
    if (ctx.hasException) return 10;
    {
        auto name = ex.tryGet("name").tryToUTF8();
        if (name[] != "ReferenceError") return 11;
    }
    // a JS conversion error, then a syntax error
    if (ctx.tryEval("Symbol()").tryTo(k)) return 12;
    cast(void) ctx.takeExceptionValue();
    if (!ctx.tryEval("(").isException) return 13;
    cast(void) ctx.takeExceptionValue();
    // context is still usable
    if (!ctx.tryEval("1 + 1").tryTo(k) || k != 2) return 14;
    return 0;
}

unittest // the whole try* core is @nogc nothrow and allocates no GC memory, errors included
{
    pipeline(); // warm-up (first-time QuickJS / druntime initialization)
    const before = GC.allocatedInCurrentThread;
    assert(pipeline() == 0);
    assert(GC.allocatedInCurrentThread == before);
}

Value failWithTypeError(Context c, Value self, scope Value[] a)
{
    return c.throwError("bad input", "TypeError");
}

Value evalArg(Context c, Value self, scope Value[] a)
{
    auto s = a[0].tryToUTF8();
    return c.tryEval(s[]); // an exception Value propagates the original JS error
}

unittest // native callbacks raise JS errors without D exceptions
{
    auto rt = Runtime.create();
    rt.setDumpFlags(JS_DUMP_LEAKS);
    {
        auto ctx = rt.createContext();
        ctx.setGlobalFunction!failWithTypeError("failWithTypeError");
        ctx.setGlobalFunction!evalArg("evalArg");
        assert(ctx.eval("try { failWithTypeError() } catch (e) { e instanceof TypeError && e.message }")
            .to!string == "bad input");
        assert(ctx.eval("try { evalArg('null.x') } catch (e) { e.name }").to!string == "TypeError");
        assert(ctx.eval("evalArg('6 * 7')").to!int == 42);
        // the throwing API sees the same errors
        auto e = collectException!JSException(ctx.eval("failWithTypeError()"));
        assert(e !is null && e.jsName == "TypeError" && e.msg == "bad input");
    }
}

unittest // throwing wrappers: same exceptions as before; empty Values are reported, not crashed on
{
    auto ctx = Runtime.create().createContext();
    auto e = collectException!JSException(ctx.eval("throw new RangeError('r')"));
    assert(e !is null && e.jsName == "RangeError" && e.msg == "r");

    Value empty;
    assert(!empty.tryGet("x").isValid);
    assert(collectException!JSException(empty["x"]) !is null);
    assert(collectException!JSException(empty.to!int) !is null);
    assert(collectException!JSException(ctx.newObject()["x"] = empty) !is null);

    // setting an exception Value reports the original error
    auto o = ctx.newObject();
    auto failed = ctx.tryEval("null.y");
    assert(!o.trySet("v", failed));
    e = collectException!JSException(o["v"] = failed);
    assert(e !is null && e.jsName == "TypeError");
    assert(!ctx.hasException);
}

unittest // modules and jobs
{
    auto rt = Runtime.create();
    auto ctx = rt.createContext();
    auto r = ctx.tryRunModule(`throw new TypeError("top")`, "m1.js");
    assert(r.isException);
    auto e = ctx.takeException();
    assert(e.jsName == "TypeError" && e.msg == "top");

    r = ctx.tryRunModule(`await new Promise(() => {});`, "m2.js"); // never settles
    assert(r.isException && ctx.takeException().msg == "promise is still pending (unresolved top-level await?)");

    assert(ctx.tryImportModule("nope.js").isException);
    assert(ctx.takeException().jsName == "ReferenceError");

    ctx.eval("queueMicrotask(() => { throw new RangeError('job') })");
    Context failed;
    assert(rt.tryExecutePendingJobs(failed) == -1);
    assert(failed.takeException().jsName == "RangeError");
    assert(rt.tryExecutePendingJobs(failed) == 0);
}
