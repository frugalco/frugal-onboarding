# Metrics reference

This page explains **what Frugal Metrics collects** for each AI call, **how that
becomes per-call-site spend**, and **how it powers Frugal Fixes**. You don't need
to know any of this to onboard — it's here so you understand what the dashboards
are showing you.

---

## The unit of measurement: the call site

Every metric is tagged with **where in your code the model call came from**:

- `frugal.caller_file` — the source file (e.g. `src/handlers/digest.ts`)
- `frugal.caller_function` — the function (e.g. `generateSummary`)

Together these form a **call site**. Metrics are also tagged with the provider
(`gen_ai.system`), the model (`gen_ai.request.model`), your project
(`frugal.project_id`), and — if you set `FRUGAL_COMPONENTS` — the component
(`frugal.component`).

This is what lets Frugal say "*this function* is your most expensive AI call site"
instead of just "*this model* is expensive."

---

## What we collect

The signals fall into five groups. Metric names are emitted in **dotted** form
(`frugal.gen_ai.calls`, `gen_ai.client.token.usage`, …). Frugal-specific series
use the `frugal.` prefix; standard OpenTelemetry GenAI series use `gen_ai.`.

### 1. Volume

| Signal | What it tells you |
|--------|-------------------|
| Call count (`frugal.gen_ai.calls`) | How many model calls each call site makes. |
| Batched share | How many of those calls went through a batch API (cheaper per token). |

### 2. Tokens

| Signal | What it tells you |
|--------|-------------------|
| Input / output tokens (`gen_ai.client.token.usage`, by `gen_ai.token.type`) | The core cost driver per call site. |
| Cache-read tokens (`frugal.gen_ai.cache_read_tokens`) | Input tokens served from prompt cache (much cheaper). |
| Cache-write tokens (`frugal.gen_ai.cache_write_tokens`) | Prompt prefixes written to cache. |
| Reasoning tokens (`frugal.gen_ai.reasoning_tokens`) | OpenAI reasoning (o-series) / Anthropic thinking tokens, where the model supports them. |
| Output-cap utilization (`frugal.gen_ai.output_cap_utilization`) | `output_tokens / max_tokens` when `max_tokens` is set — surfaces over-provisioned `max_tokens`. |

