module native_bind;

import quickjs_ng;
import core.memory : GC;
import std.exception : collectException;

private:

int add(int a, int b) { return a + b; }
Value countArgs(Context c, Value self, scope Value[] a) { return c.make(cast(int) a.length); }
string greet(Context c, string who) { return "hi " ~ who; }
void fail(int code) { throw new JSException("code " ~ (cast(char)('0' + code)) ~ "", "RangeError"); }

class Vec
{
    double x, y;
    this(double x, double y) { this.x = x; this.y = y; }
}

Vec makeVec(double x, double y) { return new Vec(x, y); }
double norm2(Vec v) { return v.x * v.x + v.y * v.y; }
void scale(Vec v, double k) { v.x *= k; v.y *= k; }
double getX(Vec v) { return v.x; }
void setX(Vec v, double x) { v.x = x; }
Value argc(Context c, Vec v, scope Value[] a) { return c.make(cast(int) a.length); }

JSClass!Vec defineVec(ref Context ctx) @safe
{
    return ctx.defineClass!Vec("Vec")
        .method!norm2("norm2")
        .method!scale("scale")
        .method!argc("argc")
        .property!(getX, setX)("x")
        .property!((Vec v) => v.y)("y")
        .build!makeVec("Vec");
}

unittest // free functions: typed and raw shapes, arity, missing args, errors
{
    auto rt = Runtime.create();
    rt.setDumpFlags(JS_DUMP_LEAKS);
    auto ctx = rt.createContext();
    ctx.setGlobalFunction!add("add");
    ctx.setGlobalFunction!countArgs("countArgs");
    ctx.setGlobalFunction!greet("greet");
    ctx.setGlobalFunction!fail("fail");
    ctx.setGlobalFunction!((double x) => x * 2)("dbl");

    assert(ctx.eval("add(40, 2)").to!int == 42);
    assert(ctx.eval("add.length").to!int == 2 && ctx.eval("greet.length").to!int == 1);
    assert(ctx.eval("add(5)").to!int == 5);                  // missing arg = undefined -> 0
    assert(ctx.eval("countArgs(1, 2, 3, 4)").to!int == 4);
    assert(ctx.eval("greet('мир')").to!string == "hi мир");
    assert(ctx.eval("dbl(1.25)").to!double == 2.5);
    assert(ctx.eval("try { fail(7) } catch (e) { e.name + ':' + e.message }").to!string == "RangeError:code 7");
    // a failed argument conversion surfaces as the JS error that conversion threw
    auto e = collectException!JSException(ctx.eval("add(Symbol(), 1)"));
    assert(e !is null && e.jsName == "TypeError");

    auto f = ctx.newFunction!add("plus");
    assert(f.call(2, 3).to!int == 5);
}

unittest // classes: compile-time ctor, methods, accessors, subclassing, receiver checks
{
    auto rt = Runtime.create();
    rt.setDumpFlags(JS_DUMP_LEAKS);
    auto ctx = rt.createContext();
    auto cls = defineVec(ctx);
    assert(ctx.eval("new Vec(3, 4).norm2()").to!int == 25);
    assert(ctx.eval("var v = new Vec(1, 2); v.scale(3); v.x + v.y").to!int == 9);
    assert(ctx.eval("v.x = 10; v.y = 99; v.x * 100 + v.y").to!int == 1006); // y is read-only
    assert(ctx.eval("v.argc(1, 2, 3)").to!int == 3);
    assert(ctx.eval("Vec.length == 2 && v.scale.length == 1 && v instanceof Vec").to!bool);
    assert(cls.unwrap(ctx.globalObject()["v"]).x == 10);

    auto e = collectException!JSException(ctx.eval("Vec(1, 2)"));
    assert(e !is null && e.jsName == "TypeError");
    e = collectException!JSException(ctx.eval("Vec.prototype.norm2.call({})"));
    assert(e !is null && e.jsName == "TypeError");
    assert(ctx.eval("class V3 extends Vec { z() { return 7; } }; var q = new V3(0, 5); q.z() + q.y").to!int == 12);
}

unittest // compile-time binding allocates no GC memory: registration and calls
{
    auto rt = Runtime.create();
    auto ctx = rt.createContext();
    ctx.eval("0"); // warm up
    auto cls = defineVec(ctx);
    ctx.eval("var v = new Vec(1, 1);");

    const before = GC.allocatedInCurrentThread;
    ctx.setGlobalFunction!add("add");
    ctx.setGlobalFunction!countArgs("countArgs");
    ctx.eval("var s = 0; for (let i = 0; i < 1000; i++) s = add(s, countArgs(i, i, i)); s");
    ctx.eval("var n = 0; for (let i = 0; i < 1000; i++) { v.x = i; n += v.norm2(); v.scale(1); }");
    assert(GC.allocatedInCurrentThread == before);
    assert(ctx.globalObject()["s"].to!int == 3000);
}

unittest // usable from @safe code
{
    () @safe {
        auto ctx = Runtime.create().createContext();
        ctx.setGlobalFunction!add("add");
        defineVec(ctx);
        assert(ctx.eval("add(1, 2) + new Vec(3, 4).norm2()").to!int == 28);
    }();
}
