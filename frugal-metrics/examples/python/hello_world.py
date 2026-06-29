"""Frugal Metrics -- Python "hello world".

The ONLY Frugal-specific change is wrapping each client at construction.
Everything else is ordinary OpenAI / Anthropic SDK usage.

Required env (see ../README.md):
    FRUGAL_API_KEY, FRUGAL_PROJECT_ID  -> emit metrics to Frugal
    OPENAI_API_KEY, ANTHROPIC_API_KEY  -> the provider calls below

If the FRUGAL_* vars are unset, the wrappers no-op and this still runs.
"""

from anthropic import Anthropic
from openai import OpenAI

from frugal_metrics import shutdown, wrap_anthropic, wrap_openai

# Wrap the clients. Same type, same methods -- just instrumented.
openai_client = wrap_openai(OpenAI())
anthropic_client = wrap_anthropic(Anthropic())

PROMPT = "Say hello from Frugal Metrics in one short sentence."


def ask_openai() -> None:
    res = openai_client.chat.completions.create(
        model="gpt-4o-mini",
        messages=[{"role": "user", "content": PROMPT}],
    )
    print("OpenAI    :", (res.choices[0].message.content or "").strip())


def ask_anthropic() -> None:
    res = anthropic_client.messages.create(
        model="claude-haiku-4-5-20251001",
        max_tokens=100,
        messages=[{"role": "user", "content": PROMPT}],
    )
    text = "".join(block.text for block in res.content if block.type == "text")
    print("Anthropic :", text.strip())


def main() -> None:
    ask_openai()
    ask_anthropic()
    # This is a short-lived script: metrics export on an interval (default 60s),
    # so flush + tear down before exit or the final window is dropped.
    # (Long-running servers don't need this.)
    shutdown()
    print("\nDone. Check the Frugal Metrics Instrumentation card in a minute or two.")


if __name__ == "__main__":
    main()
