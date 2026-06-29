# Getting your write token

To send metrics, the SDK needs two things, both available in the Frugal UI:

- **`FRUGAL_API_KEY`** — your tenant's **write token** (a bearer token).
- **`FRUGAL_PROJECT_ID`** — the project these metrics belong to (pre-filled).

You get both from the **Frugal Metrics Instrumentation** card on your project's
settings/onboarding page.

---

## Step 1 — Open the instrumentation card

In the Frugal UI, go to your project's **Settings / Onboarding** page and find the
**Frugal Metrics Instrumentation** card. It shows:

- An **enable/disable toggle** for the feature on this project.
- A **Reveal write token** button.
- A **connection indicator** (the plug icon) showing whether telemetry is
  currently arriving — see [Verifying & troubleshooting](./verifying-and-troubleshooting.md).

> [!NOTE]
> **Who can see what.** Revealing the token requires **admin** access to the
> project. Other project members see a read-only *Enabled / Disabled* badge and
> the connection indicator, but can't reveal the token or change the toggle.

---

## Step 2 — Make sure instrumentation is enabled

The card has a master toggle for this project. It is **on by default for new
projects**. When it's **off**, Frugal stops collecting and rendering
instrumentation data for the project (and stops suggesting that new AI clients be
wrapped), even if your service is still emitting metrics.

Admins can flip it from the card, which always reflects the current state for
this project.

---

## Step 3 — Reveal the write token

Click **Reveal write token**. A dialog shows a ready-to-paste environment snippet
with your token and project ID already filled in:

```bash
export FRUGAL_API_KEY="<your-write-token>"
export FRUGAL_PROJECT_ID="<your-project-id>"
```

Use **Copy config** to copy it. Then set those variables on the service you're
instrumenting (your deployment's secret manager, container env, `.env`, etc.).

> [!WARNING]
> **Treat the write token as a secret.** Anyone holding it can write metrics to
> your tenant. Store it the way you store other credentials; don't commit it to
> source control. The UI never caches it.

The snippet may also include a commented `FRUGAL_COMPONENTS` example for splitting
your stats by component (otherwise everything rolls up to the project):

```bash
# optional — split stats by component (else all stats roll up to the project)
# export FRUGAL_COMPONENTS="ai-handler,recommendation"
```

You don't normally need to set an OTLP endpoint — the SDK defaults to Frugal's
production collector. See [Installation → Environment variables](./installation.md#environment-variables)
for the full list of optional overrides.

---

## Step 4 — Install, wrap, deploy

With the variables set, follow [Installation](./installation.md) to install the
SDK and wrap your clients, then deploy. Once real traffic flows through a wrapped
client, the connection indicator on the card turns **green** (telemetry seen in
the last 24h) and your call sites start appearing in the dashboards.

See [Verifying & troubleshooting](./verifying-and-troubleshooting.md) to confirm
everything is wired up.

---

## Reference: who can do what

- **Reveal the write token / enable / disable instrumentation** — requires
  **admin** access to the project.
- **View the enabled state and connection indicator** — available to any project
  member (read-only).

`FRUGAL_PROJECT_ID` is the **base project ID** for your project (it's filled into
the snippet automatically). The same project ID can be reused across multiple
services/microservices — metrics are kept distinct per call site, and you can
further split them with `FRUGAL_COMPONENTS`.

---

**Next:** [Install the SDK and wrap your clients →](./installation.md)
