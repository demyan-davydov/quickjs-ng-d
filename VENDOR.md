# Vendored upstream

- Project: QuickJS-NG, https://github.com/quickjs-ng/quickjs
- Tag: v0.18.0
- Commit: d7215b0ad3fc2c562e8317fd9bca058fd4863804
- Location: `vendor/quickjs-ng/` (tests, docs, examples and test262 removed; `.git` removed)
- Compiled sources: `quickjs.c libregexp.c libunicode.c dtoa.c` (the upstream `qjs_sources`
  without `quickjs-libc.c`) plus `abi/abi_probe.c`. `quickjs.c` is compiled through
  `ext/quickjs_ext.c`, which `#include`s it unchanged and adds our extensions.
- Vendored sources are NOT patched. Extensions (`ext/quickjs_ext.c`, bound in `c_api.d`):
  `JS_DupCString` (adds a reference to a string from `JS_ToCStringLen*`; mirrors `js_free_cstring`).
  `JS_RequestInterruptPoll` (zeroes `JSContext.interrupt_counter`, so the next check calls the
  interrupt handler).
  On update, check that `js_free_cstring` still computes the string as `(JSString *)ptr - 1`, and
  that `js_poll_interrupts` resets the counter before it calls the handler.
- Defines/flags (from upstream CMake): `-std=gnu11 -funsigned-char -DQUICKJS_NG_BUILD -D_GNU_SOURCE`.
- To update: replace the directory, bump `quickjs_ng.constants` version constants, re-diff
  `quickjs.h` against `source/quickjs_ng/{types,constants,c_api}.d`, run `dub test`.
