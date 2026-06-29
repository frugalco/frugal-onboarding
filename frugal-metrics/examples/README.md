# Examples

Runnable programs for each language. Each directory has two:

- **Basic wrapping** (`index.mjs` / `hello_world.py`) — the whole integration:
  install the SDK, wrap a client, make a normal model call. The only
  Frugal-specific line is the `wrap*` call.
- **Custom call site** (`custom-call-site.mjs` / `custom_call_site.py`) — the
  escape hatch: instrument a **raw-HTTP** model call that doesn't go through a
  wrapped SDK client, using `trackAICall` / `track_ai_call`.

| Example | Stack |
|---------|-------|
| [`node/`](./node/) | Node.js (ESM) — basic wrapping + custom call site |
| [`python/`](./python/) | Python — basic wrapping + custom call site |

## Before you run either

Set your Frugal write token and project ID (see
[Getting your write token](../getting-your-token.md)) plus the provider key(s) you
want to exercise:

```bash
export FRUGAL_API_KEY="<your-frugal-write-token>"
export FRUGAL_PROJECT_ID="<your-frugal-project-id>"

export OPENAI_API_KEY="<your-openai-key>"        # for the OpenAI call
export ANTHROPIC_API_KEY="<your-anthropic-key>"  # for the Anthropic call
```

Then follow the README in each example directory.

> If `FRUGAL_API_KEY` / `FRUGAL_PROJECT_ID` are unset, the wrappers no-op and the
> programs still work — they just don't emit metrics. That's the safe-by-default
> behavior, not an error.

After running, check the **Frugal Metrics Instrumentation** card — the connection
indicator should go green and a call site named after the example's function
should appear. See [Verifying & troubleshooting](../verifying-and-troubleshooting.md).
