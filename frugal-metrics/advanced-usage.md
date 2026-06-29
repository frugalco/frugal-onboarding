# Advanced usage

The [auto-wrappers](./installation.md) cover the common case. This page covers the
escape hatches and lifecycle controls:

- [Custom call sites](#custom-call-sites) — instrument calls that don't go through
  a wrapped client.
- [Internal-library attribution](#internal-library-attribution) — make attribution
  land on your code, not your helper library.
- [Flushing & graceful shutdown](#flushing--graceful-shutdown) — don't lose the
  last window of metrics in short-lived processes.
- [Debug logging](#debug-logging) — find out *why* the SDK is doing nothing.

> [!NOTE]
> **Language coverage.** Both Python and Node.js are covered. The two SDKs mirror
> each other but differ in naming — Python uses snake_case and a `with` context
> manager; Node uses camelCase and a callback. Each form is shown per language.

---

## Custom call sites

For AI calls that **don't go through a wrapped client** — a raw HTTP call to a
model gateway, a CLI shell-out, or an internal helper that returns raw usage — you
can mark the call site yourself and feed in the usage you have. You get the same
metrics and the same caller attribution as the auto-wrappers.

### Context-manager form (Python)

Best when the call fits inside one block. The block times the call and emits
metrics on exit (or an error metric if it raises — the exception always
propagates):

```python
from frugal_metrics import track_ai_call

with track_ai_call(system="anthropic", request_model="claude-sonnet-4-20250514") as span:
    res = my_custom_llm_call(prompt)
    span.set_usage(
        input_tokens=res.usage.input_tokens,
        output_tokens=res.usage.output_tokens,
        response_model=res.model,
    )
```

Works the same around an `await` in async code. Call `set_usage(...)` once the
response is back; if you never call it, you still get a call-count and a latency
point.

### Manual-handle form (Python)

For calls that span function boundaries, where a single `with` block won't fit:

```python
from frugal_metrics import start_ai_call

span = start_ai_call(system="anthropic", request_model="claude-sonnet-4-20250514")
try:
    res = my_custom_llm_call(prompt)
    span.success(
        input_tokens=res.usage.input_tokens,
        output_tokens=res.usage.output_tokens,
        response_model=res.model,
    )
except BaseException as exc:
    span.error(exc)
    raise
```

`success()` and `error()` finalize the call **exactly once** and are idempotent —
extra calls are ignored.

### Callback form (Node)

Node's equivalent of the context manager is `trackAICall(info, fn)` — it runs
`fn`, times it, and emits metrics when it finishes (or an error metric if `fn`
throws; your return value and any error always pass through untouched):

```ts
import { trackAICall } from "@frugalco/frugal-sdk-node";

const answer = await trackAICall(
  { provider: "anthropic", model: "claude-sonnet-4-20250514" },
  async (report) => {
    const res = await myCustomLlmCall(prompt);
    report({
      inputTokens: res.usage.input_tokens,
      outputTokens: res.usage.output_tokens,
      responseModel: res.model,
    });
    return res.text;
  },
);
```

Works with sync or `async` callbacks. Call `report(usage)` once the response is
back; if you never call it, you still get a call-count and latency point.

### Manual-handle form (Node)

For calls that span function boundaries, `startAICall(info)` returns a handle you
finalize yourself with `end()` (success) or `fail()` (error):

```ts
import { startAICall } from "@frugalco/frugal-sdk-node";

const call = startAICall({ provider: "anthropic", model: "claude-sonnet-4-20250514" });
try {
  const res = await myCustomLlmCall(prompt);
  call.end({
    inputTokens: res.usage.input_tokens,
    outputTokens: res.usage.output_tokens,
    responseModel: res.model,
  });
} catch (err) {
  call.fail(err);
  throw err;
}
```

`end()` and `fail()` finalize the call **exactly once** and are idempotent — so a
`try/finally` that always calls `end()` won't double-count.

### Parameters

**Metadata** (all optional):

| Python (`track_ai_call` / `start_ai_call`) | Node (`trackAICall` / `startAICall` `info`) | Default | Maps to |
|--------------------------------------------|----------------------------------------------|---------|---------|
| `system` | `provider` | `"custom"` | `gen_ai.system` |
| `operation` | `operation` | `"chat"` | `gen_ai.operation.name` |
| `request_model` | `model` | `"<unknown>"` | `gen_ai.request.model` |

To also run the sampled prompt analyzer, pass the prompt shape:
Python `messages` / `system_prompt` / `tools` / `response_format` / `max_tokens`;
Node `messages` / `system` / `tools` / `responseFormat` / `maxTokens`.

**Usage** (all optional):

| Python (`set_usage` / `success`) | Node (`report` / `end`) |
|----------------------------------|--------------------------|
| `input_tokens` | `inputTokens` |
| `output_tokens` | `outputTokens` |
| `cache_read_tokens` | `cacheReadTokens` |
| `cache_write_tokens` | `cacheWriteTokens` |
| `reasoning_tokens` | `reasoningTokens` |
| `response_model` | `responseModel` |

The same env-var configuration, safety guarantees, and exported metrics apply to
custom call sites as to the auto-wrappers.

---

## Internal-library attribution

If your code calls an internal helper that wraps the AI SDK (e.g.
`acme_ai_helpers`), attribution would otherwise land on the *helper's* file, not
on your business code. Add the helper's path(s) to the block list so the SDK walks
past them when it picks the caller:

```bash
export FRUGAL_PATH_BLOCK_LIST="src/acme_ai_helpers,libs/llm_utils"
```

Paths are repo-relative (relative to `FRUGAL_REPO_ROOT`, which defaults to the
process working directory). With this set, `frugal.caller_file` /
`frugal.caller_function` point at *your* call site, not the wrapper.

---

## Flushing & graceful shutdown

Metrics export on a periodic interval (default 60s, see
`FRUGAL_METRIC_EXPORT_INTERVAL_MS`). A **short-lived process** — a CLI, a batch
job, a serverless invocation, a test run — can exit before the next export and
silently drop its final window of metrics. Flush or shut down to avoid that.

### Python

```python
from frugal_metrics import flush, shutdown

flush()     # force an immediate export; the SDK keeps recording afterwards
shutdown()  # flush + tear down the provider (rebuilt lazily on the next wrap)
```

Both are **safe no-ops when the SDK was never initialized** and never raise.

For processes that exit on their own, opt in to automatic flush-on-exit:

```python
from frugal_metrics import enable_auto_shutdown

enable_auto_shutdown()   # flush + shutdown via atexit, plus SIGTERM / SIGINT
```

`enable_auto_shutdown` always registers an `atexit` hook, and (when
`handle_signals=True`, the default) installs SIGTERM/SIGINT handlers that
flush + shutdown and then **chain to whatever handler was previously installed**,
so your own handler still runs. Off the main thread, signal registration is
unavailable and it falls back to atexit-only. It is **idempotent**.

> [!WARNING]
> It's **opt-in** because installing signal handlers is intrusive. If you run your
> own signal handling, don't pass `handle_signals=True` — call `shutdown()` from
> inside your own handler instead.

### Node

```js
import { flush, shutdown } from "@frugalco/frugal-sdk-node";

await flush();     // force an immediate export; the SDK keeps recording afterwards
await shutdown();  // flush + tear down the provider (rebuilt lazily on the next wrap)
```

Both are **safe no-ops when the SDK was never initialized** and never throw.

For processes that exit on their own, opt in to automatic flush-on-exit:

```js
import { enableAutoShutdown } from "@frugalco/frugal-sdk-node";

enableAutoShutdown(); // flush + shutdown on beforeExit / SIGTERM / SIGINT
```

`enableAutoShutdown` registers a `beforeExit` handler plus SIGTERM/SIGINT
handlers; on a signal it flushes and then exits with code 0 (pass
`{ exitOnSignal: false }` to skip the exit). It is **idempotent** — repeat calls
add no duplicate listeners.

> [!WARNING]
> It's **opt-in** because installing signal handlers is intrusive. If you run your
> own signal handling, don't call `enableAutoShutdown` — `await shutdown()` from
> inside your own handler instead.

---

## Debug logging

The SDK is **silent by design** — when misconfigured it degrades to a no-op. To
see *why* it's doing nothing (a missing env var, an instrument-build failure, a
cardinality-cap hit, or an export that keeps failing), register a debug callback.

### Python

```python
from frugal_metrics import set_debug_callback

def on_debug(level, message, context=None):
    # level: "info" | "warn" | "error"
    # message: human-readable string
    # context: optional dict of structured detail, e.g. {"stage": "setup_failed"}
    getattr(my_logger, level if level != "warn" else "warning")(
        "[frugal-metrics] %s", message, extra=context or {}
    )

set_debug_callback(on_debug)
```

This is a **structural-diagnostics hook, not a per-call trace.** It fires only for
structural or persistent problems — missing/invalid configuration, setup failures,
cardinality-cap hits, and *consecutive* export failures (one de-duped `error`,
re-armed on the next success). Ordinary transient per-call API errors are **not**
emitted — those are your own API errors and already visible to you.

Notes:

- **A throwing callback is swallowed** — an exception in your callback never
  escapes into the SDK or your code.
- **Issues are replayed.** Configuration runs lazily and may happen before you
  register; diagnostics emitted beforehand are held in a small bounded buffer and
  replayed in order the moment you call `set_debug_callback`. **Register once at
  startup** to catch them all.
- The callback is global and thread-safe. Pass `None` to clear it.

### Node

```js
import { setDebugCallback } from "@frugalco/frugal-sdk-node";

setDebugCallback((level, message, context) => {
  // level: "info" | "warn" | "error"
  // message: human-readable string
  // context: optional structured detail, e.g. { stage: "setup_failed" }
  myLogger[level](`[frugal-metrics] ${message}`, context);
});
```

Same semantics as Python: structural diagnostics only, a throwing callback is
swallowed, and buffered init/config diagnostics are replayed when you register, so
**register once at startup**. Pass `null` to clear the callback.

See also [Verifying & troubleshooting → Verify locally with the console
exporter](./verifying-and-troubleshooting.md#3-verify-locally-with-the-console-exporter)
for a zero-config way to see metrics printed to stdout.
