/// Micro-benchmarks of the binding's own overhead (refcounting, conversions, trampolines),
/// next to the cost of the same work done purely in JS. Run from this directory:
///     dub run --build=release --compiler=ldc2
/// Numbers are ns per operation, best of several rounds.
module app;

import quickjs_ng;
import core.time : MonoTime;
import std.stdio : writefln, writeln;

enum N = 2_000_000;
enum rounds = 5;

int addTyped(int a, int b) { return a + b; }
Value addRaw(Context c, Value self, scope Value[] a)
{
    int x, y;
    a[0].tryTo(x);
    a[1].tryTo(y);
    return c.make(x + y);
}

double bestNs(scope void delegate() run, long ops)
{
    double best = double.max;
    foreach (_; 0 .. rounds)
    {
        const t0 = MonoTime.currTime;
        run();
        const ns = (MonoTime.currTime - t0).total!"nsecs" / cast(double) ops;
        if (ns < best)
            best = ns;
    }
    return best;
}

void report(string name, double ns) { writefln("%-44s %8.1f ns/op", name, ns); }

void main()
{
    auto rt = Runtime.create();
    auto ctx = rt.createContext();
    auto obj = ctx.eval("({ x: 1 })");
    auto addJS = ctx.eval("(a, b) => a + b");
    auto va = ctx.make(1), vb = ctx.make(2);
    ctx.setGlobalFunction!addTyped("addTyped");
    ctx.setGlobalFunction!addRaw("addRaw");
    ctx.setGlobalFunction("addDelegate", 2, (Context c, Value self, scope Value[] a) {
        int x, y;
        a[0].tryTo(x);
        a[1].tryTo(y);
        return c.make(x + y);
    });
    ctx.eval("globalThis.addJS = (a, b) => a + b;");

    writeln("--- D side ---");
    report("Value copy + destroy", bestNs(() {
        foreach (i; 0 .. N) { Value c = obj; }
    }, N));
    report("v.tryGet(\"x\")", bestNs(() {
        foreach (i; 0 .. N) { auto r = obj.tryGet("x"); }
    }, N));
    auto ax = ctx.atom("x");
    report("v.tryGet(atom x)", bestNs(() {
        foreach (i; 0 .. N) { auto r = obj.tryGet(ax); }
    }, N));
    report("v[atom x] (throwing API)", bestNs(() {
        foreach (i; 0 .. N) { auto r = obj[ax]; }
    }, N));
    report("v[\"x\"] (throwing API)", bestNs(() {
        foreach (i; 0 .. N) { auto r = obj["x"]; }
    }, N));
    report("v.tryGet(\"x\").tryTo!int", bestNs(() {
        int x;
        foreach (i; 0 .. N) obj.tryGet("x").tryTo(x);
    }, N));
    report("f.tryCall(int, int)   [D -> JS]", bestNs(() {
        foreach (i; 0 .. N) { auto r = addJS.tryCall(i, 1); }
    }, N));
    report("f.tryCall(Value, Value) [D -> JS]", bestNs(() {
        foreach (i; 0 .. N) { auto r = addJS.tryCall(va, vb); }
    }, N));
    report("f.call(int, int)  (throwing API)", bestNs(() {
        foreach (i; 0 .. N) { auto r = addJS.call(i, 1); }
    }, N));

    writeln("--- JS -> D (JS loop of N calls) ---");
    double loop(string fn)
    {
        auto code = "for (let i = 0; i < " ~ N.stringof ~ "; i++) " ~ fn ~ "(i, 1);";
        return bestNs(() { ctx.eval(code); }, N);
    }
    const base = loop("addJS");
    report("JS function (baseline)", base);
    report("D typed  int addTyped(int, int)", loop("addTyped"));
    report("D raw    alias, Value args", loop("addRaw"));
    report("D delegate (Context, Value, Value[])", loop("addDelegate"));
}
