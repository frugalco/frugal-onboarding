# Frugal MCP Connect

This guide walks you through connecting an AI assistant — Claude Code, Claude
Desktop, OpenAI Codex, or Cursor — to your Frugal project over the
[Model Context Protocol](https://modelcontextprotocol.io) (MCP).

## Overview

Once connected, your assistant can answer questions about your project's Frugal
data directly in your editor or chat — for example:

- *"What are the biggest cost traps in this project?"*
- *"Show me the fix for the RDS N+1 finding and apply it here."*
- *"Which of our LLM call sites cost the most last week?"*
- *"Review this branch for cost traps before I open a PR."*

Frugal hosts the MCP server — there's nothing to install or run. You add one URL
to your assistant and sign in with your normal Frugal login.

## Key Differences from Other Integrations

- **You connect your assistant to Frugal**, not Frugal to a provider. There's no
  cloud account, key, or permission to grant.
- **No API keys**: Your assistant signs in through your browser using the same
  login as the Frugal console. There's no token to create, copy, or rotate.
- **One project per connection**: Each connection URL is scoped to a single
  Frugal project. To use several projects, add one connection per project.

## Prerequisites

- **A Frugal login** with access to the project you want to connect.
- **A supported assistant**: Claude Code, Claude Desktop (or claude.ai), the
  Codex CLI, the Codex desktop app, or Cursor.
  - Custom connectors in Claude Desktop / claude.ai depend on your Claude plan,
    and on Team and Enterprise plans an organization owner may need to add the
    connector first.

## Step 1 — Open MCP Connect in Frugal

1. Sign in to the Frugal console and open the project you want to connect.
2. Go to **Settings** (the onboarding screen).
3. Find the **MCP Connect** card and click **Connect…**
4. Pick your assistant: **Claude Code**, **Codex CLI**, **Claude Desktop**,
   **Codex Desktop**, or **Cursor**.
5. Click **Copy**.

The dialog fills in your project for you. The connection URL looks like:

```
https://app.frugal.co/mcp/<your-project-id>
```

## Step 2 — Add Frugal to your assistant

### Claude Code

Run the command copied from the dialog:

```bash
claude mcp add --transport http frugal https://app.frugal.co/mcp/<your-project-id>
```

The first time Claude Code uses the server, it opens your browser to sign in.
You can also run `/mcp` in Claude Code, select **frugal**, and authenticate from
there.

**Recommended:** allow Frugal's tool once so Claude Code doesn't ask for
confirmation on every call. Run `/permissions` and add an allow rule for:

```
mcp__frugal
```

This allows every Frugal command without a prompt, including recording review
results and — if you're a project admin — ignoring or restoring fixes. Skip the
rule if you'd rather approve each call.

### Codex CLI

Run the command copied from the dialog:

```bash
codex mcp add frugal --url https://app.frugal.co/mcp/<your-project-id>
```

Codex opens your browser to sign in the first time it connects.

### Claude Desktop / claude.ai

1. Open **Settings → Connectors → Add custom connector**.
2. Paste the URL copied from the dialog.
3. Sign in when Claude prompts you, then start a new chat.

### Codex Desktop

1. Open **Settings** (your account, bottom-left) **→ MCP servers → Add server**.
2. Name it `frugal`, choose **Streamable HTTP**, and paste the URL copied from
   the dialog.
3. Save, restart Codex, then click **Authenticate** to sign in.

### Cursor

Cursor has no add command, so the dialog gives you an `mcp.json` entry instead:

```json
{
  "mcpServers": {
    "frugal": {
      "url": "https://app.frugal.co/mcp/<your-project-id>"
    }
  }
}
```

1. Open `~/.cursor/mcp.json` to use Frugal in every project, or
   `.cursor/mcp.json` to use it in one repository.
2. Add the `frugal` entry under `mcpServers`, keeping any servers already
   listed — don't paste over the whole file.
3. Save, then sign in when Cursor prompts you.

### Other MCP clients

Any client that supports **remote MCP servers over Streamable HTTP with OAuth**
can connect using the same URL. Point it at
`https://app.frugal.co/mcp/<your-project-id>` and complete the browser sign-in
when prompted.

## Step 3 — Verify the connection

Ask your assistant:

> Use the frugal tool to run `help`.

It should list the commands available to you. In Claude Code, `/mcp` also shows
**frugal** as connected.

## What your assistant can do

Frugal exposes a single `frugal` tool with commands for:

- **Fixes** — list tracked fixes with estimated savings, and fetch full detail
  including any patch.
- **Cost traps** — list detected cost traps with severity and monthly impact,
  and the fix approaches for each.
- **AI usage** — per-call-site calls, tokens, errors, and estimated cost from
  [Frugal Metrics](../frugal-metrics/README.md).
- **Knowledge base** — search and read what Frugal has learned about your
  project.
- **Reviews** — review a plan or a branch for cost traps.

It also provides two ready-made prompts:

| Prompt | What it does | In Claude Code |
|--------|--------------|----------------|
| **investigate** | Research a question about your project's cost data | `/mcp__frugal__investigate` |
| **review** | Review a plan or the current branch for cost traps | `/mcp__frugal__review` |

## Security

- **Your login, your access**: The assistant sees exactly what you can see in
  the Frugal console — nothing more.
- **No API keys to create or rotate**: Sign-in uses standard OAuth, and
  your assistant holds a short-lived token that it refreshes automatically.
- **Frugal never touches your systems**: The MCP server never modifies your
  code, repositories, or cloud accounts. Any code change is made by *your*
  assistant, on your machine, under your control.
- **Minimal writes**: The only things recorded in Frugal are review results
  (so your team can see them) and, for project admins, marking a fix as ignored
  or restoring it.

### Disconnecting

Remove the server from your assistant:

- **Claude Code**: `claude mcp remove frugal`
- **Codex CLI**: `codex mcp remove frugal`
- **Claude Desktop / Codex Desktop**: remove the connector in Settings.
- **Cursor**: delete the `frugal` entry from your `mcp.json`.

## Troubleshooting

**Sign-in succeeds but every call fails with "Authentication required" or
"Invalid token"**
- If you belong to more than one Frugal organization, you may have signed in to
  the wrong one. Switch to the organization that owns the project in the Frugal
  console, then re-authenticate the connection (in Claude Code: `/mcp` →
  **frugal** → re-authenticate).

**"Token expired"**
- Your assistant normally refreshes automatically. If the error persists,
  re-authenticate the connection.

**"No Frugal project matches …"**
- The URL doesn't point to a project you can access. Copy the URL again from
  the **MCP Connect** dialog inside the correct project.

**"… has no published iteration yet, so there is no customer-visible data to
read"**
- Frugal hasn't finished its first analysis of this project. Try again once
  results appear in the console.

**"This MCP connection is scoped to a single project and cannot query another
one"**
- Each connection covers one project. Add a separate connection (with a
  different name, e.g. `frugal-prod`) for each additional project.
- Anything keyed to the server name uses the new name: in Claude Code, the
  allow rule becomes `mcp__frugal-prod`, the prompts become
  `/mcp__frugal-prod__investigate` and `/mcp__frugal-prod__review`, and you
  remove it with `claude mcp remove frugal-prod`.

**Claude Code asks for confirmation on every call**
- Add the `mcp__frugal` allow rule (see [Claude Code](#claude-code)).

## Support

For issues or questions:

1. Re-copy the URL from the **MCP Connect** dialog and re-add the server.
2. Re-authenticate the connection in your assistant.
3. Contact Frugal support with the exact error message your assistant shows.
