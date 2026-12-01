/// ES module support: source loader, native (D-implemented) modules, module evaluation.
module quickjs_ng.jsmodule;

import quickjs_ng.c_api;
import quickjs_ng.context;
import quickjs_ng.exception;
import quickjs_ng.runtime;
import quickjs_ng.value;
import quickjs_ng.util;

/// Returns the source of module `name` (already normalized), or null if it does not exist.
alias ModuleLoader = string delegate(string name);

private extern (C) nothrow
{
    void loaderFinalizer(JSRuntime* rt, void* arg)
    {
        unpin(arg);
    }

    JSModuleDef* loaderTramp(JSContext* raw, const(char)* moduleName, void* opaque)
    {
        import core.stdc.string : strlen;
        auto load = pinned!ModuleLoader(opaque);
        auto rt = JS_GetRuntime(raw);
        Runtime.enterCallback(rt);
        scope (exit) Runtime.leaveCallback(rt);
        string name = moduleName[0 .. strlen(moduleName)].idup;
        try
        {
            string src = load(name);
            if (src is null)
            {
                JS_ThrowReferenceError(raw, "could not load module '%s'", moduleName);
                return null;
            }
            auto buf = CStr!1024(src);
            JSValue f = JS_Eval(raw, buf.ptr, src.length, moduleName,
                JS_EVAL_TYPE_MODULE | JS_EVAL_FLAG_COMPILE_ONLY);
            if (JS_IsException(f))
                return null;
            auto m = cast(JSModuleDef*) JS_VALUE_GET_PTR(f);
            JS_FreeValue(raw, f); // the module stays registered in the context
            return m;
        }
        catch (Throwable t)
        {
            throwToJS(raw, t);
            return null;
        }
    }

    int nativeModuleInit(JSContext* raw, JSModuleDef* m)
    {
        JSValue priv = JS_GetModulePrivateValue(raw, m);
        scope (exit) JS_FreeValue(raw, priv);
        JSValue arg = JS_NewInt64(raw, cast(long) m); // user-space pointers fit in 2^53
        JSValue r = JS_Call(raw, priv, JS_UNDEFINED, 1, &arg);
        if (JS_IsException(r))
            return -1;
        JS_FreeValue(raw, r);
        return 0;
    }
}

/// Installs a loader that supplies module sources from D. Replaces a previous loader.
/// Imports are normalized by QuickJS' default resolver (relative names are resolved
/// against the importer).
void setModuleLoader(ref Runtime rt, ModuleLoader loader) @trusted
{
    if (!rt)
        throw new JSException("operation on an empty quickjs_ng.Runtime");
    void* h = pin(loader);
    JS_AddRuntimeFinalizer(rt.handle, &loaderFinalizer, h);
    JS_SetModuleLoaderFunc(rt.handle, null, &loaderTramp, h);
}

/// Exports of a native module, valid only inside its init delegate.
struct NativeExports
{
    private Context ctx;
    private JSModuleDef* m;

    @property Context context() nothrow @nogc @safe { return ctx; }

    void set(T)(scope const(char)[] name, auto ref T value) @trusted
    {
        auto v = ctx.make(value);
        auto zn = CStr!128(name);
        if (JS_SetModuleExport(ctx.handle, m, zn.ptr, v.take()) < 0)
            throw ctx.takeException();
    }
}

alias NativeModuleInit = void delegate(ref NativeExports exports);

/// Registers a module implemented in D. `exportNames` must list every export that `init`
/// sets; `init` runs lazily when the module is first instantiated by an import.
/// Note: a module is registered per context.
void defineNativeModule(Context ctx, scope const(char)[] name, scope const(char[])[] exportNames,
    NativeModuleInit init) @trusted
{
    if (!ctx)
        throw new JSException("operation on an empty quickjs_ng.Context");
    auto zname = CStr!128(name);
    auto m = JS_NewCModule(ctx.handle, zname.ptr, &nativeModuleInit);
    if (m is null)
        throw ctx.takeException();
    foreach (e; exportNames)
    {
        auto ze = CStr!128(e);
        if (JS_AddModuleExport(ctx.handle, m, ze.ptr) < 0)
            throw ctx.takeException();
    }
    // The init delegate lives in a closure stored as the module's private value, so its
    // lifetime is that of the module (no global registry, no manual cleanup).
    auto f = ctx.newFunction("init", 1, (Context c, Value self, scope Value[] a) {
        NativeExports ex;
        ex.ctx = c;
        ex.m = cast(JSModuleDef*) a[0].to!long;
        init(ex);
        return Value.init;
    });
    JS_SetModulePrivateValue(ctx.handle, m, f.take());
}

/// Runs pending jobs and unwraps a promise without throwing: returns its value, or an
/// exception Value if a job threw, the promise was rejected (the rejection reason becomes the
/// pending exception) or it is still pending. Non-promises are returned unchanged.
Value trySettle(Context ctx, Value p) nothrow @nogc @trusted
{
    if (!ctx)
        return Value.init; // nothing can settle `p` here: the throwing form reports an empty Context
    if (!p.isValid || p.isException)
        return p;
    Context failed;
    if (ctx.runtime.tryExecutePendingJobs(failed) < 0)
        return Value.adopt(failed, JS_EXCEPTION);
    final switch (p.promiseState)
    {
        case JSPromiseStateEnum.JS_PROMISE_FULFILLED:
            return p.promiseResult;
        case JSPromiseStateEnum.JS_PROMISE_REJECTED:
            auto r = p.promiseResult;
            JS_PromiseMarkAsHandled(ctx.handle, p.raw);
            JS_Throw(ctx.handle, r.take()); // the reason becomes the pending exception
            return Value.adopt(ctx, JS_EXCEPTION);
        case JSPromiseStateEnum.JS_PROMISE_PENDING:
            return ctx.throwError("promise is still pending (unresolved top-level await?)");
        case JSPromiseStateEnum.JS_PROMISE_NOT_A_PROMISE:
            return p;
    }
}

/// Runs pending jobs and unwraps a promise: returns its value or throws `JSException`
/// if it was rejected. Non-promises are returned unchanged.
Value settle(Context ctx, Value p) @safe
{
    return rethrown(trySettle(ctx, p));
}

/// Evaluates module source and waits for its completion, without throwing.
Value tryRunModule(Context ctx, scope const(char)[] code, scope const(char)[] name = "<module>") nothrow @nogc @safe
{
    return trySettle(ctx, ctx.tryEvalModule(code, name));
}

/// Evaluates module source and waits for its completion; throws if it failed.
Value runModule(Context ctx, scope const(char)[] code, scope const(char)[] name = "<module>") @safe
{
    return rethrown(tryRunModule(ctx, code, name));
}

/// Imports module `name` without throwing; returns its namespace object or an exception Value.
Value tryImportModule(Context ctx, scope const(char)[] name) nothrow @nogc @trusted
{
    if (!ctx)
        return Value.init;
    auto zname = CStr!256(name);
    return trySettle(ctx, Value.adopt(ctx, JS_LoadModule(ctx.handle, "", zname.ptr, JS_UNDEFINED)));
}

/// Imports module `name` (via the loader or a native module) and returns its namespace object.
Value importModule(Context ctx, scope const(char)[] name) @safe
{
    return rethrown(tryImportModule(ctx, name));
}
