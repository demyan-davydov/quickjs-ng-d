/// Internal helpers that avoid GC allocations at the D/C boundary.
module quickjs_ng.util;

import core.stdc.stdlib : malloc, free, abort;
import core.stdc.string : memcpy;
import core.exception : onOutOfMemoryError;
import core.memory : GC;

package:

/// Temporary NUL-terminated copy of a D string: in an inline buffer when it fits, otherwise
/// in malloc memory (never the GC). Use as a local: `auto z = CStr!256(s); f(z.ptr);`
/// The pointer is valid while the struct lives.
struct CStr(size_t N = 256)
{
    private char[N] small = void;
    private char* heap;

    @disable this(this);

    this(scope const(char)[] s) nothrow @nogc @trusted
    {
        char* dst;
        if (s.length < N)
            dst = small.ptr;
        else
        {
            heap = cast(char*) malloc(s.length + 1);
            if (heap is null)
                onOutOfMemoryError();
            dst = heap;
        }
        if (s.length)
            memcpy(dst, s.ptr, s.length);
        dst[s.length] = '\0';
    }

    ~this() nothrow @nogc @trusted
    {
        if (heap !is null)
            free(heap);
    }

    // Computed on each call (no self-pointer stored), so moving the struct is harmless.
    @property const(char)* ptr() return nothrow @nogc @trusted
    {
        return heap !is null ? heap : small.ptr;
    }
}

/// A D `Error` (assert failure, range violation, ...) reached a native callback. Unwinding it
/// through QuickJS' C frames would leave the engine in an undefined state, so stop here.
noreturn fatalError(Throwable e) nothrow @nogc @trusted
{
    import core.stdc.stdio : fprintf, stderr;
    fprintf(stderr, "quickjs_ng: D Error in a native callback: %.*s\n  at %.*s:%zu\n",
        cast(int) e.msg.length, e.msg.ptr, cast(int) e.file.length, e.file.ptr, e.line);
    abort();
}

// ---- GC values handed to C code ----

private final class Pinned(D)
{
    D value;
    this(D v) @safe { value = v; }
}

/// Keeps `value` (a delegate, a class reference...) alive for the D GC while C code holds the
/// returned pointer: a fresh GC root per call, so pinning the same value twice is fine.
/// Release with `unpin` (typically from a QuickJS finalizer); read with `pinned!D`.
void* pin(D)(D value) @trusted
{
    auto box = new Pinned!D(value);
    GC.addRoot(cast(void*) box);
    return cast(void*) box;
}

/// ditto
void unpin(void* p) nothrow @nogc @trusted
{
    GC.removeRoot(p);
}

/// ditto
D pinned(D)(void* p) nothrow @nogc @trusted
{
    return (cast(Pinned!D) p).value;
}
