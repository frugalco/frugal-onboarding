# Installation

You instrument a service in three steps:

1. [Install the SDK](#1-install-the-sdk) for your language.
2. [Wrap each AI client](#2-wrap-your-clients) immediately after you construct it.
3. [Set the environment variables](#3-environment-variables) (token + project ID).

The wrap functions return the **same client object**, so nothing else in your
code changes. If the required environment variables aren't set, the wrappers
**no-op** and hand back your client untouched — it's safe to commit the wrap code
before you've configured anything.

> [!NOTE]
> Need your token first? See [Getting your write token](./getting-your-token.md).

> [!TIP]
> Instrumenting an existing codebase? Frugal can generate the wrap patch for you —
> see [Bootstrapping an existing codebase](./README.md#bootstrapping-an-existing-codebase).

---

## Node.js / TypeScript

Package: **`@frugalco/frugal-sdk-node`**

### 1. Install the SDK

```bash
npm install @frugalco/frugal-sdk-node

# Plus whichever provider SDKs you use (peer dependencies):
npm install openai @anthropic-ai/sdk
```

Requires **Node.js 18.19+ or 20.6+**.

### 2. Wrap your clients

Import the wrap functions, then wrap each supported client right after it's
constructed. The import of the provider client is whatever you already have — the
wrap line is the only change.

```ts
import { wrapOpenAI, wrapAnthropic, wrapBedrock } from "@frugalco/frugal-sdk-node";
```

**OpenAI / Azure OpenAI** → `wrapOpenAI`

```ts
import OpenAI from "openai";                  // already in the code
const openai = wrapOpenAI(new OpenAI());      // wrap the existing client

import { AzureOpenAI } from "openai";         // already in the code
const azure = wrapOpenAI(new AzureOpenAI());  // wrap the existing client
```

**Anthropic (+ Bedrock / Vertex variants)** → `wrapAnthropic`

```ts
import Anthropic from "@anthropic-ai/sdk";                       // already in the code
const anthropic = wrapAnthropic(new Anthropic());               // wrap the existing client

import { AnthropicBedrock } from "@anthropic-ai/bedrock-sdk";    // already in the code
const bedrock = wrapAnthropic(new AnthropicBedrock());          // wrap the existing client

import { AnthropicVertex } from "@anthropic-ai/vertex-sdk";      // already in the code
const vertex = wrapAnthropic(new AnthropicVertex());            // wrap the existing client
```

> [!IMPORTANT]
> The Bedrock and Vertex Anthropic clients ship as **separate npm packages**
> (`@anthropic-ai/bedrock-sdk` / `@anthropic-ai/vertex-sdk`), not `@anthropic-ai/sdk`.
> Use the import you already have for each.

**AWS Bedrock (native AWS SDK)** → `wrapBedrock`

```ts
import { BedrockRuntimeClient } from "@aws-sdk/client-bedrock-runtime";  // already in the code
const bedrock = wrapBedrock(new BedrockRuntimeClient({ region: "us-east-1" }));
```

Covers `InvokeModel` / `InvokeModelWithResponseStream` / `Converse` /
`ConverseStream` across every Bedrock model.

### 3. Environment variables

See [Environment variables](#environment-variables) below — identical for both
languages.

---

## Python

Package: **`frugal-sdk-python`** (installed name) — imported as **`frugal_metrics`**.

### 1. Install the SDK

```bash
pip install frugal-sdk-python

# Plus whichever provider SDKs you use:
pip install openai anthropic
```

Requires **Python 3.9+**.

### 2. Wrap your clients

> [!IMPORTANT]
> The install name (`frugal-sdk-python`) differs from the import name
> (`frugal_metrics`).

```python
from frugal_metrics import wrap_openai, wrap_anthropic, wrap_bedrock
```

**OpenAI / Azure OpenAI (sync + async)** → `wrap_openai`

```python
from openai import OpenAI            # already in the code
client = wrap_openai(OpenAI())       # wrap the existing client

from openai import AsyncOpenAI       # already in the code
client = wrap_openai(AsyncOpenAI())  # wrap the existing client

from openai import AzureOpenAI       # already in the code
client = wrap_openai(AzureOpenAI())  # wrap the existing client
```

**Anthropic (sync + async, + Bedrock / Vertex variants)** → `wrap_anthropic`

```python
from anthropic import Anthropic, AsyncAnthropic, AnthropicBedrock, AnthropicVertex

client = wrap_anthropic(Anthropic())
client = wrap_anthropic(AsyncAnthropic())
client = wrap_anthropic(AnthropicBedrock())   # needs the anthropic[bedrock] extra
client = wrap_anthropic(AnthropicVertex())    # needs the anthropic[vertex] extra
```

> [!NOTE]
> In Python these are all top-level exports of the `anthropic` package (the
> Bedrock/Vertex variants require the `anthropic[bedrock]` / `anthropic[vertex]`
> extras).

**AWS Bedrock (boto3 / aiobotocore)** → `wrap_bedrock`

```python
import boto3                                                       # already in the code
client = wrap_bedrock(boto3.client("bedrock-runtime", region_name="us-east-1"))
```

Covers `invoke_model` / `invoke_model_with_response_stream` / `converse` /
`converse_stream` across **every model on Bedrock** (Anthropic, OpenAI gpt-oss,
Amazon Nova, Meta Llama, Mistral, Cohere, AI21, DeepSeek, …). Cross-region
inference-profile prefixes (`us.`, `eu.`, `apac.`, …) are preserved in
`gen_ai.request.model`, and async clients (`aiobotocore` / `aioboto3`) are
detected automatically.

### 3. Environment variables

See below.

---

## Environment variables

### Required

| Variable | Purpose |
|----------|---------|
| `FRUGAL_API_KEY` | Your **write token** — a per-tenant writer bearer token. Revealed in the Frugal UI (Settings → *Frugal Metrics Instrumentation* → **Reveal write token**). Treat it as a secret. |
| `FRUGAL_PROJECT_ID` | The Frugal project this deployment belongs to. Metrics are attributed per project, so the same repo deployed as several microservices won't collide. Pre-filled for you in the UI. |

```bash
export FRUGAL_API_KEY="<your-write-token>"
export FRUGAL_PROJECT_ID="<your-project-id>"
```

If either is missing, the SDK stays a no-op — no metrics are sent and your client
is returned unchanged.

### Optional

| Variable | Purpose |
|----------|---------|
| `FRUGAL_COMPONENTS` | Comma-separated component names (e.g. `ai-handler,reco`). When set, each metric is *also* emitted once per component (tagged `frugal.component`) on top of the project-total series, so usage can be viewed for the whole project or split by component. |
| `FRUGAL_CUSTOMER_ID` | Customer ID issued by Frugal. When unset, your tenant is identified server-side from the token and the `frugal.customer_id` label is omitted. |
| `FRUGAL_OTEL_EXPORTER_OTLP_ENDPOINT` | OTLP collector URL. Defaults to Frugal's production collector (`https://metrics.frugal.co/opentelemetry/v1/metrics`). Only set this to point at a non-prod environment. Falls back to `OTEL_EXPORTER_OTLP_ENDPOINT`. |
| `FRUGAL_OTEL_EXPORTER_OTLP_HEADERS` | Export auth headers (e.g. `Authorization=Bearer …`). Overrides the header built from `FRUGAL_API_KEY`. Falls back to `OTEL_EXPORTER_OTLP_HEADERS`. |
| `FRUGAL_REPO_ROOT` | Absolute path to your source root — the prefix stripped from `caller_file` so call sites show as repo-relative paths. Defaults to the process working directory. |
| `FRUGAL_PATH_BLOCK_LIST` | Comma-separated repo-relative paths to skip when attributing the caller, so calls made *through* an internal AI helper land on your business code. See [Advanced usage → Internal-library attribution](./advanced-usage.md#internal-library-attribution). |
| `FRUGAL_DISABLED` | Set to `1` to disable all instrumentation **without removing the wrap code**. |

### Advanced

| Variable | Purpose |
|----------|---------|
| `FRUGAL_METRIC_EXPORT_INTERVAL_MS` | Export cadence in milliseconds. Default `60000` (60s). Metrics are aggregated and exported on this interval, **not** per call, so overhead stays low regardless of call volume. |
| `FRUGAL_MAX_CALL_SITES` | Cardinality cap — the maximum number of distinct `(caller_file, caller_function)` pairs to attribute. Default `500`. Set to `0` to disable the cap. |
| `FRUGAL_PROMPT_ANALYSIS_SAMPLE_RATE` | Fraction (0–1) of calls that run the prompt-quality analyzer (history depth, noise ratio, cache-prefix stability, structured-output hints). Default `0.1`. Set to `0` to disable, `1` for every call. Token-side metrics are always 100% — never sampled. Raise it for low-volume trials so signals appear sooner; keep it low in high-volume production to bound per-call CPU. |

---

## Best practices

- **Wrap once, reuse the client.** Wrapping is idempotent and safe; create the
  wrapped client at startup and reuse it.
- **Don't change your existing imports** of `openai` / `anthropic` / the AWS SDK —
  the wrap line is the only addition.
- **Skip already-wrapped clients** and test/example code.
- **No `init()` call is needed.** Configuration is read from the environment; if
  the required vars are unset, the wrappers no-op.

---

## Streaming

Streaming works with **no extra setup**. A wrapped client returns a drop-in
streaming response that passes events through unchanged and emits metrics when the
stream finishes. One caveat for OpenAI: opt in to usage so token counts are
available in the stream.

```python
# OpenAI — opt in to include_usage for token counts in streams
stream = client.chat.completions.create(
    model="gpt-4o",
    messages=[...],
    stream=True,
    stream_options={"include_usage": True},
)
for chunk in stream:
    ...

# Anthropic — token counts are available natively, no opt-in needed
stream = anthropic_client.messages.create(
    model="claude-sonnet-4-20250514",
    max_tokens=1024,
    messages=[...],
    stream=True,
)
for event in stream:
    ...
```

(The Node SDK behaves the same way; for OpenAI streaming, set
`stream_options: { include_usage: true }`.)

---

## Safety guarantees

The SDK is designed to never break your application:

- If a **required env var is unset**, the wrap functions return your client
  **completely unmodified**, with zero overhead.
- If any part of the instrumentation **fails at runtime** (telemetry init, stack
  walking, metric emission), your original SDK call still executes normally — the
  SDK never raises its own exceptions into your code.
- **Wrapping is idempotent** — wrapping the same client twice is safe.

---

## What we support

Frugal instruments the **official OpenAI, Anthropic, and AWS Bedrock SDK
clients**, pointed at their **official hosts**. A few rules keep your data clean:

- ✅ Wrap only clients your code already constructs (the constructors listed
  above). Don't add new clients or change call sites.
- ✅ The client's import must resolve to one of the supported packages. A class
  with the same name imported from a different package is **not** supported.
- ❌ **Don't wrap a client pointed at a non-official host.** An OpenAI/Anthropic
  client constructed with a custom `baseURL` (Node) / `base_url` (Python) aimed at
  e.g. `openrouter.ai`, `together.xyz`, `api.groq.com`, `api.deepseek.com`, or a
  self-hosted/localhost endpoint is an OpenAI/Anthropic-*compatible* third party
  Frugal does not support — wrapping it would mis-tag the traffic. Official hosts:
  - OpenAI → `api.openai.com`, `*.openai.azure.com`
  - Anthropic → `api.anthropic.com`
- ❌ **Don't wrap unsupported libraries** (Google Gemini, Cohere, Mistral,
  LangChain, a dedicated OpenRouter SDK, …). Only the OpenAI, Anthropic, and AWS
  Bedrock SDKs are supported.
- ℹ️ The auto-wrappers only instrument official **SDK** clients. If your code makes
  **raw HTTP** calls to a provider API, either migrate it to the official SDK and
  wrap it, **or** instrument it directly as a
  [custom call site](./advanced-usage.md#custom-call-sites).

---

**Next:** [Verify metrics are flowing →](./verifying-and-troubleshooting.md) ·
or explore [Advanced usage](./advanced-usage.md) (custom call sites, lifecycle, debug).
