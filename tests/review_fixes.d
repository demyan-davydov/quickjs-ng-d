module review_fixes;

import quickjs_ng;
import core.memory : GC;
import std.algorithm : canFind;
import std.array : replicate;
import std.exception : collectException;

private:

unittest // empty Context / Runtime: try* forms return empty, throwing forms throw, nothing crashes
{
    () @safe {
        Context ctx;
        assert(!ctx.tryEval("1").isValid);
        assert(!ctx.tryParseJSON("1").isValid && !ctx.tryNewObject().isValid && !ctx.globalObject().isValid);
        assert(!ctx.tryMake(1).isValid && !ctx.throwError("x").isValid && !ctx.hasException);
        assert(collectException!JSException(ctx.eval("1")) !is null);
        assert(collectException!JSException(ctx.newObject()) !is null);
        assert(collectException!JSException(ctx.takeException().msg) is null); // returns, not crashes
        assert(ctx.takeException().msg.canFind("empty"));
        assert(!ctx.tryRunModule("export {}").isValid && !ctx.tryImportModule("m").isValid);

        Runtime rt;
        assert(!rt.tryCreateContext());
        assert(collectException!JSException(rt.createContext()) !is null);
        rt.setMemoryLimit(1);
        rt.runGC();
        assert(!rt.isJobPending);
        assert(rt.executePendingJobs() == 0);
    }();
    Context ctx;
    assert(collectException!JSException(ctx.defineClass!Object("X")) !is null);
    assert(collectException!JSException(ctx.newFunction("f", 0, (Context c, Value s, scope Value[] a) => Value.init)) !is null);
}

class Box { int v; this(int v) @safe { this.v = v; } }

unittest // values and classes of another runtime are rejected instead of corrupting memory
{
    auto a = Runtime.create().createContext();
    auto b = Runtime.create().createContext();
    auto foreign = b.newObject();

    auto e = collectException!JSException(a.globalObject()["x"] = foreign);
    assert(e !is null && e.jsName == "TypeError");
    assert(!a.globalObject().trySet("x", foreign));
    cast(void) a.takeExceptionValue();
    assert(a.eval("(x) => x").tryCall(foreign).isException);
    cast(void) a.takeExceptionValue();
    assert(collectException!JSException(a.make([foreign])) !is null);

    // a native function returning a value of another runtime raises a TypeError in JS
    a.setGlobalFunction("leak", 0, (Context c, Value s, scope Value[] args) => foreign);
    assert(a.eval("try { leak(); 'no' } catch (e) { e.name }").to!string == "TypeError");

    // same runtime, different context: allowed
    auto a2 = a.runtime.createContext();
    a.globalObject()["fromA2"] = a2.eval("({ k: 5 })");
    assert(a.eval("fromA2.k").to!int == 5);

    // JSClass is bound to its runtime
    auto cls = a.defineClass!Box("Box").build();
    assert(collectException!JSException(cls.wrap(b, new Box(1))) !is null);
    auto cls2 = b.defineClass!Box("Box").build();
    auto inB = cls2.wrap(b, new Box(2));
    assert(cls.tryUnwrap(inB) is null); // same numeric class id, other runtime: not ours
    assert(cls2.unwrap(inB).v == 2);
}

unittest // an exception Value whose exception was already taken reports that clearly
{
    auto ctx = Runtime.create().createContext();
    auto bad = ctx.tryEval("null.x");
    cast(void) ctx.takeExceptionValue();
    auto e = collectException!JSException(bad.to!int);
    assert(e !is null && e.msg.canFind("no pending JS exception"));
}

// Creates two JS wrappers of one D object that nothing else references.
private Value[2] wrapTwice(ref Context ctx, ref JSClass!Box cls) @safe
{
    auto obj = new Box(42);
    return [cls.wrap(ctx, obj), cls.wrap(ctx, obj)];
}

