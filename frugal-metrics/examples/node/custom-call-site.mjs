// Custom call site example (Node) — instrument an AI call that does NOT go
// through a wrapped SDK client.
//
// This is the case the auto-wrappers can't cover: here we call OpenAI's REST
// API directly with fetch() — no `openai` package — as a stand-in for an
// internal model gateway or any raw-HTTP provider call. We wrap it with
// `trackAICall` so it still shows up as a call site, attributed to THIS file
// and function, with token usage and latency.
//
// Env (see ../README.md):
//   FRUGAL_API_KEY, FRUGAL_PROJECT_ID  -> emit metrics to Frugal
//   OPENAI_API_KEY                     -> the raw HTTP call below

import { trackAICall, shutdown } from "@frugalco/frugal-sdk-node";

const MODEL = "gpt-4o-mini";

// An internal helper that calls a model over raw HTTP and returns the parsed
// response (text + usage). Nothing Frugal-specific here — this is your code.
async function callModelGateway(text) {
  const res = await fetch("https://api.openai.com/v1/chat/completions", {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Authorization: `Bearer ${process.env.OPENAI_API_KEY}`,
    },
    body: JSON.stringify({
      model: MODEL,
      messages: [
        { role: "system", content: "You summarize text in one sentence." },
        { role: "user", content: text },
      ],
    }),
  });
  if (!res.ok) throw new Error(`gateway ${res.status}: ${await res.text()}`);
  return res.json();
}

// The instrumented call site. `trackAICall` times the body, attributes it to
// `summarize` in this file, emits metrics when it finishes, and records an
// error metric (re-throwing) if the body throws. Call `report(...)` with
// whatever usage the response gives you.
async function summarize(text) {
  return trackAICall(
    { provider: "openai", model: MODEL, operation: "chat" },
    async (report) => {
      const data = await callModelGateway(text);
      report({
        inputTokens: data.usage?.prompt_tokens,
        outputTokens: data.usage?.completion_tokens,
        responseModel: data.model,
      });
      return data.choices[0].message.content.trim();
    },
  );
}

async function main() {
  const summary = await summarize(
    "Frugal Metrics instruments your AI clients so you can see per-call-site " +
      "token usage and cost — even for calls that don't use an official SDK.",
  );
  console.log("Summary:", summary);

  // Short-lived script: flush + tear down before exit so the final metric
  // window isn't dropped. (Long-running servers don't need this.)
  await shutdown();
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
