// Frugal Metrics — Node.js "hello world".
//
// The ONLY Frugal-specific change is wrapping each client at construction.
// Everything else is ordinary OpenAI / Anthropic SDK usage.
//
// Required env (see ../README.md):
//   FRUGAL_API_KEY, FRUGAL_PROJECT_ID  -> emit metrics to Frugal
//   OPENAI_API_KEY, ANTHROPIC_API_KEY  -> the provider calls below
//
// If the FRUGAL_* vars are unset, the wrappers no-op and this still runs.

import { wrapOpenAI, wrapAnthropic, shutdown } from "@frugalco/frugal-sdk-node";
import OpenAI from "openai";
import Anthropic from "@anthropic-ai/sdk";

// Wrap the clients. Same type, same methods — just instrumented.
const openai = wrapOpenAI(new OpenAI());
const anthropic = wrapAnthropic(new Anthropic());

async function askOpenAI() {
  const res = await openai.chat.completions.create({
    model: "gpt-4o-mini",
    messages: [{ role: "user", content: "Say hello from Frugal Metrics in one short sentence." }],
  });
  console.log("OpenAI    :", res.choices[0].message.content?.trim());
}

async function askAnthropic() {
  const res = await anthropic.messages.create({
    model: "claude-haiku-4-5-20251001",
    max_tokens: 100,
    messages: [{ role: "user", content: "Say hello from Frugal Metrics in one short sentence." }],
  });
  const text = res.content.map((b) => (b.type === "text" ? b.text : "")).join("");
  console.log("Anthropic :", text.trim());
}

async function main() {
  await askOpenAI();
  await askAnthropic();
  // This is a short-lived script: metrics export on an interval (default 60s),
  // so flush + tear down before exit or the final window is dropped.
  // (Long-running servers don't need this.)
  await shutdown();
  console.log("\nDone. Check the Frugal Metrics Instrumentation card in a minute or two.");
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
