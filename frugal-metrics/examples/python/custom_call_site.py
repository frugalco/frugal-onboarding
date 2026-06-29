"""Custom call site example (Python) — instrument an AI call that does NOT go
through a wrapped SDK client.

This is the case the auto-wrappers can't cover: here we call OpenAI's REST API
directly with urllib (no `openai` package) as a stand-in for an internal model
gateway or any raw-HTTP provider call. We wrap it with `track_ai_call` so it
still shows up as a call site, attributed to THIS file and function, with token
usage and latency.

Env (see ../README.md):
    FRUGAL_API_KEY, FRUGAL_PROJECT_ID  -> emit metrics to Frugal
    OPENAI_API_KEY                     -> the raw HTTP call below
"""

import json
import os
import urllib.request

from frugal_metrics import shutdown, track_ai_call

MODEL = "gpt-4o-mini"


def call_model_gateway(text: str) -> dict:
    """Call a model over raw HTTP and return the parsed JSON (text + usage).

    Nothing Frugal-specific here — this is your code.
    """
    req = urllib.request.Request(
        "https://api.openai.com/v1/chat/completions",
        method="POST",
        headers={
            "Content-Type": "application/json",
            "Authorization": f"Bearer {os.environ['OPENAI_API_KEY']}",
        },
        data=json.dumps(
            {
                "model": MODEL,
                "messages": [
                    {"role": "system", "content": "You summarize text in one sentence."},
                    {"role": "user", "content": text},
                ],
            }
        ).encode(),
    )
    with urllib.request.urlopen(req) as resp:
        return json.load(resp)


def summarize(text: str) -> str:
    # `track_ai_call` times the block, attributes it to `summarize` in this
    # file, emits metrics on exit, and records an error metric (re-raising) if
    # the block raises. Call `set_usage(...)` with whatever usage you have.
    with track_ai_call(system="openai", request_model=MODEL, operation="chat") as span:
        data = call_model_gateway(text)
        usage = data.get("usage", {})
        span.set_usage(
            input_tokens=usage.get("prompt_tokens"),
            output_tokens=usage.get("completion_tokens"),
            response_model=data.get("model"),
        )
        return data["choices"][0]["message"]["content"].strip()


def main() -> None:
    summary = summarize(
        "Frugal Metrics instruments your AI clients so you can see per-call-site "
        "token usage and cost — even for calls that don't use an official SDK."
    )
    print("Summary:", summary)

    # Short-lived script: flush + tear down before exit so the final metric
    # window isn't dropped. (Long-running servers don't need this.)
    shutdown()


if __name__ == "__main__":
    main()