unittest // wrapping one D object twice keeps it alive until the LAST wrapper dies
{
    auto rt = Runtime.create();
    rt.setDumpFlags(JS_DUMP_LEAKS);
    {
        auto ctx = rt.createContext();
        auto cls = ctx.defineClass!Box("Box").build();
        auto ws = wrapTwice(ctx, cls);
        ws[0] = Value.init;              // first wrapper finalized
        foreach (_; 0 .. 3)
        {
            GC.collect();
            foreach (i; 0 .. 1000)
                cast(void) new Box(-1);  // reuse freed memory if the object had been collected
        }
        assert(cls.unwrap(ws[1]).v == 42);
    }
}

unittest // JS errors keep their identity through D callbacks that use the throwing API
{
    auto rt = Runtime.create();
    rt.setDumpFlags(JS_DUMP_LEAKS); // the runtime's stashed exception is released at teardown
    {
        auto ctx = rt.createContext();
        ctx.setGlobalFunction("run", 1, (Context c, Value s, scope Value[] a) => c.eval(a[0].to!string));
        assert(ctx.eval("try { run('throw {code: 42}') } catch (e) { e.code }").to!int == 42);
        assert(ctx.eval("var o = {}; try { run('throw o') } catch (e) { e === o }").to!bool);
        ctx.eval("globalThis.MyErr = class MyErr extends Error {}");
        assert(ctx.eval("try { run('throw new MyErr(\"m\")') } catch (e) { e instanceof MyErr && e.message == 'm' }").to!bool);

        // an exception handled in D does not leak into a later, unrelated one
        ctx.setGlobalFunction("handled", 0, (Context c, Value s, scope Value[] a) {
            try c.eval("throw 1"); catch (JSException) {}
            throw new JSException("fresh", "RangeError");
            return Value.init;
        });
        assert(ctx.eval("try { handled() } catch (e) { e instanceof RangeError && e.message }").to!string == "fresh");

        // errors created in D: any length / UTF-8, global classes by name
        ctx.setGlobalFunction("long", 0, (Context c, Value s, scope Value[] a) {
            throw new JSException("я".replicate(300) ~ "x".replicate(1000), "MyErr");
            return Value.init;
        });
        assert(ctx.eval("try { long() } catch (e) { e instanceof MyErr && e.message.length }").to!int == 1300);
    }
}

class Plain { }

struct Pod { int x; }

unittest // a throwing new.target.prototype getter propagates; no stale exception is left behind
{
    auto ctx = Runtime.create().createContext();
    ctx.defineClass!Plain("Plain", (Context c, scope Value[] a) => new Plain).build("Plain");
    static Pod makePod() { return Pod(1); }
    ctx.defineClass!Pod("Pod").build!makePod("Pod");
    foreach (cls; ["Plain", "Pod"])
    {
        auto r = ctx.tryEval("Reflect.construct(" ~ cls ~ ", [], new Proxy(function(){}, "
            ~ "{ get() { throw new Error('boom') } }))");
        assert(r.isException);
        assert(ctx.takeException().msg == "boom");
        assert(!ctx.hasException);
    }
}

unittest // indices above uint.max address the right element
{
    auto ctx = Runtime.create().createContext();
    auto o = ctx.newObject();
    const big = (1UL << 32) + 5;
    o[big] = 7;
    assert(o[big].to!int == 7 && o[5].isUndefined);
    ctx.globalObject()["o"] = o;
    assert(ctx.eval("o[4294967301]").to!int == 7);
    assert(o.tryGet(1UL << 60).isException); // not a safe JS integer
    cast(void) ctx.takeExceptionValue();
}

size_t keepCopy(ref const JSStringRef s) { const JSStringRef c = s; JSStringRef m = c; return m.length; }

unittest // JSStringRef copies from const instances
{
    auto ctx = Runtime.create().createContext();
    const s = ctx.eval("'abc'").toUTF8();
    auto c = s;
    assert(c == "abc");
    ctx.setGlobalFunction!keepCopy("keepCopy");
    assert(ctx.eval("keepCopy('hello')").to!int == 5);
}
