# Frugal Metrics — AI Instrumentation

Frugal Metrics is a lightweight SDK that instruments your AI client libraries
(OpenAI, Anthropic, and AWS Bedrock — including Claude on Google Vertex) so Frugal
can show you **exactly where your AI spend comes from** — down to the file and
function that issued each model call —
and turn that into targeted, dollar-accurate cost-saving recommendations.

---

## Contents

| Doc | What's in it |
|-----|--------------|
| **[How it works](#how-it-works)** (below) | The big picture — what gets collected and how it flows to Frugal. |
| [Getting your write token](./getting-your-token.md) | Reveal your token + project ID in the Frugal UI and enable instrumentation. |
| [Installation](./installation.md) | Install and wrap your clients in **Node.js** and **Python**, plus environment variables and streaming. |
| [Advanced usage](./advanced-usage.md) | Custom call sites, internal-library attribution, flushing & graceful shutdown, and debug logging. |
| [Metrics reference](./metrics-reference.md) | The metrics we collect, how call-site attribution works, and how it powers Frugal Fixes. |
| [Verifying & troubleshooting](./verifying-and-troubleshooting.md) | Confirm metrics are flowing and debug when they aren't. |
| [Examples](./examples/) | Runnable Node and Python examples — basic wrapping and a custom call site. |

---

## Quickstart

**1. Get your token** (Frugal UI → Settings → *Frugal Metrics Instrumentation* →
**Reveal write token**) and set it on the service you want to instrument:

```bash
export FRUGAL_API_KEY="<your-write-token>"
export FRUGAL_PROJECT_ID="<your-project-id>"   # pre-filled in the UI
```

**2. Install the SDK and wrap your clients.**

Node.js / TypeScript — `@frugalco/frugal-sdk-node`:

```ts
import { wrapOpenAI } from "@frugalco/frugal-sdk-node";
import OpenAI from "openai";

const openai = wrapOpenAI(new OpenAI());   // ← the only change
```

Python — `frugal-sdk-python` (imported as `frugal_metrics`):

```python
from frugal_metrics import wrap_openai
from openai import OpenAI

client = wrap_openai(OpenAI())   # ← the only change
```

**3. Deploy and run your normal traffic.** Within a few minutes, the *Frugal
Metrics Instrumentation* card shows a green **connected** indicator, and your
call sites appear in the instrumentation dashboards.

That's the whole integration. See [Installation](./installation.md) for every
supported client and language.

---

## Bootstrapping an existing codebase

Instrumenting a large existing codebase? You don't have to find every client by
hand. With instrumentation enabled, Frugal scans the source you've already
connected, finds your OpenAI / Anthropic / Bedrock clients, and raises a **Frugal
Fix — "Integrate the Frugal SDK"** with a ready-to-apply **patch** that wraps them
for you. Review and download the patch from the Frugal UI, apply it with
`git apply`, confirm the diff, then set your [write token](./getting-your-token.md)
and deploy. The patch is a **starting point** — it only adds the `wrap*` calls and
returns the same clients, so nothing else in your code changes.

---

## How it works

The SDK wraps each AI client so that **every model call emits a small packet of
telemetry** — token counts, latency, errors, and prompt-shape signals — tagged
with the **source location** of the call (file + function). That telemetry is
sent over OpenTelemetry (OTLP) to Frugal's metrics backend, authenticated with
your write token and scoped to your project.

```mermaid
flowchart LR
    subgraph yourapp["Your service"]
        client["OpenAI / Anthropic / Bedrock client<br/>wrapped by Frugal SDK"]
    end
    subgraph frugal["Frugal"]
        collector["Metrics collector<br/>(OTLP ingest)"]
        store[("Metrics store")]
        tasks["Cost-attribution<br/>+ analysis"]
        ui["Dashboards<br/>& Frugal Fixes"]
    end

    client -- "OTLP + FRUGAL_API_KEY<br/>(per call-site telemetry)" --> collector
    collector --> store
    store --> tasks
    tasks --> ui

    billing["Your cloud / provider<br/>billing data"] --> tasks
```

Two streams come together inside Frugal:

1. **Per-call-site telemetry** from the SDK — how many calls each function makes,
   how many tokens, cache behavior, errors, latency, and prompt-quality signals.
2. **Provider billing data** Frugal already collects (Anthropic, OpenAI, AWS,
   GCP) — the authoritative dollar totals per model.

Frugal **proportionally distributes the billed dollars across your call sites**
using the token ratios from the telemetry. The result: instead of "we spent
$5,000 on Claude this month," you see *"`generateSummary()` in
`src/handlers/digest.ts` cost $487 this month, and 70% of it is uncached input
tokens you could be caching."* That precision is what makes Frugal Fixes
actionable. See the [metrics reference](./metrics-reference.md) for the full
picture.

### What's transparent about the wrapper

- The wrap function returns the **same client object** — same type, same methods,
  same return values. Your call sites don't change.
- It is a **safe no-op** if the required environment variables aren't set, so you
  can commit the wrap code and turn instrumentation on later via config.
- It only adds metric emission around each request; it does **not** proxy, batch,
  or alter your model traffic.

---

## Supported providers & languages

| Provider | Node.js (`@frugalco/frugal-sdk-node`) | Python (`frugal-sdk-python`) |
|----------|----------------------------------------|---------------------------|
| OpenAI / Azure OpenAI | `wrapOpenAI` | `wrap_openai` |
| Anthropic (+ Bedrock / Vertex variants) | `wrapAnthropic` | `wrap_anthropic` |
| AWS Bedrock (native SDK) | `wrapBedrock` | `wrap_bedrock` |

---

## Support

For issues or questions:

1. Confirm metrics are flowing with [Verifying & troubleshooting](./verifying-and-troubleshooting.md).
2. If they aren't, work through the [troubleshooting checklist](./verifying-and-troubleshooting.md#troubleshooting).
3. Contact Frugal support with an example call site
   (file + function) you expect to see.
