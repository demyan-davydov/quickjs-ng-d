module atoms;

import quickjs_ng;
import core.memory : GC;
import std.exception : collectException;

private:

unittest // get / set / call through pre-interned names; same results as string names
{
    auto rt = Runtime.create();
    rt.setDumpFlags(JS_DUMP_LEAKS); // every atom reference is released
    {
        auto ctx = rt.createContext();
        auto x = ctx.atom("x"), y = ctx.atom("y"), join = ctx.atom("join");
        auto o = ctx.newObject();
        o[x] = 10;
        o[y] = "двадцать";
        assert(o["x"].to!int == 10 && o[x].to!int == 10);
        assert(o[y].to!string == "двадцать");
        assert(o.tryGet(ctx.atom("missing")).isUndefined);
        assert(ctx.eval("[1, 2, 3]").callMethod(join, "-").to!string == "1-2-3");

        // numeric names are the same property as the index
        auto five = ctx.atom("5");
        auto arr = ctx.eval("[0, 1, 2, 3, 4, 'five']");
        assert(arr[five].to!string == "five" && arr[5].to!string == "five");

        // equality is by name; copies (also from const) share the atom
        assert(ctx.atom("x") == x && !(x == y));
        const cx = x;
        auto x2 = cx;
        assert(x2 == x && x2.name == "x");

        // an Atom keeps its context alive
        Atom kept;
        Value kv;
        {
            auto ctx2 = rt.createContext();
            kept = ctx2.atom("k");
            kv = ctx2.eval("({ k: 7 })");
        }
        assert(kv[kept].to!int == 7);
    }
}

unittest // empty Atoms and Atoms of another runtime are rejected, not misread
{
    auto a = Runtime.create().createContext();
    auto b = Runtime.create().createContext();
    auto o = a.eval("({ x: 1 })");

    Atom empty;
    assert(o.tryGet(empty).isException);
    assert(a.takeException().jsName == "TypeError");
    assert(collectException!JSException(o[empty] = 1) !is null);

    auto foreign = b.atom("x"); // same text, other runtime: its number means nothing here
    auto e = collectException!JSException(o[foreign]);
    assert(e !is null && e.jsName == "TypeError");
    assert(!(foreign == a.atom("x")));

    Context none;
    assert(!none.tryAtom("x").isValid);
    assert(collectException!JSException(none.atom("x")) !is null);
}

unittest // atom-based access is @nogc nothrow and allocates no GC memory
{
    static int sum(ref Value o, ref const Atom x, ref const Atom y) @nogc nothrow @safe
    {
        int s, vx, vy;
        foreach (i; 0 .. 1000)
        {
            if (!o.trySet(x, i)) return -1;
            if (!o.tryGet(x).tryTo(vx) || !o.tryGet(y).tryTo(vy)) return -1;
            s += vx + vy;
        }
        return s;
    }
    auto ctx = Runtime.create().createContext();
    auto o = ctx.eval("({ x: 0, y: 1 })");
    auto x = ctx.atom("x"), y = ctx.atom("y");
    sum(o, x, y);
    const before = GC.allocatedInCurrentThread;
    assert(sum(o, x, y) == 999 * 1000 / 2 + 1000);
    assert(GC.allocatedInCurrentThread == before);
}
