# Python examples

Two programs:

- [`hello_world.py`](./hello_world.py) — the basics: wrap an OpenAI and an
  Anthropic client and make one call to each.
- [`custom_call_site.py`](./custom_call_site.py) — a custom call site: instrument
  a **raw-HTTP** model call that doesn't go through a wrapped SDK client.

## Run them

```bash
cd examples/python
python -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt

python hello_world.py        # basic wrapping (needs OPENAI_API_KEY + ANTHROPIC_API_KEY)
python custom_call_site.py   # custom call site (needs OPENAI_API_KEY)
```

Make sure the environment variables from [`../README.md`](../README.md) are set
first.

## What to look at — basic wrapping

The only Frugal lines in [`hello_world.py`](./hello_world.py) are:

```python
from frugal_metrics import wrap_openai, wrap_anthropic

openai_client = wrap_openai(OpenAI())
anthropic_client = wrap_anthropic(Anthropic())
```

Everything after that is ordinary OpenAI / Anthropic SDK usage. The wrapped
clients have the exact same interface as the originals (sync and async are both
supported — this example is sync).

## What to look at — custom call site

[`custom_call_site.py`](./custom_call_site.py) calls the OpenAI REST API directly
with `urllib` (no `openai` package) — the case the auto-wrappers can't cover. The
instrumentation is `track_ai_call`:

```python
from frugal_metrics import track_ai_call

def summarize(text: str) -> str:
    with track_ai_call(system="openai", request_model=MODEL, operation="chat") as span:
        data = call_model_gateway(text)            # your raw-HTTP call
        usage = data.get("usage", {})
        span.set_usage(
            input_tokens=usage.get("prompt_tokens"),
            output_tokens=usage.get("completion_tokens"),
            response_model=data.get("model"),
        )
        return data["choices"][0]["message"]["content"].strip()
```

The call site is attributed to `summarize` in this file, exactly as if it had gone
through a wrapped client. For calls that span function boundaries, use the manual
handle (`start_ai_call(...)` → `.success()` / `.error()`) instead — see
[Advanced usage → Custom call sites](../../advanced-usage.md#custom-call-sites).
