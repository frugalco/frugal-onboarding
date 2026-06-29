# Verifying & troubleshooting

Once you've [wrapped your clients](./installation.md) and [set the
environment](./getting-your-token.md), here's how to confirm metrics are flowing —
and what to check if they aren't.

---

## Confirm metrics are flowing

Metrics appear within a few minutes of real traffic hitting a wrapped client.
There are several ways to check, easiest first — the connection indicator (1) is
all most people need; the rest are for deeper debugging.

### 1. The connection indicator (no setup)

On the **Frugal Metrics Instrumentation** card, the **plug icon** reflects live
ingest:

- 🟢 **Connected** — telemetry received in the last 24 hours.
- ⚪️ **No recent telemetry** — data was seen before, but not in the last 24h.
- *(hidden)* — telemetry has never been received for this project.

Click the icon to open **Call Site Activity**, which lists the top call sites seen
in the last 30 days with their hit counts and **last-seen** times. This is the
fastest way to confirm a specific function is being captured. (Last-seen times
older than 24h are highlighted so stale call sites stand out.)

### 2. The dashboards

Open the **Instrumentation overview** and **Call sites** pages (see the [metrics
reference](./metrics-reference.md#where-you-see-it-the-dashboards)). If your call
sites show up with calls and tokens, you're done.

### 3. Verify locally with the console exporter

Before you point at Frugal at all, you can confirm the SDK is wrapping and
recording correctly by exporting to **stdout** instead of the network. Set the
OTLP endpoint to empty:

```bash
export FRUGAL_API_KEY=local
export FRUGAL_PROJECT_ID=my-project
export FRUGAL_OTEL_EXPORTER_OTLP_ENDPOINT=     # empty → console exporter
export FRUGAL_METRIC_EXPORT_INTERVAL_MS=5000   # flush every 5s so you see output fast
python my_script.py                            # or: node my_script.mjs
```

You should see JSON metric records with `gen_ai.*` and `frugal.*` attributes
printed every few seconds. If you see them locally but not in Frugal, the problem
is connectivity or configuration (token / endpoint / toggle), not your wrapping.

### 4. Turn on debug diagnostics

The SDK is silent when misconfigured. To find out *why* it's a no-op (missing env
var, setup failure, cardinality-cap hit, repeated export failures), register a
debug callback — see [Advanced usage → Debug logging](./advanced-usage.md#debug-logging).

---

## Troubleshooting

### No metrics appear at all

Work down this checklist:

1. **The wrapped client is the one making calls.** It's easy to wrap a client at
   construction but then call a *different*, unwrapped instance. Make sure the
   object you call `.chat.completions.create(...)` / `.messages.create(...)` on is
   the wrapped one.
2. **`FRUGAL_API_KEY` and `FRUGAL_PROJECT_ID` are set** in the running process's
   environment. If either is missing, the SDK is a **silent no-op** — your client
   works normally but no metrics are sent.
3. **`FRUGAL_DISABLED` is *not* set.** `FRUGAL_DISABLED=1` is a hard off switch.
4. **Real traffic has actually run.** No calls → no metrics. Run some load.
5. **Give it a flush interval.** Metrics are batched and exported periodically
   (see `FRUGAL_METRIC_EXPORT_INTERVAL_MS`). Allow a minute or two.
6. **The project toggle is on.** Check the *Frugal Metrics Instrumentation* card
   in the UI — with the toggle off, metrics may be written but won't render in the
   dashboards.

### Metrics are collected but the dashboards/pages are empty

The project's instrumentation toggle is **disabled**. Re-enable it on the *Frugal
Metrics Instrumentation* card (requires admin access). When disabled, the
instrumentation pages and AI cost-attribution skip entirely.

### A short-lived process (CLI / job / Lambda / tests) sends nothing

Metrics export on an interval (default 60s). A process that exits before the next
export drops its final window. Call `flush()` / `shutdown()` (or
`enable_auto_shutdown()`) before exit — see [Advanced usage → Flushing & graceful
shutdown](./advanced-usage.md#flushing--graceful-shutdown).

### Only some call sites show up

This is expected if:

- Some clients aren't wrapped, or are pointed at an **unsupported host** (an
  OpenAI/Anthropic-compatible third party — those are intentionally not
  instrumented; see [What we support](./installation.md#what-we-support)).
- A call site simply hasn't run recently. The Call Site Activity list uses a
  30-day window; idle call sites age out.
- You've hit the **call-site cardinality cap** (`FRUGAL_MAX_CALL_SITES`, default
  500). Distinct `(file, function)` pairs beyond the cap aren't attributed. Raise
  it, or set it to `0` to disable. A cap hit is reported through the [debug
  callback](./advanced-usage.md#debug-logging) and the internal-error metric.

### Attribution points at a helper library, not my code

If call sites resolve to an internal AI-helper module instead of your business
code, add that module to `FRUGAL_PATH_BLOCK_LIST` — see [Advanced usage →
Internal-library attribution](./advanced-usage.md#internal-library-attribution).

---

## Still stuck?

If telemetry still isn't arriving after the checklist above:

- Double-check the token was copied whole and matches the project you're viewing
  (re-reveal it from the card — it's project-scoped).
- Confirm outbound network access from your service to the OTLP endpoint (the
  default is Frugal's production collector; only override
  `FRUGAL_OTEL_EXPORTER_OTLP_ENDPOINT` for non-prod).
- Reach out to your Frugal contact with your project ID and one example call-site
  file/function you expect to see.

---

**Next:** see what the data unlocks in the [Metrics reference](./metrics-reference.md),
or instrument the tricky cases with [Advanced usage](./advanced-usage.md).
