<p align="center"><picture>
  <source media="(prefers-color-scheme: dark)" srcset="app/brand/innergie-logo-reverse.svg">
  <img src="app/brand/innergie-logo-primary.svg" alt="innergie by HAUS 08" width="280">
</picture></p>

<h3 align="center">An AI energy agent for your home.<br>It knows what every plug costs, plans flexible devices for green hours, and never acts without your approval.</h3>

<p align="center">
  <a href="https://energy.haus08.com/demo/"><b>▶ Live demo (sample data)</b></a> ·
  <a href="docs/media/innergie-live-demo.mp4">Demo video</a> ·
  <a href="#architecture">Architecture</a> ·
  <a href="#safety-by-design">Safety by design</a>
</p>

![innergie dashboard](docs/media/dashboard.png)

> Final project of the **AI Agents & Automation** program at WBS Coding School (Dec 2026) – built and running in my own flat in Munich with real smart plugs and lamps.

## The problem

You only find out what your electricity costs when the yearly bill arrives. Smart-home apps show watts, not euros, and none of them tell you *what to do*. Giving an AI direct control over your sockets is not an option either: one hallucinated “turn off” on the plug that powers the Wi-Fi router, or a “turn on” for the heater, is a real-world problem.

## What innergie does

| | |
|---|---|
| **See** | Live watts and today's euros per device, measured (Shelly plugs) or estimated (WiZ / Govee lamps). |
| **Know the bill early** | Month-end projection incl. base fee, compared with your budget. Budget alerts go to Telegram and iPhone push (ntfy). |
| **Ask in plain language** | One agent behind the dashboard chat, Telegram and Siri: *“How is my month going?”*, *“What is using power right now?”* |
| **Daily insight** | Every morning the agent explains what changed and suggests one concrete action – you click *Set it up* or *Adjust first*. |
| **Plan for green hours** | Pick a flexible device and a deadline; the planner finds the greenest slot from the regional green-power forecast (GrünstromIndex). Nothing runs until you approve. |
| **Learn habits** | After 14 days of data innergie proposes automations from your routine (e.g. *office desk off at 19:30 on weekdays*). |
| **Automate safely** | Schedules and standby killers run through exactly the same rules as switching by hand, and every switch is logged with Undo. |

<table><tr>
<td width="50%"><img src="docs/media/planner.png" alt="Green-hours planner"><br><sub>Planner: proposal at the greenest time, waiting for approval</sub></td>
<td width="50%"><img src="docs/media/chat.png" alt="Agent chat"><br><sub>The agent explains the month – and refuses unsafe requests</sub></td>
</tr><tr>
<td><img src="docs/media/siri.png" alt="Siri"><br><sub>“Hey Siri, ask innergie” – short answers for voice</sub></td>
<td><img src="docs/media/devices.png" alt="Device rules"><br><sub>Per-device rules: switchable · ask first · max/day · essential</sub></td>
</tr></table>

## Architecture

```mermaid
flowchart LR
  subgraph Home
    S[Shelly plugs] --- W[WiZ / Govee lamps]
  end
  subgraph n8n["n8n (Docker, Cloudflare Tunnel)"]
    C[Collectors<br/>every minute] --> AG[Aggregator]
    AC[Energy Agent Core<br/>OpenAI + ~10 SQL tools]
    SW[Switch Device<br/>+ Planner + Automations]
    N[Insight · Budget guard ·<br/>Green hours · Notifications]
  end
  DB[(Supabase Postgres<br/>RPC functions + triggers + RLS)]
  UI[Dashboard<br/>Cloudflare Pages] -->|login, RPC| DB
  UI -->|chat / approve| AC
  TG[Telegram] --> AC
  SIRI[Siri Shortcut] --> AC
  Home --> C --> DB
  AC -->|read tools| DB
  AC -->|propose only| DB
  SW --> DB
  SW --> Home
  N --> DB
  N --> TG
  N --> PUSH[ntfy push]
```

