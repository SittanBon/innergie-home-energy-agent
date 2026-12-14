# Automations: on/off at set times + standby killer

- **On or off at a time,** per device and per day of the week. A switch-off can carry "only if in standby": the automation skips when the device uses more (your computer is running) and tells you.
- **Standby killer:** a plug switches off after N minutes below X W, optionally only within a time window (e.g. 22:00–08:00). Plugs only, because lamps only have estimated values.
- **Same checks as by hand:** only switchable devices, never essential, within the daily limit, every switch logged.
- **"Ask first" devices:** the dashboard asks once when you create the rule. Automatic switch-on shows a safety warning.
- **Telegram notice** for every automatic switch (can be turned off), plus **Pause all**.
- n8n checks every 5 minutes. A rule fires once per set time; if n8n was busy, it catches up within 15 minutes, never later.

## 1. Supabase

```bash
pbcopy < ~/haus08-energy/sql/automations.sql
```

SQL Editor → New query → Cmd+V → Run. The last line returns `{"paused": false, "notify": true, "rules": []}`.

## 2. n8n: import "Automation runner"

1. Go to **Create workflow → ⋯ → Import from File** → `Workflow/Automation runner.json`.
2. In **Switch via Tool – Switch Device**, set Workflow: **From list → Tool – Switch Device**, then check that its 7 inputs are filled. If picking the workflow cleared them, paste them back:
   - device: `{{ $json.device_id }}`
   - action: `{{ $json.action }}`
   - channel: `automation`
   - session_id: `{{ 'rule-' + $json.rule_id }}`
   - user_message: (empty)
   - turn_id: `{{ $execution.id + '-' + $json.rule_id }}`
   - ui_confirmed: `true`
   - **Mode:** Run once for each item
3. Check the credentials:
   - **Which rules are due?** and **Save result**: Supabase account.
   - **Telegram notice**: HomeEnergyAgent bot.
4. Click **Save**, then **Publish**. From now on it runs every 5 minutes.

## 3. Dashboard

`~/haus08-energy/site/index.html` is updated, and your key is kept. Reload localhost with Cmd+Shift+R → **Setup → Automations**. Then upload the `site` folder to the Worker.

## 4. Test (about 10 minutes)

| Setup | Expected |
|---|---|
| Sofa light: **Off at** (now + 3 min), every day | Within about 5 minutes after that time: the lamp goes off, a Telegram notice arrives, and the card shows "Last: … Switched off" |
| Living Room Lamp: standby killer, **below 5 W for 2 min** | Within about 5–7 minutes it goes off, with a notice. Delete the rule afterwards. |
| Office desk: **Off at** (now + 3 min), **only if below 15 W**, while the computer runs | "⏭️ Office desk stays on: in use (… W)" |
| **Pause all** on | Nothing happens; turn it off again |

## For the demo on Friday
Create a standby killer on the Living Room Lamp shortly before your slot (below 5 W, 2 minutes). It switches off live during the presentation, and the Telegram notice pops up. Delete it afterwards.
