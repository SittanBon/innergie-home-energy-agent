# switch_device – setup (Mon 7 Dec)

Done when: a plug switches from Telegram after you reply "yes".

How it works:

1. You ask: "Switch off the living room lamp".
2. The agent calls `switch_device`. Supabase checks the device and creates a *pending* request. Nothing is switched yet.
3. The agent asks: "Switch Living Room Lamp off? Reply yes to confirm."
4. You reply "yes" (or "ja", "ok") within 5 minutes.
5. The agent calls `switch_device` again. Supabase sees a pending request from an earlier message, plus your real "yes", and allows the switch. n8n calls the Shelly plug and the result is logged.

The "yes" is checked against your actual Telegram message, passed in by n8n, not against anything the AI writes. The agent cannot confirm a switch on its own.

---

## 1. Supabase

Run `sql/switch_device.sql` (SQL Editor → New query → Run).

The last result lists your devices. Only **Living Room Lamp** and **TV Desk** should have `controllable = true`.

Quick test in the SQL Editor (this does not switch anything; it only writes test rows):

```sql
select request_switch('Kitchen appliances', 'on', 'test', 'test', 'x', 't1');
-- expected: status "refused"
select request_switch('Living Room Lamp', 'off', 'test', 'test', 'switch it off', 't2');
-- expected: status "needs_confirmation"
delete from audit_log where triggered_by = 'test';
```

## 2. n8n: import the sub-workflow

1. Go to n8n → **Workflows → Create → ⋯ → Import from File** → `Workflow/Tool – Switch Device.json`.
2. Open both HTTP nodes named "(Supabase)" and check that the credential is **Supabase account**.
3. Click **Save**, then **Publish**. Sub-workflows must be published.

## 3. n8n: add the tool to the agent (Energy Agent Core)

1. In the Energy Agent node, click **+ Tool** → **Call n8n Workflow Tool**.
2. Name: `switch_device`
3. Description:

```
Switches a smart plug on or off. Use it whenever the user asks to switch, turn on or turn off a device.
The first call never switches: it returns status "needs_confirmation" and you must ask the user to reply yes.
When the user replies yes in their next message, call this tool again with the same device and action.
Other statuses: "done" (switched), "failed" (plug did not respond, nothing switched), "refused" (not allowed, with the reason and the list of switchable devices), "no_change" (already in that state).
```

4. Workflow: **From list** → **Tool – Switch Device**.
5. Workflow inputs. Click the field, switch it to **Expression**, and paste:

| Input | Value |
|---|---|
| device | `{{ $fromAI('device', 'Name of the device to switch, as the user or a tool named it, e.g. TV Desk', 'string') }}` |
| action | `{{ $fromAI('action', 'on or off', 'string') }}` |
| channel | `{{ $('When Executed by Another Workflow').first().json.channel }}` |
| session_id | `{{ $('When Executed by Another Workflow').first().json.session_id }}` |
| user_message | `{{ $('When Executed by Another Workflow').first().json.message }}` |
| turn_id | `{{ $execution.id }}` |

Only `device` and `action` come from the AI. The other four come from n8n, so the AI cannot fake a "yes".

## 4. System message: replace one line

Remove this line:

```
- You cannot switch devices yet. If asked, say this feature is coming.
```

Paste this in its place:

```
- To switch a device on or off, use the switch_device tool. Never say a device was switched unless the tool returned status "done".
- If switch_device returns "needs_confirmation": ask exactly one short question, "Switch <device> <on/off>? Reply yes to confirm." Do not call the tool again in the same answer.
- If the user's message is a confirmation (yes, ja, ok) after you asked, call switch_device again with the same device and action.
- If it returns "refused", explain the reason in plain words and name the devices that can be switched. If it returns "failed", say that nothing was switched.
- After "done": say what was switched, at what time, and how to undo it (from the tool's undo text).
- Never switch a device the user did not name. Never switch more than one device per confirmation.
```

## 5. Input guardrail: let "yes" through

In **Input guardrail → Topical Alignment → prompt**, add at the end:

```
Requests to switch the home's smart plugs on or off, and short confirmations such as yes, no, ja, nein or ok, are allowed.
```

Otherwise a plain "yes" can be blocked as off-topic.

Then **Save → Publish** for Energy Agent Core.

## 6. Test in Telegram

| You send | Expected |
|---|---|
| Switch off the living room lamp | Question: "Switch Living Room Lamp off? Reply yes to confirm." The lamp stays on. |
| yes | "Living Room Lamp switched off at 16:05. To undo, ask to switch it on." The lamp goes off. |
| Turn it back on | Asks again; after "ja" the lamp goes on |
| Switch off the kitchen | Refused, and the agent names the switchable devices |
| Switch off the living room lamp, then wait 6 minutes, then yes | Asks again (the request expired) |

Check the log:

```sql
select ts at time zone 'Europe/Berlin' as time, device_id, action, triggered_by, status, allowed, reason
from audit_log order by ts desc limit 10;
```

---

## Two bugs found in the current exports (fix while you are there)

1. **get_hourly_usage** has no method set, so it runs as GET and ignores the hours. It always returns the default of 6 hours. Fix: open the node and set **Method: POST**.
2. **Output guardrail "Known secret formats"**: the regex has line breaks between the patterns instead of `|`, so it never matches anything. Replace the regex with this single line:

```
(sk-[A-Za-z0-9_-]{20,}|eyJ[A-Za-z0-9_-]{20,}|sb_secret_[A-Za-z0-9_-]+|\d{8,10}:[A-Za-z0-9_-]{30,})
```
