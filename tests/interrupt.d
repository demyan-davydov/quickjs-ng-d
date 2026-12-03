module interrupt;

import quickjs_ng;

// Lets the program run for a while, then interrupts on every check, as a time limit does, and
// asks for the next check at once
private extern (C) int interruptForGood(JSContext* ctx, void* calls) nothrow @nogc
{
    if (++*cast(int*) calls <= 100)
        return 0;
    JS_RequestInterruptPoll(ctx);
    return 1;
}

unittest // an interrupt asked for again ends the caller of what swallowed it
{
    // The Promise constructor turns the interrupt of its executor into a rejection. The loop is
    // bounded so that the test ends without the extension too
    foreach (code; [`for (let i = 0; i < 3; i++) new Promise(() => { for (;;); }); 1`,
            `(function () { new Promise(() => { for (;;); }); return 1; })()`,
            `(function () { (async () => { for (;;); })(); return 1; })()`])
    {
        auto runtime = Runtime.create();
        auto context = runtime.createContext();
        int calls;
        JS_SetInterruptHandler(runtime.handle, &interruptForGood, &calls);
        auto result = context.tryEval(code, "p");
        assert(result.isException, code);
        context.takeException();
    }
}
