/// Exceptions of the high-level API.
module quickjs_ng.exception;

/// A JavaScript exception converted to a D exception.
/// Holds only plain strings (no JS handles), so it is safe to keep, copy and let the
/// D GC collect at any time. When it propagates out of a native callback back into JS, the
/// original thrown JS value is re-thrown if its runtime still holds it (the last exception
/// taken in that runtime), so JS sees the same object; otherwise an error is rebuilt from
/// `jsName` and `msg`.
class JSException : Exception
{
    /// Identifies the original JS value kept by the runtime (0: none, e.g. created in D).
    package(quickjs_ng) ulong jsToken;

    /// JS error class name, e.g. "TypeError" (empty if a non-Error value was thrown).
    string jsName;
    /// JS `stack` property, if any.
    string jsStack;

    this(string message, string jsName = "", string jsStack = "",
        string file = __FILE__, size_t line = __LINE__) @safe pure nothrow
    {
        super(message, file, line);
        this.jsName = jsName;
        this.jsStack = jsStack;
    }
}
