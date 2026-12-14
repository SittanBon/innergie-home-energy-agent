# Switching WiZ and Govee bulbs

Same rules as the plugs: Switchable, Ask first, Max/day, Essential, and a log entry for every switch.

- **WiZ** (Office lamp): a local UDP message, `setPilot`, the same connection as the WiZ collector.
- **Govee** (Bedroom, Living room): Govee cloud API `device/control`, with the existing **Govee-API-Key** credential.
- A bulb can only be switched while its **wall switch is on**. The WiZ lamp also needs the **Office desk plug** to be on.

## 1. Supabase

```bash
pbcopy < ~/haus08-energy/sql/switch_device_fix4.sql
```

SQL Editor → New query → Cmd+V → Run.

Then allow the bulbs to be switched (or do it later in the dashboard, Setup → Devices → Switchable):

```sql
update devices set controllable = true, confirm_switch = false
where source in ('wiz', 'govee')
returning id, name, controllable, confirm_switch as ask_first;
```

## 2. n8n: replace the content of Tool – Switch Device

This keeps the same workflow, so the agent and the dashboard keep pointing to it.

1. In the terminal:

```bash
pbcopy < ~/haus08-energy/Workflow/"Tool – Switch Device.json"
```

2. Open **Tool – Switch Device** in n8n. Click the empty canvas, press **Cmd+A** to select all nodes, then **Delete**.
3. Click the empty canvas again and press **Cmd+V**. 9 nodes appear: the new **Which device type?** splits into Shelly / WiZ / Govee.
4. Check the credentials:
   - **Check request** and **Log result**: Supabase account.
   - **Govee control (cloud)**: Govee-API-Key.
5. Click **Save**, then **Publish**.

## 3. Energy Agent Core: tool description

In the **switch_device** tool node, change the first sentence of the description to:

```
Switches a smart plug or a smart lamp (WiZ, Govee) on or off. Use it whenever the user asks to switch, turn on or turn off a device or a light.
```

The rest stays the same. Then **Save → Publish**.

## 4. Dashboard

`~/haus08-energy/site/index.html` is updated, and your key is kept. Test it locally:

```bash
cd ~/haus08-energy/site
python3 -m http.server 5500 --bind 127.0.0.1
```

Then upload the `site` folder to the Worker: **New deployment**.

## 5. Tests

| Where | Action | Expected |
|---|---|---|
| Telegram | Switch off the bedroom lamp | Govee lamp off, answer with the time |
| Telegram | Turn on the office lamp | WiZ lamp on (only if the Office desk plug is on) |
| Dashboard | Toggle "Living room lamp (Govee)" | Switches, green message |
| Dashboard | Wall switch of a bulb off, then toggle | Red message "did not respond", nothing logged as done |
