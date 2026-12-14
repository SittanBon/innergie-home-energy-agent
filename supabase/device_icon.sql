-- INNERGIE: icon per device (chosen in Setup -> Devices). Run in Supabase: SQL Editor -> New query -> Run.
-- Safe to run more than once. The dashboard also works before this runs (it then guesses the icon from the name).
alter table devices add column if not exists icon text;
alter table devices drop constraint if exists devices_icon_check;
alter table devices add constraint devices_icon_check check (icon is null or icon ~ '^[a-z0-9-]{1,40}$');
grant update (icon) on devices to authenticated;

-- Start values for your devices (change them later in Setup)
update devices set icon = v.icon from (values
  ('tv_desk', 'tv-desk'), ('office_desk', 'office-desk'), ('heater', 'heater'), ('kitchen', 'kitchen-appliances'),
  ('living_room', 'living-room-lamp'), ('wiz_office', 'office-lamp-wiz'), ('govee_bed', 'bedroom-lamp-govee'),
  ('govee_living', 'door-light'), ('sofa_lamp', 'sofa-lamp')) as v(id, icon)
where devices.id = v.id and devices.icon is null;

select id, name, icon from devices where removed_at is null order by name;
