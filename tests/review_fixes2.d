module review_fixes2;

import quickjs_ng;
import std.exception : collectException;

private:

unittest // a JSException of one runtime never picks up the stashed exception of another
{
    auto a = Runtime.create().createContext();
    auto b = Runtime.create().createContext();
    b.setGlobalFunction("handled", 0, (Context c, Value s, scope Value[] args) {
        try c.eval("throw 'B-private'"); catch (JSException) {}  // stashed in B
        return a.eval("throw new RangeError('from A')");          // escapes from A
    });
    assert(b.eval("try { handled() } catch (e) { e instanceof RangeError && e.message }").to!string == "from A");
}

class NotAnError { }

unittest // errors rebuilt from jsName use error classes only
{
    auto ctx = Runtime.create().createContext();
    static Value failWith(Context c, string name)
    {
        throw new JSException("x", name);
    }
    ctx.setGlobalFunction("failWith", 1, (Context c, Value s, scope Value[] args) {
        return failWith(c, args[0].to!string);
    });
    ctx.eval("globalThis.MyErr = class MyErr extends Error {}; globalThis.Plain = class Plain {};");
    foreach (name, expected; ["Array": "Error", "Function": "Error", "Plain": "Error", "Promise": "Error",
        "TypeError": "TypeError", "MyErr": "MyErr", "": "Error", "NoSuchThing": "Error"])
    {
        auto got = ctx.eval("try { failWith('" ~ name ~ "') } catch (e) { (e instanceof Error) + ':' + e.constructor.name + ':' + e.message }");
        assert(got.to!string == "true:" ~ expected ~ ":x", name ~ " -> " ~ got.to!string);
    }
}

__gshared int liveBoxes;

struct Payload
{
    bool live;
    ~this() { if (live) --liveBoxes; }
}

Payload makePayload() { ++liveBoxes; return Payload(true); }

unittest // a thrown object is not kept alive after the exception was handled in D
{
    liveBoxes = 0;
    auto rt = Runtime.create();
    auto ctx = rt.createContext();
    ctx.defineClass!Payload("Payload").build!makePayload("Payload");

    // top-level D code: nothing is stashed
    assert(collectException!JSException(ctx.eval("throw new Payload()")) !is null);
    assert(liveBoxes == 0);

    // inside a callback: released when the callback returns
    ctx.setGlobalFunction("swallow", 0, (Context c, Value s, scope Value[] args) {
        try c.eval("throw new Payload()"); catch (JSException) {}
        return Value.init;
    });
    ctx.eval("swallow()");
    assert(liveBoxes == 0);
}

unittest // settle with an empty Context reports it instead of returning the promise
{
    auto ctx = Runtime.create().createContext();
    auto p = ctx.eval("Promise.resolve(1)");
    Context none;
    assert(!trySettle(none, p).isValid);
    assert(collectException!JSException(settle(none, p)) !is null);
}

unittest // Atoms work as associative-array keys
{
    auto ctx = Runtime.create().createContext();
    int[Atom] slots;
    slots[ctx.atom("x")] = 1;
    slots[ctx.atom("y")] = 2;
    assert(slots[ctx.atom("x")] == 1 && slots.length == 2);
}
