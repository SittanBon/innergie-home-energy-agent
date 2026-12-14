# Switching v3 – daily limit, "ask first", dashboard toggles

What changes:

- **Daily limit per device** (default 20). It resets at midnight and can be changed in the dashboard under Setup → Devices.
- **"Ask first" per device.** If it's on, the chat needs a "yes" and the dashboard shows a confirm dialog. If it's off, the device switches at once. TV Desk starts with "ask first" on; Living Room Lamp starts with it off.
- **Dashboard toggles.** The dashboard → n8n webhook checks your Supabase login, then runs the same Tool – Switch Device as Telegram. One set of rules for every channel.

---

## 1. Supabase

Run `sql/switch_device_fix3.sql`:

```bash
pbcopy < ~/haus08-energy/sql/switch_device_fix3.sql
```

SQL Editor → New query → Cmd+V → Run. At the bottom you get a device list with the columns `ask_first` and `max_per_day`.

## 2. n8n: Tool – Switch Device (2 small edits)

1. Open the node **When called by the agent** → **Add field** → name `ui_confirmed`.
2. Open **Check request (Supabase)** → JSON body → replace everything with:

```
{{ JSON.stringify({ p_device: $json.device, p_action: $json.action, p_channel: $json.channel || 'unknown', p_session_id: $json.session_id ? String($json.session_id) : null, p_user_message: $json.user_message || '', p_turn_id: $json.turn_id ? String($json.turn_id) : null, p_ui_confirmed: $json.ui_confirmed === true || $json.ui_confirmed === 'true' }) }}
```

3. Click **Save**, then **Publish**.

## 3. n8n: import "Dashboard – Switch Device"

1. Go to **Create workflow → ⋯ → Import from File** → `Workflow/Dashboard – Switch Device.json`.
2. Open the node **Call 'Tool – Switch Device'** → Workflow: **From list → Tool – Switch Device**. Check that the 7 inputs are filled in.
3. Click **Save**, then **Publish**.

Its address is `https://YOUR-N8N-HOST/webhook/energy-switch`. It only accepts requests with a valid login from your dashboard. Anyone else gets "401 unauthorized".

## 4. n8n: Energy Agent Core

**4.1 The switch_device tool node**

- A new input, `ui_confirmed`, appears. Set it to the fixed value `false`. The AI must never be able to skip a confirmation.
- Replace the description with:

```
Switches a smart plug on or off. Use it whenever the user asks to switch, turn on or turn off a device.
Devices marked "ask first" return status "needs_confirmation" on the first call: ask the user to reply yes, and when they do, call this tool again with the same device and action. Other devices switch at once.
Statuses: "done", "failed", "refused" (with the reason and the switchable devices), "no_change" (already in that state).
```

**4.2 System message: replace the block `- Switching devices:` with**

```
- Switching devices:
  - To switch a device on or off, use the switch_device tool. Every switching request needs a new switch_device call, even if an earlier attempt in this chat was refused or failed. Never repeat an earlier tool result.
  - Never say a device was switched unless the tool returned status "done".
  - If the tool result has message_en and message_de, your whole reply is exactly one of them, word for word, with nothing before or after it. Use message_de if the reply language is German, otherwise message_en.
  - Some devices switch at once, others ask first (status "needs_confirmation"). After you asked: if the user's message is a confirmation (yes, ja, ok), call switch_device again with the same device and action.
  - If it returns "refused": explain the reason in one sentence and name the devices that can be switched.
  - Never switch a device the user did not name. Never switch more than one device per request.
```

Then **Save → Publish**.

## 5. Dashboard

`index.html` in your folder is updated, and your key is kept. Test it locally:

```bash
cd ~/haus08-energy
python3 -m http.server 5500 --bind 127.0.0.1
```

Open http://localhost:5500. The live list now shows a switch for Living Room Lamp and TV Desk. In Setup → Devices, you'll find Switchable / Ask first / Max/day / Essential per plug.

When it works, upload `index.html` to Cloudflare Pages again: project haus08-energy → Create deployment.

## 6. Tests

| Where | Action | Expected |
|---|---|---|
| Telegram | Switch off the living room lamp | Switches at once, no question ("ask first" is off) |
| Telegram | Switch off the TV desk → yes | Asks first, then switches |
| Dashboard | Living Room Lamp switch | Switches at once, green message |
| Dashboard | TV Desk switch | Confirm dialog first, then switches |
| Dashboard Setup | Set Max/day for the lamp to 1, switch it twice | The second switch is refused: "limit of 1 switches today" |
| Dashboard Setup | Essential on for TV Desk | Its switch disappears from the live list; the chat refuses it |

Afterwards, set Max/day back to 20.

Log of the day:

```sql
select ts at time zone 'Europe/Berlin' as time, device_id, action, triggered_by, status, reason
from audit_log order by ts desc limit 10;
```
