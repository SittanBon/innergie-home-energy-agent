# Add and remove devices from the dashboard

- **Add:** Setup → Devices → "+ Add device" → type, address (or your Govee list), name, nicknames, watts for bulbs, "plugged into" → **Test connection** → **Save device**.
  - n8n tests the device in your home network and saves it only after a successful test, so a typo can't create a dead device.
  - Only home-network addresses are accepted (192.168.x.x, 10.x.x.x, 172.16–31.x.x).
  - New devices start as **not switchable**. Your collectors pick them up within a minute, with no n8n change.
- **Remove:** "Remove" in a row → keep history (recommended) or delete its readings. Its plug link and automation rules are released, and the switching log stays.

## 1. Supabase

```bash
pbcopy < ~/haus08-energy/sql/add_device.sql
```

SQL Editor → New query → Cmd+V → Run.

## 2. n8n: import "Dashboard – Device Tools"

1. Go to **Create workflow → ⋯ → Import from File** → `Workflow/Dashboard – Device Tools.json`.
2. Check the credentials:
   - **Govee: my lamps** and **Read Govee**: Govee-API-Key.
   - **Save device (Supabase)**: Supabase account.
3. Click **Save**, then **Publish**.

Its address is `https://YOUR-N8N-HOST/webhook/energy-devices`. It needs your dashboard login; anyone else gets 401.

## 3. Dashboard

`~/haus08-energy/site/index.html` is updated, and your key is kept. Reload localhost with Cmd+Shift+R, test, then upload the `site` folder to the Worker (**New deployment**).

## 4. Tests (with a device you already have, then remove it again)

| Action | Expected |
|---|---|
| Add → Shelly → 8.8.8.8 → Test | "Use the device's address in your home network" |
| Add → Shelly → 192.168.1.199 (nothing there) → Test | "No answer from a Shelly plug at 192.168.1.199" |
| Add → Govee → Load my Govee lamps | "All your Govee lamps are already added" (both are) |
| Add → Shelly → 192.168.1.151 (TV Desk) → Test | Connected, then Save → "already added as TV Desk" |
