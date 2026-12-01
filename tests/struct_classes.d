module struct_classes;

import quickjs_ng;
import safety : dip1000Enabled;
import core.memory : GC;
import std.exception : collectException;

private:

__gshared int liveVecs; // constructed minus destroyed (moved-from .init copies are not counted)

struct Vec
{
    double x, y;
    bool live;
    ~this() { if (live) --liveVecs; }
}

Vec makeVec(double x, double y) { ++liveVecs; return Vec(x, y, true); }
double norm2(ref const Vec v) { return v.x * v.x + v.y * v.y; }
void scale(ref Vec v, double k) { v.x *= k; v.y *= k; }
double getX(ref const Vec v) { return v.x; }
void setX(ref Vec v, double x) { v.x = x; }
Value argc(Context c, ref Vec v, scope Value[] a) { return c.make(cast(int) a.length); }

JSClass!Vec defineVec(ref Context ctx) @safe
{
    return ctx.defineClass!Vec("Vec")
        .method!norm2("norm2")
        .method!scale("scale")
        .method!argc("argc")
        .property!(getX, setX)("x")
        .property!((ref const Vec v) => v.y)("y")
        .build!makeVec("Vec");
}

unittest // methods, accessors, receiver checks, subclassing, D-side access
{
    auto rt = Runtime.create();
    rt.setDumpFlags(JS_DUMP_LEAKS);
    {
        auto ctx = rt.createContext();
        auto cls = defineVec(ctx);
        assert(ctx.eval("new Vec(3, 4).norm2()").to!int == 25);
        assert(ctx.eval("var v = new Vec(1, 2); v.scale(3); v.x + v.y").to!int == 9);
        assert(ctx.eval("v.x = 10; v.y = 99; v.x * 100 + v.y").to!int == 1006); // y is read-only
        assert(ctx.eval("v.argc(1, 2, 3)").to!int == 3);
        assert(ctx.eval("class V3 extends Vec { z() { return 7; } }; new V3(0, 5).z() + new V3(0, 5).y").to!int == 12);

        auto e = collectException!JSException(ctx.eval("Vec(1, 2)"));
        assert(e !is null && e.jsName == "TypeError");
        e = collectException!JSException(ctx.eval("Vec.prototype.norm2.call({})"));
        assert(e !is null && e.jsName == "TypeError");

        // D side: the handle reads and writes the struct inside the JS object
        auto h = cls.unwrap(ctx.globalObject()["v"]);
        assert(h.x == 10);
        h.x = 3;
        h.y = 4;
        assert(ctx.eval("v.norm2()").to!int == 25);
        assert(cls.tryUnwrap(ctx.newObject()).isNull);
        assert(collectException!JSException(cls.unwrap(ctx.newObject())) !is null);

        // D-created instances
        ++liveVecs;
        auto w = cls.wrap(ctx, Vec(6, 8, true));
        assert(w.callMethod("norm2").to!int == 100);
    }
}

unittest // destructors run deterministically: when the JS object dies, and at runtime teardown
{
    liveVecs = 0;
    {
        auto rt = Runtime.create();
        auto ctx = rt.createContext();
        defineVec(ctx);
        ctx.eval("new Vec(1, 1); new Vec(2, 2);");      // temporaries, freed by refcount
        assert(liveVecs == 0);
        ctx.eval("var keep = new Vec(1, 1); var cyc = new Vec(0, 0); cyc.self = cyc; cyc = null;");
        assert(liveVecs == 2);                             // `keep` + the unreachable cycle
        rt.runGC();
        assert(liveVecs == 1);                             // cycle collected by QuickJS' GC
    }
    assert(liveVecs == 0);                                 // `keep` destroyed with the runtime
}

struct Blob
{
    ubyte[64 * 1024] data;
}

Blob makeBlob() { return Blob.init; }

unittest // struct instances live in QuickJS memory: they count against the memory limit
{
    auto rt = Runtime.create();
    rt.setMemoryLimit(4 << 20);
    auto ctx = rt.createContext();
    ctx.defineClass!Blob("Blob").build!makeBlob("Blob");
    // 4 MiB / 64 KiB = 64 blobs at most; with D GC memory this loop would never hit the limit
    auto e = collectException!JSException(ctx.eval("var all = []; for (let i = 0; i < 1000; i++) all.push(new Blob()); all.length"));
    assert(e !is null);
    // read through properties: compiling more script would itself need memory over the limit
    auto g = ctx.globalObject();
    const n = g["all"].length;
    assert(n > 0 && n < 64);
    g["all"] = null; // release the blobs: their finalizers free the QuickJS memory
    assert(ctx.eval("var more = []; for (let i = 0; i < 10; i++) more.push(new Blob()); more.length").to!int == 10);
}

struct Named
{
    string name;  // a GC pointer inside QuickJS memory: registered with GC.addRange
    int[] values;
}

Named makeNamed(string n) { return Named(n ~ "!", [1, 2, 3]); }
string nameOf(ref const Named x) { return x.name; }
int total(ref const Named x) { int s; foreach (v; x.values) s += v; return s; }

unittest // GC-managed fields survive collections while the JS object owns them
{
    auto rt = Runtime.create();
    rt.setDumpFlags(JS_DUMP_LEAKS);
    {
        auto ctx = rt.createContext();
        ctx.defineClass!Named("Named").method!nameOf("nameOf").method!total("total").build!makeNamed("Named");
        ctx.eval("var ns = []; for (let i = 0; i < 100; i++) ns.push(new Named('n' + i));");
        foreach (_; 0 .. 3)
        {
            auto junk = new ubyte[](1 << 20); // pressure, then collect
            GC.collect();
        }
        assert(ctx.eval("ns[57].nameOf()").to!string == "n57!");
        assert(ctx.eval("ns.every(n => n.total() == 6)").to!bool);
    }
}

unittest // constructing, calling and destroying struct instances allocates no GC memory
{
    liveVecs = 0;
    auto rt = Runtime.create();
    auto ctx = rt.createContext();
    defineVec(ctx);
    ctx.eval("new Vec(0, 0).norm2()"); // warm-up
    const before = GC.allocatedInCurrentThread;
    ctx.eval("let s = 0; for (let i = 0; i < 1000; i++) { const v = new Vec(i, 1); v.scale(2); v.x = 1; s += v.norm2(); }");
    assert(GC.allocatedInCurrentThread == before);
    assert(liveVecs == 0);
}

unittest // receivers must be `ref`; struct classes have no delegate API; a ClassRef cannot escape
{
    static double byValue(Vec v) { return v.x; }
    auto ctx = Runtime.create().createContext();
    static assert(!__traits(compiles, ctx.defineClass!Vec("V").method!byValue("byValue")));
    static assert(!__traits(compiles, ctx.defineClass!Vec("V").method("m", 0, null)));

    auto cls = defineVec(ctx);
    auto v = ctx.eval("new Vec(1, 2)");
    static Vec* kept;
    enum keepsRef = __traits(compiles, () @safe { auto h = cls.unwrap(v); kept = &h.get(); });
    static assert(keepsRef == !dip1000Enabled);
}
