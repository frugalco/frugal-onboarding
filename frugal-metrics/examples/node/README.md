# Node.js examples

Two programs:

- [`index.mjs`](./index.mjs) — the basics: wrap an OpenAI and an Anthropic client
  and make one call to each.
- [`custom-call-site.mjs`](./custom-call-site.mjs) — a custom call site: instrument
  a **raw-HTTP** model call that doesn't go through a wrapped SDK client.

## Run them

```bash
cd examples/node
npm install

node index.mjs              # basic wrapping (needs OPENAI_API_KEY + ANTHROPIC_API_KEY)
node custom-call-site.mjs   # custom call site (needs OPENAI_API_KEY)
```

Make sure the environment variables from [`../README.md`](../README.md) are set
first.

## What to look at — basic wrapping

The only Frugal lines in [`index.mjs`](./index.mjs) are:

```js
import { wrapOpenAI, wrapAnthropic } from "@frugalco/frugal-sdk-node";

const openai    = wrapOpenAI(new OpenAI());
const anthropic = wrapAnthropic(new Anthropic());
```

Everything after that is ordinary OpenAI / Anthropic SDK usage. The wrapped
clients have the exact same interface as the originals.

TypeScript works identically — the same `wrapOpenAI(new OpenAI())` call, just in a
`.ts` file.

## What to look at — custom call site

[`custom-call-site.mjs`](./custom-call-site.mjs) calls the OpenAI REST API
directly with `fetch()` (no `openai` package) — the case the auto-wrappers can't
cover. The instrumentation is `trackAICall`:

```js
import { trackAICall } from "@frugalco/frugal-sdk-node";

async function summarize(text) {
  return trackAICall(
    { provider: "openai", model: MODEL, operation: "chat" },
    async (report) => {
      const data = await callModelGateway(text);   // your raw-HTTP call
      report({
        inputTokens: data.usage?.prompt_tokens,
        outputTokens: data.usage?.completion_tokens,
        responseModel: data.model,
      });
      return data.choices[0].message.content.trim();
    },
  );
}
```

The call site is attributed to `summarize` in this file, exactly as if it had gone
through a wrapped client. For calls that span function boundaries, use the manual
handle (`startAICall(...)` → `.end()` / `.fail()`) instead — see
[Advanced usage → Custom call sites](../../advanced-usage.md#custom-call-sites).