**17 n8n workflows in 6 groups**: **collect** (Shelly, WiZ, Govee, aggregator) · **agent** (core, Telegram, Siri, dashboard chat) · **switch** (agent tool, dashboard switch, device tools) · **plan & automate** (planner, automation runner) · **insight** (daily insight, green hours, budget guard) · **notify** (push notifications).

**Core principle: code calculates, the LLM phrases.** Every number the agent says comes from a SQL function (`get_usage`, `get_month_projection`, `get_budget_status`, `green_hours`, `get_habits`, …). The daily-insight workflow even checks the AI's text afterwards: every number in it must appear in the calculated facts, otherwise it is rejected.

## Safety by design

The AI can only **read** and **propose**. Anything with a real effect is decided by code and by you.

- **Rules live in the database, not in the prompt.** Postgres triggers and RPC functions enforce *switchable*, *ask first*, *max switches per day* and *essential* – for the agent, the dashboard, automations and the planner alike.
- **Essential devices are never switched.** The TV-desk plug also powers the Wi-Fi router, so it is marked essential and no path can switch it.
- **The heater is never switched on automatically** (`never_auto_on`) – only off.
- **Ask first:** sensitive devices need a pending request plus a real “yes” from a later message.
- **Plans need approval** through the logged-in dashboard (Supabase Auth); the agent can only create a *proposed* plan.
- **Guardrails** on input and output (n8n Guardrails node, secret-format filter); the `service_role` key exists only in n8n credentials, the browser only has the publishable key + row-level security.
- **Every action is logged** in an audit table and shown in *Activity* with Undo.

## Tech stack

| Layer | Tools |
|---|---|
| Automation & agent | **n8n** (self-hosted in Docker), OpenAI chat model, n8n AI Agent + tools, Guardrails |
| Data & rules | **Supabase** – Postgres, SQL/PLpgSQL RPC functions, triggers, row-level security, Auth |
| Devices | Shelly plugs (local HTTP), WiZ (UDP), Govee (cloud API) |
| Channels | Dashboard chat, Telegram bot, Siri Shortcut, ntfy iPhone push |
| Data sources | Corrently GrünstromIndex (green-power forecast), tariff table per postcode |
| Front end | Single-file HTML/CSS/JS dashboard, Chart.js, Cloudflare Pages; brand “innergie by HAUS 08” |

## Repository

```
app/                 Dashboard (index.html) and the live demo (demo/index.html, mock data, no backend)
n8n/workflows/       17 exported n8n workflows (credentials removed)
n8n/snippets/        Agent tool nodes to paste into “Energy Agent Core”, WiZ UDP code
supabase/            SQL migrations: usage, projection, switching rules, automations, planner, learning, insights …
docs/setup/          Step-by-step setup notes written during the build
docs/media/          Screenshots and the 60-second demo video
```

## Run it yourself

1. Create a Supabase project and run the SQL files in `supabase/` (they were applied step by step during the build; `switch_device_fix1…6` are incremental fixes on `switch_device.sql`).
2. Start n8n (Docker), import `n8n/workflows/*.json`, and add your own credentials (Supabase, OpenAI, Telegram, Shelly/Govee).
3. Replace the placeholders `YOUR-PROJECT-REF`, `YOUR_SUPABASE_PUBLISHABLE_KEY` and `YOUR-N8N-HOST` in `app/index.html` and the workflows.
4. Deploy `app/` to any static host (I use Cloudflare Pages).

Or just open the **[live demo](https://energy.haus08.com/demo/)** – it runs entirely in the browser with a sample home and a scripted agent.

## Honest limitations

- One household, one user. Only devices behind smart plugs/lamps are monitored – not the whole meter; lamp values are estimated.
- On a fixed tariff, shifting to green hours saves CO₂, not money. Dynamic tariffs are the next step.
- Habit learning needs ~14 days of data; early suggestions are marked as low/medium confidence.

## Roadmap

Dynamic tariffs (shift to save money, not only CO₂) · habit-based autopilot with gradual trust · whole-home meter reading (IR sensor on the Ferraris meter) · device detection from the total load (NILM) · multi-household.

---

Built by **Sittan Charoensuwan** · AI implementation & product · Munich · [GitHub](https://github.com/SittanBon)
