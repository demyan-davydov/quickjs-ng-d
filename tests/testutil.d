/// Helpers shared by the unit tests.
module testutil;

import core.exception : AssertError;
import core.memory : GC;

/// Asserts that `body` allocates no GC memory in this thread. Warm up first (run the code once)
/// if the path has one-time initialization.
void assertNoGC(scope void delegate() body, string file = __FILE__, size_t line = __LINE__)
{
    const before = GC.allocatedInCurrentThread;
    body();
    const used = GC.allocatedInCurrentThread - before;
    if (used != 0)
    {
        import std.conv : to;
        throw new AssertError("allocated " ~ used.to!string ~ " bytes of GC memory", file, line);
    }
}

unittest // the helper itself detects allocations
{
    import std.exception : collectException;
    int[] sink;
    assert(collectException!AssertError(assertNoGC({ sink = new int[](16); })) !is null);
    assertNoGC({ int x = 1; x += 1; });
}