Token counts are the basis for dollar attribution (see [below](#how-spend-is-attributed)),
and they are recorded on **100% of calls** — never sampled.

### 3. Performance & reliability

| Signal | What it tells you |
|--------|-------------------|
| Latency distribution (`gen_ai.client.operation.duration`) | P50 / P95 / P99 request latency per call site, plus a histogram. |
| Errors (`frugal.gen_ai.errors`, by `frugal.error.type`) | Error rate and a breakdown by error type (rate limits, bad requests, server errors, …). These are your *provider* API errors. |
| SDK internal errors (`frugal.gen_ai.internal_errors`, by `frugal.internal_error.stage`) | Failures *inside* the instrumentation itself (e.g. a cardinality-cap hit). Almost always zero; useful when debugging missing data. |

### 4. Prompt quality

These signals are **sampled** (a fraction of calls, set by
`FRUGAL_PROMPT_ANALYSIS_SAMPLE_RATE`, default 10% — see
[Installation](./installation.md#advanced)) so they add minimal per-call cost.
They surface *why* a call site is expensive and where there's easy savings:

| Signal | What it tells you |
|--------|-------------------|
| History depth | Average number of messages sent per call — bloated conversation history is a common, silent cost. |
| Few-shot count | Average number of exemplars prepended before the real input. |
| Noise ratio | Share of the prompt that's HTML / base64 / whitespace — i.e. tokens you're paying for that add little. |
| Cache-prefix stability | How stable your `system` / `tools` / message-prefix blocks are — unstable prefixes defeat prompt caching. |
| Structured-output hint | Calls that ask for JSON *without* a schema — an opportunity to switch to structured output. |

### 5. Scoping labels

Every series carries a base set of attributes:

- `frugal.project_id` — your project (and `frugal.customer_id` when set);
  `frugal.component` is added on the per-component series when `FRUGAL_COMPONENTS`
  is set.
- `frugal.caller_file`, `frugal.caller_function` — the source location, auto-detected
  from the call stack.
- `gen_ai.system` — `openai`, `anthropic`, `aws.bedrock`, `vertex_ai`, or `custom`
  (the default for [hand-instrumented call sites](./advanced-usage.md#custom-call-sites)).
- `gen_ai.request.model` / `gen_ai.response.model` — the model requested / used.
- `gen_ai.operation.name` — `chat`, `text_completion`, or `embeddings`.
- `frugal.batched` — `true` for batch-API submissions, `false` otherwise.

---

## How spend is attributed

The SDK telemetry knows **how many tokens each call site used**, but not the
dollar cost. Frugal's billing integrations know the **authoritative dollar
totals per model** (from Anthropic, OpenAI, AWS, and GCP billing). Frugal joins
the two:

```mermaid
flowchart TB
    bill["Provider billing<br/>e.g. Claude Opus = $2,450 input tokens"]
    tele["SDK telemetry<br/>call-site A = 10M input tokens<br/>call-site B = 40M input tokens"]
    calc["Proportional split<br/>A = 10/50 → $490<br/>B = 40/50 → $1,960"]
    out["Per-call-site spend<br/>+ runtime + prompt-quality"]

    bill --> calc
    tele --> calc
    calc --> out
```

For each model, the billed cost of each token type is distributed across call
sites **in proportion to the tokens each call site consumed**. The runtime and
prompt-quality signals are attached to the same call site, so a single view shows
**what a function costs and why**.

> [!NOTE]
> **Accurate, not estimated.** Because the dollar totals come from real provider
> billing and only the *distribution* is derived from telemetry, the per-call-site
> figures roll up to your actual bill — they aren't price-list estimates. Cost
> figures follow Frugal's standard cost model (the headline `sustainableCost`
> includes permanent discounts and excludes temporary credits).

---

## Where you see it: the dashboards

Three pages render this data once telemetry is flowing:

| Page | What it shows |
|------|---------------|
| **Instrumentation overview** | Totals and rankings — calls, tokens, and errors by call site; call rate over time by model. The at-a-glance health of your AI usage. |
| **Call sites** | The most-active call sites (last 30 days), each linking to its detail page. Your "where do I look first" list. |
| **Call-site detail** | One call site, three sections: **Volume & Tokens** (throughput, input/output/cache/reasoning tokens, batched %), **Performance & Reliability** (latency P50/P95/P99, error rate and breakdown), and **Prompt Quality** (history depth, few-shot count, noise ratio, cache-prefix stability, JSON-without-schema hints). |

These pages read only from the metrics store, so they render even before billing
data is wired up — useful for confirming your integration immediately.

---

## How it powers Frugal Fixes

Per-call-site precision is what turns "you spend a lot on AI" into a specific,
dollar-quantified fix. Because Frugal knows the file, function, token mix, cache
behavior, prompt shape, and cost of each call site, it can raise targeted
recommendations such as:

- **Enable prompt caching** — "`generateSummary()` re-sends the same 8K-token
  system prompt on every call with no cache hits; caching it would save ~$X/mo."
- **Trim verbose prompts** — a call site with a high noise ratio or deep history.
- **Use structured output** — call sites asking for JSON without a schema.
- **Right-size the request** — excessive `max_tokens` or unbatched bulk calls.

Each fix points at the **exact call site** and carries the **dollar impact**
derived from that call site's real attributed spend — not a generic estimate.

> [!IMPORTANT]
> Instrumentation is the prerequisite for these AI-specific fixes — until a
> project is wrapped and emitting metrics, the per-call-site AI fixes can't be
> computed. Frugal surfaces this as a **"Missing Frugal SDK Instrumentation"**
> Frugal Fix that includes a generated patch to wrap your AI clients and get you
> started — see [Bootstrapping an existing codebase](./README.md#bootstrapping-an-existing-codebase).
