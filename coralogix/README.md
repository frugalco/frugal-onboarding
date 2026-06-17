# Frugal Coralogix Setup

This guide walks you through connecting your Coralogix account to Frugal for cost
monitoring and observability data collection.

## Overview

Frugal connects to Coralogix using a single **team API key** with read-only
permissions. Once connected, Frugal reads your usage, logs, and metrics to
attribute and estimate your Coralogix spend.

Unlike most platforms, **Coralogix bills in "units," not dollars** — its APIs
report how much you consume, not what you pay. Frugal estimates cost as
`units × your unit price`. See [Cost estimates](#cost-estimates) below.

Connecting Coralogix is done entirely in the **Frugal UI** — there's no script to
run. You only need to create one API key in Coralogix first, then paste it (along
with your Coralogix login URL) into Frugal.

## Key Differences from Cloud Providers

- **No IAM system**: Coralogix uses API keys, not service accounts or roles.
- **You create the key**: Frugal can't provision keys for you — you generate a
  scoped, read-only key in the Coralogix UI (steps below).
- **Region is auto-detected**: You don't need to know or select your region.
  Frugal reads it from your Coralogix login URL.
- **Cost is estimated, not invoiced**: Coralogix returns consumption in units;
  the dollar figure depends on your contract's unit price.

## Prerequisites

- **Coralogix account**: An active Coralogix account.
- **Permission to create a team API key**: Access to **Data Flow → API Keys** in
  the Coralogix UI.
- **Your Coralogix login URL**: The address you use to sign in to Coralogix, e.g.
  `https://yourteam.app.us2.coralogix.com`. Just copy it from your browser's
  address bar — Frugal detects the region from it automatically.

## Step 1 — Create a Team API key in Coralogix

Create a dedicated, read-only API key for Frugal. Do this in the Coralogix UI:

1. **Log in to Coralogix.**
2. Go to **Data Flow → API Keys**.
3. Click **Generate New API Key**.
4. **Name** it something recognizable, e.g. `frugal-readonly`.
5. **Owner / Scope**: choose **Team-level**.
   - ⚠️ Do *not* use a personal (user-level) key — those stop working when the
     user who created them leaves or is deactivated. A team key keeps the
     integration running.
6. **Presets**: attach **both** of the following read-only presets:
   - ✅ **`DataQuerying`** — lets Frugal read your metrics and logs.
   - ✅ **`DataUsage`** — lets Frugal read your billing-unit usage.
7. **Save**, then **copy the key value immediately**.

## Step 2 — Connect Coralogix in Frugal

In the Frugal onboarding screen, find the **Coralogix** card under
**Observability** and click **Connect Coralogix**. Fill in three fields:

1. **Coralogix login URL** *(required)*
   - Paste the URL you use to sign in to Coralogix, e.g.
     `https://yourteam.app.us2.coralogix.com`.
   - Frugal shows a live preview confirming the detected region as you type — you
     don't need to select a region yourself.

2. **API key** *(required)*
   - Paste the team API key you created in Step 1

3. **Estimated price per unit (USD)** *(optional)*
   - Leave blank to use Coralogix's list price of **$1.50/unit**.
   - Enter your negotiated rate if your contract differs (see
     [Cost estimates](#cost-estimates)).

Click **Test connection**, then **Connect Coralogix** once the checks pass.

## Step 3 — Test Connection

When you click **Test connection**, Frugal runs two real, read-only queries
against your Coralogix tenant and shows a checklist:

| Check | What it confirms |
|-------|------------------|
| **Query metrics** | Frugal can read your metrics (`DataQuerying` preset) |
| **Fetch logs** | Frugal can read your logs (`DataQuerying` preset) |

- **Both pass** → the **Connect Coralogix** button enables. Click it to save.
- **Any fail** → the button stays disabled and Frugal points you at the missing
  permission. Re-check that your key has the `DataQuerying` preset.

After connecting, the Coralogix card flips to a green **Connected** state showing
your detected region and login domain. You can re-test, update settings, or
remove the integration from the same dialog at any time.

## Cost estimates

Coralogix's APIs report **consumption in units**, never dollars — there is no
billing endpoint. Frugal estimates your cost as:

```
estimated cost = units consumed × your unit price
```

- **Default unit price**: $1.50/unit (Coralogix's public list price).
- **Your price**: List price is rarely what you actually pay — most contracts
  have negotiated or volume-discounted rates. **Check your Coralogix agreement
  for your unit price** and enter it in the optional price field for an accurate
  estimate.
- **Estimate vs. invoice**: The unit consumption Frugal reports is exact (it's
  real API data). The dollar figure is an estimate and won't reconcile
  to-the-penny with your Coralogix invoice, which also reflects commitments,
  discounts, and minimums.

## Security

- **Read-only access**: The `DataQuerying` + `DataUsage` presets grant read
  access only — Frugal cannot modify anything in your Coralogix account.
- **Team-scoped key**: Uses a dedicated team API key, not personal credentials.
- **Secure storage**: The key is stored encrypted and never logged or displayed
  in plaintext.

### Key rotation

To rotate the key: generate a new team API key in Coralogix (Step 1), open the
Coralogix card in Frugal, click **Update Settings**, paste the new key, and save.
Then delete the old key in Coralogix.

### Revoking access

To fully remove Frugal's access:

1. In Coralogix, go to **Data Flow → API Keys**.
2. Find the `frugal-readonly` key.
3. **Deactivate or delete** it.
4. Remove the Coralogix integration from the Frugal UI.

## Troubleshooting

**The connection test fails on "Query metrics" or "Fetch logs"**
- The key is missing the `DataQuerying` preset. Edit the key in Coralogix (or
  generate a new one) and attach `DataQuerying`.

**Connected fine, but cost data never appears / first cost run errors**
- The key is missing the `DataUsage` preset — this is verified only on the first
  cost run, so it can pass the dialog test but fail later. Add `DataUsage` to the
  key in **Data Flow → API Keys**.

**The integration stopped working unexpectedly**
- You may have used a personal (user-level) key whose owner was deactivated.
  Generate a **team-level** key instead and update it in Frugal.

**"Doesn't look like a Coralogix URL"**
- Make sure you pasted your full login URL (e.g.
  `https://yourteam.app.us2.coralogix.com`), copied from your browser's address
  bar while signed in to Coralogix.

## Support

For issues or questions:

1. Confirm your key is **team-level** and has **both** the `DataQuerying` and
   `DataUsage` presets.
2. Re-run the connection test in the Frugal Coralogix dialog.
3. Contact Frugal support with any error messages shown in the dialog.
