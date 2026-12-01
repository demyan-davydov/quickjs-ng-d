module safety;

import quickjs_ng;

/// true when compiled with -preview=dip1000 (scope is then enforced in @safe code).
enum dip1000Enabled = !__traits(compiles, () @safe { static int[] g; scope int[] a; g = a; });

class Counter
{
    int n;
}

unittest // the high-level API is usable from @safe code
{
    () @safe {
        auto rt = Runtime.create();
        rt.setMemoryLimit(64 << 20);
        auto ctx = rt.createContext();
        assert(ctx.eval("1 + 2").to!int == 3);
        auto o = ctx.newObject();
        o["s"] = "строка";
        o["list"] = [1, 2, 3];
        assert(o["s"].to!string == "строка" && o["list"][1].to!int == 2 && o["list"].length == 3);
        assert(ctx.parseJSON(`{"a":1}`)["a"].to!int == 1);
        auto f = ctx.eval("(a, b) => a + b");
        assert(f.call(2, 3).to!int == 5);
        assert(ctx.eval("[1,2]").callMethod("join", "+").to!string == "1+2");

        ctx.setGlobalFunction("add", 2, (Context c, Value self, scope Value[] a) @safe =>
            c.make(a[0].to!int + a[1].to!int));
        assert(ctx.eval("add(40, 2)").to!int == 42);

        auto cls = ctx.defineClass!Counter("Counter", (Context c, scope Value[] a) @safe => new Counter)
            .method("inc", 0, (Context c, Counter self, scope Value[] a) @safe => c.make(++self.n))
            .property("n", (Context c, Counter self) @safe => c.make(self.n))
            .build("Counter");
        assert(ctx.eval("var k = new Counter(); k.inc(); k.inc(); k.n").to!int == 2);
        assert(cls.unwrap(ctx.globalObject()["k"]).n == 2);

        ctx.defineNativeModule("m", ["x"], (ref NativeExports ex) @safe { ex.set("x", 7); });
        ctx.runModule(`import { x } from "m"; globalThis.y = x;`);
        assert(ctx.globalObject()["y"].to!int == 7);
        rt.executePendingJobs();
    }();
}

Value[] escaped;

unittest // with -preview=dip1000, keeping the args slice is a compile error in @safe code
{
    auto ctx = Runtime.create().createContext();
    enum keepsSlice = __traits(compiles,
        ctx.setGlobalFunction("f", 0, (Context c, Value s, scope Value[] a) @safe { escaped = a; return Value.init; }));
    enum keepsCopy = __traits(compiles,
        ctx.setGlobalFunction("f", 0, (Context c, Value s, scope Value[] a) @safe { escaped = a.dup; return Value.init; }));
    static assert(keepsCopy);
    static assert(keepsSlice == !dip1000Enabled);
}

static if (!dip1000Enabled)
unittest // compatibility: without dip1000 a delegate typed `Value[] a` (no `scope`) is accepted
{
    auto ctx = Runtime.create().createContext();
    ctx.setGlobalFunction("one", 0, (Context c, Value s, Value[] a) => c.make(1));
    assert(ctx.eval("one()").to!int == 1);
}
