/*
 * quickjs_ng extensions to QuickJS-NG.
 *
 * This translation unit is compiled INSTEAD of vendor/quickjs-ng/quickjs.c: it includes it and
 * adds a few functions that need QuickJS' private definitions. The vendored sources stay
 * untouched, and because the extensions see the real structures, a layout change in a future
 * QuickJS version breaks compilation instead of memory.
 */
#include "quickjs.c"

/*
 * Adds a reference to a C string returned by JS_ToCStringLen / JS_ToCStringLen2 and returns it;
 * every reference is released with its own JS_FreeCString.
 *
 * Mirror of js_free_cstring(): such a pointer always points just past the header of a
 * reference-counted JSString (either a new UTF-8 string, or for pure ASCII the bytes of the
 * original JS string), so the count lives at `(JSString *)ptr - 1` in both cases.
 */
JS_EXTERN const char *JS_DupCString(JSContext *ctx, const char *ptr)
{
    if (ptr)
        JS_DupValue(ctx, JS_MKPTR(JS_TAG_STRING, (JSString *)ptr - 1));
    return ptr;
}

/*
 * Makes the next interrupt check of `ctx` call the interrupt handler (they otherwise come once in
 * JS_INTERRUPT_COUNTER_INIT back branches and calls).
 */
JS_EXTERN void JS_RequestInterruptPoll(JSContext *ctx)
{
    ctx->interrupt_counter = 0;
}
