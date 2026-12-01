module strings;

import quickjs_ng;
import safety : dip1000Enabled;
import core.memory : GC;
import core.stdc.string : strlen;
import std.exception : collectException;

private:

size_t utf8Length(ref JSStringRef s) { return s.length; }
bool isHello(ref const JSStringRef s) { return s == "hello"; }
string upperFirst(Context c, ref JSStringRef s) { return s.length ? (s[][0] & ~0x20) ~ s[][1 .. $].idup : ""; }

const(char)[] kept;

unittest // Value.toUTF8: borrowed bytes, JS String() semantics, errors
{
    auto rt = Runtime.create();
    rt.setDumpFlags(JS_DUMP_LEAKS);
    {
        auto ctx = rt.createContext();
        auto v = ctx.eval("'привет, мир'");
        {
            auto s = v.toUTF8();
            assert(s == "привет, мир" && s.length == "привет, мир".length);
            assert(strlen(s.ptr) == s.length); // NUL-terminated for C
            string copy = s.idup;
            assert(copy == s[] && copy.ptr !is s[].ptr);
        }
        assert(ctx.eval("42").toUTF8() == "42");
        assert(ctx.eval("({ toString() { return 'obj'; } })").toUTF8() == "obj");
        assert(ctx.eval("null").toUTF8() == "null");
        JSStringRef empty;
        assert(empty.length == 0 && empty[] == "");

        auto e = collectException!JSException(ctx.eval("Symbol('x')").toUTF8());
        assert(e !is null && e.jsName == "TypeError");
        assert(ctx.eval("'still ok'").to!string == "still ok");
    } // leak check: every C string was freed
}

unittest // compile-time bound functions receive strings by `ref JSStringRef` without copying
{
    auto rt = Runtime.create();
    rt.setDumpFlags(JS_DUMP_LEAKS);
    {
        auto ctx = rt.createContext();
        ctx.setGlobalFunction!utf8Length("utf8Length");
        ctx.setGlobalFunction!isHello("isHello");
        ctx.setGlobalFunction!upperFirst("upperFirst");
        assert(ctx.eval("utf8Length('мир')").to!int == 6);
        assert(ctx.eval("utf8Length.length").to!int == 1);
        assert(ctx.eval("isHello('hello') && !isHello('bye')").to!bool);
        assert(ctx.eval("upperFirst('abc')").to!string == "Abc");
        assert(ctx.eval("utf8Length(12345)").to!int == 5);       // converted with String()
        assert(ctx.eval("utf8Length()").to!int == "undefined".length);

        // by-value JSStringRef parameters work too (a copy is a refcount increment)
        static size_t byValue(JSStringRef s) { return s.length; }
        ctx.setGlobalFunction!byValue("byValue");
        assert(ctx.eval("byValue('привет') + byValue('abc')").to!int == 15);

        ctx.eval("0");
        const before = GC.allocatedInCurrentThread;
        auto n = ctx.eval("let t = 0; for (let i = 0; i < 1000; i++) t += utf8Length('привет') + isHello('hello'); t");
        {
            auto s = ctx.eval("'x'.repeat(100)").toUTF8();
            assert(s.length == 100);
        }
        assert(GC.allocatedInCurrentThread == before);
        assert(n.to!int == 13_000);
    }
}

unittest // copies share the bytes via QuickJS' refcount; every reference is released exactly once
{
    import std.format : format;
    auto rt = Runtime.create();
    rt.setDumpFlags(JS_DUMP_LEAKS); // a missed release aborts at JS_FreeRuntime; a double one crashes
    {
        auto ctx = rt.createContext();
        foreach (src; ["'ascii only'", "'не ascii'", "String(12345)", "'x'.repeat(5000)"])
        {
            JSStringRef outer;
            {
                auto s = ctx.eval(src).toUTF8();
                auto c1 = s;          // copy constructor
                JSStringRef c2;
                c2 = c1;              // assignment
                assert(c1[].ptr is s[].ptr && c2[].ptr is s[].ptr); // same bytes, no copy
                outer = s;            // outlives the original
            }
            ctx.runtime.runGC();
            assert(outer.isValid && outer == ctx.eval(src).to!string);
        }
        // formatting copies its arguments: now fine
        auto s = ctx.eval("'мир'").toUTF8();
        assert(format("hello, %s!", s) == "hello, мир!");
        // the copy keeps the context alive
        JSStringRef kept2;
        {
            auto ctx2 = rt.createContext();
            kept2 = ctx2.eval("'from ctx2'").toUTF8();
        }
        assert(kept2 == "from ctx2");
    }
}

unittest // with -preview=dip1000, the borrowed slice cannot outlive its JSStringRef in @safe code
{
    auto ctx = Runtime.create().createContext();
    auto v = ctx.eval("'s'");
    enum keepsSlice = __traits(compiles, () @safe { auto s = v.toUTF8(); kept = s[]; });
    enum keepsViaLocal = __traits(compiles, () @safe { auto s = v.toUTF8(); auto x = s[]; kept = x; });
    enum keepsCopy = __traits(compiles, () @safe { auto s = v.toUTF8(); kept = s.idup; });
    static assert(keepsCopy);
    static assert(keepsSlice == !dip1000Enabled);
    static assert(keepsViaLocal == !dip1000Enabled);
}
