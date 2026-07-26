-- Adds a record of who closed out all reps on an event, when, how many,
-- and a frozen snapshot of sales totals at that moment — powers the
-- "Closed Out" status badge and its detail modal on the Admin Events page.
-- Safe/additive, no RLS changes needed: ct_events already has open access
-- for anon/authenticated, unchanged by this file.

alter table ct_events add column if not exists reps_closed_out_at timestamptz;
alter table ct_events add column if not exists reps_closed_out_by text;
alter table ct_events add column if not exists reps_closed_out_count int;
alter table ct_events add column if not exists reps_closed_out_snapshot jsonb;
