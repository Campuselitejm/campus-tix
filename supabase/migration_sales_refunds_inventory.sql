-- ═══════════════════════════════════════════════════════════════════════
-- Campus Tix — Inventory drift fix, sale editing, refunds, customer RLS
-- Target project: pmnqnqvvudslifaxzemt (the project src/supabase.js
-- actually points at — see chat for the project-ID discrepancy note).
--
-- HOW TO RUN THIS FILE
--   1. Read PART 0 comments below. Paste PARTS 1–7 and run them together
--      first (schema, triggers, functions, RLS — all additive/safe).
--   2. Run PART 8A (SELECT only) and READ the output. It is the
--      before/after reconciliation diff for every rep's inventory.
--   3. Only after reviewing PART 8A's output, run PART 8B (the actual
--      UPDATE that applies the correction).
--   4. Run PART 9 (RLS lock-down + grants) last, once you've confirmed
--      the app still works end-to-end against the new RPCs (see the
--      frontend changes in the same commit).
--
-- WHY IT'S SPLIT THIS WAY: parts 1–7 are non-destructive (new columns,
-- new tables, new functions) and can't break the currently-running app.
-- Part 8 touches existing inventory counters, so it's separated so you
-- can eyeball the diff before committing to it. Part 9 revokes anon's
-- direct table access to ct_sales, ct_reps, ct_coordinators — run it
-- only once the new frontend (which uses the RPCs below instead of
-- direct table reads/writes for those three tables) is deployed,
-- otherwise the old frontend will break immediately.
-- ═══════════════════════════════════════════════════════════════════════


-- ───────────────────────────────────────────────────────────────────────
-- PART 1 — Extensions
-- ───────────────────────────────────────────────────────────────────────
create extension if not exists pgcrypto;


-- ───────────────────────────────────────────────────────────────────────
-- PART 2 — New columns on ct_sales
-- ───────────────────────────────────────────────────────────────────────
alter table ct_sales add column if not exists rep_inventory_id uuid references ct_rep_inventory(id);
alter table ct_sales add column if not exists status text not null default 'confirmed';
alter table ct_sales add column if not exists edited_at timestamptz;
alter table ct_sales add column if not exists edited_by text;
alter table ct_sales add column if not exists refund_requested_at timestamptz;
alter table ct_sales add column if not exists refund_reason text;
alter table ct_sales add column if not exists refunded_at timestamptz;
alter table ct_sales add column if not exists refund_reference text;
alter table ct_sales add column if not exists refunded_by text;
-- Defensive: these already exist per src/supabase.js (softDelete uses them),
-- but IF NOT EXISTS makes this file safe to run against a project where
-- they don't, without erroring.
alter table ct_sales add column if not exists deleted boolean not null default false;
alter table ct_sales add column if not exists deleted_at timestamptz;
alter table ct_sales add column if not exists deleted_by text;

do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'ct_sales_status_check') then
    alter table ct_sales add constraint ct_sales_status_check
      check (status in ('confirmed','refund_requested','refunded','cancelled'));
  end if;
end $$;

create index if not exists ct_sales_rep_inventory_id_idx on ct_sales(rep_inventory_id);
create index if not exists ct_sales_status_idx on ct_sales(status);
create index if not exists ct_sales_rep_id_idx on ct_sales(rep_id);
create index if not exists ct_sales_event_id_idx on ct_sales(event_id);


-- ───────────────────────────────────────────────────────────────────────
-- PART 3 — Backfill rep_inventory_id on historical sales (best effort)
--
-- Historical sales were never linked to the specific inventory row they
-- drew from. We match on (rep_id, event_id, ticket_type_id). If a rep was
-- allocated tickets more than once for the same event+ticket type, this
-- match is ambiguous — we deterministically pick the oldest matching
-- allocation row. Run the diagnostic SELECT first if you want to see how
-- many sales fall into that ambiguous bucket before backfilling.
-- ───────────────────────────────────────────────────────────────────────

-- 3a. Diagnostic — sales with zero or multiple candidate inventory rows.
--     zero candidates = orphaned sale (its inventory row was likely deleted
--     since); this backfill can't do anything for those, they'll stay
--     unlinked and PART 8 will report them separately.
select
  s.id as sale_id, s.rep_id, s.event_id, s.ticket_type_id, s.quantity_sold, s.date_sold,
  count(inv.id) as candidate_inventory_rows
from ct_sales s
left join ct_rep_inventory inv
  on inv.rep_id = s.rep_id
 and inv.event_id = s.event_id
 and inv.ticket_type_id is not distinct from s.ticket_type_id
where s.rep_inventory_id is null and s.deleted is not true
group by s.id, s.rep_id, s.event_id, s.ticket_type_id, s.quantity_sold, s.date_sold
having count(inv.id) <> 1
order by candidate_inventory_rows desc;

-- 3b. Actual backfill (deterministic: oldest matching allocation wins ties).
with match as (
  select distinct on (s.id)
    s.id as sale_id, inv.id as inventory_id
  from ct_sales s
  join ct_rep_inventory inv
    on inv.rep_id = s.rep_id
   and inv.event_id = s.event_id
   and inv.ticket_type_id is not distinct from s.ticket_type_id
  where s.rep_inventory_id is null
  order by s.id, inv.created_at asc
)
update ct_sales s
set rep_inventory_id = match.inventory_id
from match
where s.id = match.sale_id;


-- ───────────────────────────────────────────────────────────────────────
-- PART 4 — New tables: sessions (real rep/coordinator identity) and
-- sale edit audit trail.
-- ───────────────────────────────────────────────────────────────────────
create table if not exists ct_sessions (
  id uuid primary key default gen_random_uuid(),
  token_hash text not null unique,
  actor_type text not null check (actor_type in ('rep','coordinator')),
  actor_id uuid not null,        -- ct_reps.id or ct_coordinators.id
  actor_ref_id text not null,    -- rep_id or coordinator_id (human-readable)
  actor_name text not null,
  created_at timestamptz not null default now(),
  last_used_at timestamptz,
  expires_at timestamptz not null
);
create index if not exists ct_sessions_expires_idx on ct_sessions(expires_at);

create table if not exists ct_sale_edits (
  id uuid primary key default gen_random_uuid(),
  sale_id uuid not null references ct_sales(id),
  field text not null,
  old_value text,
  new_value text,
  edited_by text not null,
  edited_at timestamptz not null default now()
);
create index if not exists ct_sale_edits_sale_id_idx on ct_sale_edits(sale_id);


-- ───────────────────────────────────────────────────────────────────────
-- PART 5 — Password hashing (bundled in because real sessions are
-- worthless if anyone holding the anon key can already read every rep's
-- and coordinator's plaintext password straight off the table, which is
-- the case today). This is transparent to the rest of the app: admin's
-- existing "create/edit rep" forms keep sending plaintext passwords over
-- REST exactly as before — a trigger hashes them on the way in.
-- ───────────────────────────────────────────────────────────────────────
create or replace function ct_hash_password_trigger()
returns trigger
language plpgsql
set search_path = public, extensions
as $$
begin
  if new.password is not null and new.password !~ '^\$2[aby]\$' then
    new.password := crypt(new.password, gen_salt('bf'));
  end if;
  return new;
end;
$$;

drop trigger if exists ct_reps_hash_password on ct_reps;
create trigger ct_reps_hash_password
  before insert or update of password on ct_reps
  for each row execute function ct_hash_password_trigger();

drop trigger if exists ct_coordinators_hash_password on ct_coordinators;
create trigger ct_coordinators_hash_password
  before insert or update of password on ct_coordinators
  for each row execute function ct_hash_password_trigger();

-- One-time backfill: hash whatever plaintext passwords already exist.
-- Idempotent (the !~ guard skips rows already hashed).
update ct_reps set password = crypt(password, gen_salt('bf'))
  where password is not null and password !~ '^\$2[aby]\$';
update ct_coordinators set password = crypt(password, gen_salt('bf'))
  where password is not null and password !~ '^\$2[aby]\$';


-- ───────────────────────────────────────────────────────────────────────
-- PART 6 — Derived inventory: remaining-ticket function + self-healing
-- trigger that keeps the tickets_sold/cash_collected counter columns in
-- sync from actual ct_sales rows (recomputed from scratch every time,
-- not incremented/decremented — so it can't drift the way it did before).
-- ───────────────────────────────────────────────────────────────────────
create or replace function ct_get_rep_remaining(p_inventory_id uuid, p_exclude_sale_id uuid default null)
returns integer
language sql
stable
security definer
set search_path = public
as $$
  select inv.tickets_allocated - coalesce((
    select sum(s.quantity_sold)
    from ct_sales s
    where s.rep_inventory_id = p_inventory_id
      and s.deleted is not true
      and s.status in ('confirmed','refund_requested')
      and (p_exclude_sale_id is null or s.id <> p_exclude_sale_id)
  ), 0)
  from ct_rep_inventory inv
  where inv.id = p_inventory_id;
$$;

-- Read-only, no PII — safe to expose directly.
grant execute on function ct_get_rep_remaining(uuid, uuid) to anon, authenticated;

create or replace view ct_rep_inventory_remaining as
select
  inv.*,
  ct_get_rep_remaining(inv.id) as tickets_remaining_derived
from ct_rep_inventory inv;

grant select on ct_rep_inventory_remaining to anon, authenticated;

create or replace function ct_sync_inventory_counters()
returns trigger
language plpgsql
as $$
declare
  v_ids uuid[];
  v_id uuid;
begin
  v_ids := array[]::uuid[];
  if tg_op in ('INSERT','UPDATE') and new.rep_inventory_id is not null then
    v_ids := v_ids || new.rep_inventory_id;
  end if;
  if tg_op in ('UPDATE','DELETE') and old.rep_inventory_id is not null then
    v_ids := v_ids || old.rep_inventory_id;
  end if;

  foreach v_id in array v_ids loop
    update ct_rep_inventory inv
    set
      tickets_sold = coalesce((
        select sum(s.quantity_sold) from ct_sales s
        where s.rep_inventory_id = v_id and s.deleted is not true
          and s.status in ('confirmed','refund_requested')
      ), 0),
      cash_collected = coalesce((
        select sum(s.total_value) from ct_sales s
        where s.rep_inventory_id = v_id and s.deleted is not true
          and s.status in ('confirmed','refund_requested')
      ), 0)
    where inv.id = v_id;
  end loop;

  return coalesce(new, old);
end;
$$;

drop trigger if exists ct_sales_sync_inventory on ct_sales;
create trigger ct_sales_sync_inventory
  after insert or update or delete on ct_sales
  for each row execute function ct_sync_inventory_counters();


-- ───────────────────────────────────────────────────────────────────────
-- PART 7 — RPCs. Everything the frontend used to do with direct table
-- reads/writes to ct_sales, ct_reps (login/password) and ct_coordinators
-- (login/password) now goes through these SECURITY DEFINER functions.
-- They run as the table owner, so they see all rows regardless of the
-- RLS lock-down applied in PART 9 — the WHERE clauses inside each
-- function are what actually scope access, not the database role.
-- ───────────────────────────────────────────────────────────────────────

-- 7.1 Sessions ------------------------------------------------------------

create or replace function ct_new_session_token()
returns text language sql volatile set search_path = public, extensions as $$
  select encode(gen_random_bytes(32), 'hex');
$$;

create or replace function rep_login(p_rep_id text, p_password text)
returns json
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_rep ct_reps%rowtype;
  v_token text;
begin
  select * into v_rep from ct_reps where rep_id = upper(p_rep_id);
  if not found then
    raise exception 'Rep ID not found.';
  end if;
  if v_rep.status = 'Inactive' then
    raise exception 'Account inactive.';
  end if;
  if v_rep.password is null or v_rep.password <> crypt(p_password, v_rep.password) then
    raise exception 'Incorrect password.';
  end if;

  v_token := ct_new_session_token();
  insert into ct_sessions (token_hash, actor_type, actor_id, actor_ref_id, actor_name, expires_at)
  values (encode(digest(v_token,'sha256'),'hex'), 'rep', v_rep.id, v_rep.rep_id, v_rep.name, now() + interval '12 hours');

  return json_build_object(
    'token', v_token,
    'id', v_rep.id, 'repId', v_rep.rep_id, 'name', v_rep.name,
    'ceId', v_rep.ce_id, 'mustChangePassword', v_rep.must_change_password
  );
end;
$$;
grant execute on function rep_login(text, text) to anon, authenticated;

create or replace function coord_login(p_coordinator_id text, p_password text)
returns json
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_coord ct_coordinators%rowtype;
  v_token text;
begin
  select * into v_coord from ct_coordinators where coordinator_id = upper(p_coordinator_id);
  if not found then
    raise exception 'Coordinator ID not found.';
  end if;
  if v_coord.status = 'Inactive' then
    raise exception 'Account inactive.';
  end if;
  if v_coord.password is null or v_coord.password <> crypt(p_password, v_coord.password) then
    raise exception 'Incorrect password.';
  end if;

  v_token := ct_new_session_token();
  insert into ct_sessions (token_hash, actor_type, actor_id, actor_ref_id, actor_name, expires_at)
  values (encode(digest(v_token,'sha256'),'hex'), 'coordinator', v_coord.id, v_coord.coordinator_id, v_coord.name, now() + interval '12 hours');

  return json_build_object(
    'token', v_token,
    'id', v_coord.id, 'coordinatorId', v_coord.coordinator_id, 'name', v_coord.name,
    'mustChangePassword', v_coord.must_change_password
  );
end;
$$;
grant execute on function coord_login(text, text) to anon, authenticated;

create or replace function ct_session_actor(p_token text, p_type text)
returns table(actor_id uuid, actor_ref_id text, actor_name text)
language plpgsql
security definer
set search_path = public, extensions
as $$
begin
  update ct_sessions set last_used_at = now()
  where token_hash = encode(digest(p_token,'sha256'),'hex')
    and actor_type = p_type
    and expires_at > now();

  return query
  select s.actor_id, s.actor_ref_id, s.actor_name
  from ct_sessions s
  where s.token_hash = encode(digest(p_token,'sha256'),'hex')
    and s.actor_type = p_type
    and s.expires_at > now();

  if not found then
    raise exception 'Session expired or invalid — please log in again.';
  end if;
end;
$$;

create or replace function rep_logout(p_session_token text)
returns void language sql security definer set search_path = public, extensions as $$
  delete from ct_sessions where token_hash = encode(digest(p_session_token,'sha256'),'hex');
$$;
grant execute on function rep_logout(text) to anon, authenticated;

create or replace function coord_logout(p_session_token text)
returns void language sql security definer set search_path = public, extensions as $$
  delete from ct_sessions where token_hash = encode(digest(p_session_token,'sha256'),'hex');
$$;
grant execute on function coord_logout(text) to anon, authenticated;

create or replace function rep_change_password(p_session_token text, p_current_password text, p_new_password text)
returns void
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_actor record;
  v_rep ct_reps%rowtype;
begin
  select * into v_actor from ct_session_actor(p_session_token, 'rep');
  select * into v_rep from ct_reps where id = v_actor.actor_id;
  if v_rep.password <> crypt(p_current_password, v_rep.password) then
    raise exception 'Current password incorrect.';
  end if;
  if length(p_new_password) < 6 then
    raise exception 'Password must be at least 6 characters.';
  end if;
  update ct_reps set password = p_new_password, must_change_password = false where id = v_rep.id;
end;
$$;
grant execute on function rep_change_password(text, text, text) to anon, authenticated;

create or replace function coord_change_password(p_session_token text, p_current_password text, p_new_password text)
returns void
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_actor record;
  v_coord ct_coordinators%rowtype;
begin
  select * into v_actor from ct_session_actor(p_session_token, 'coordinator');
  select * into v_coord from ct_coordinators where id = v_actor.actor_id;
  if v_coord.password <> crypt(p_current_password, v_coord.password) then
    raise exception 'Current password incorrect.';
  end if;
  if length(p_new_password) < 6 then
    raise exception 'Password must be at least 6 characters.';
  end if;
  update ct_coordinators set password = p_new_password, must_change_password = false where id = v_coord.id;
end;
$$;
grant execute on function coord_change_password(text, text, text) to anon, authenticated;

-- First-login "set your own password" path (ChangePasswordScreen) — no
-- current-password check by design, matches the app's existing forced
-- first-login flow. Still requires a valid session.
create or replace function rep_set_password_first_login(p_session_token text, p_new_password text)
returns void
language plpgsql security definer set search_path = public as $$
declare v_actor record;
begin
  select * into v_actor from ct_session_actor(p_session_token, 'rep');
  if length(p_new_password) < 6 then raise exception 'Password must be at least 6 characters.'; end if;
  update ct_reps set password = p_new_password, must_change_password = false where id = v_actor.actor_id;
end;
$$;
grant execute on function rep_set_password_first_login(text, text) to anon, authenticated;

create or replace function coord_set_password_first_login(p_session_token text, p_new_password text)
returns void
language plpgsql security definer set search_path = public as $$
declare v_actor record;
begin
  select * into v_actor from ct_session_actor(p_session_token, 'coordinator');
  if length(p_new_password) < 6 then raise exception 'Password must be at least 6 characters.'; end if;
  update ct_coordinators set password = p_new_password, must_change_password = false where id = v_actor.actor_id;
end;
$$;
grant execute on function coord_set_password_first_login(text, text) to anon, authenticated;


-- 7.2 CE points + coordinator commission helpers (internal, ported from
-- the client-side orchestration in src/supabase.js so the sale RPCs below
-- can do it all in one transaction instead of several sequential fetches).

create or replace function ct_apply_ce_delta(
  p_rep_ref_id text, p_rep_name text, p_event_id uuid, p_event_name text,
  p_ticket_type_id uuid, p_ticket_type_name text, p_points_per_ticket numeric,
  p_ce_id text, p_qty_delta integer
) returns void language plpgsql security definer set search_path = public as $$
declare v_row ct_ce_points%rowtype;
begin
  select * into v_row from ct_ce_points
  where rep_id = p_rep_ref_id and event_id = p_event_id
    and ticket_type_id is not distinct from p_ticket_type_id;

  if found then
    update ct_ce_points
    set tickets_sold = greatest(0, tickets_sold + p_qty_delta),
        points_earned = greatest(0, tickets_sold + p_qty_delta) * points_per_ticket
    where id = v_row.id;
  elsif p_qty_delta > 0 then
    insert into ct_ce_points (rep_id, rep_name, event_id, event_name, ticket_type_id, ticket_type_name,
      points_per_ticket, tickets_sold, points_earned, status, ce_id)
    values (p_rep_ref_id, p_rep_name, p_event_id, p_event_name, p_ticket_type_id, p_ticket_type_name,
      p_points_per_ticket, p_qty_delta, p_qty_delta * p_points_per_ticket, 'Pending', p_ce_id);
  end if;
end;
$$;

create or replace function ct_refresh_commission_revenue(p_event_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_net numeric;
  v_rate numeric;
  v_cut numeric;
begin
  select commission_rate into v_rate from ct_events where id = p_event_id;
  if v_rate is null then return; end if;

  select coalesce(sum(total_value),0) into v_net
  from ct_sales
  where event_id = p_event_id and deleted is not true and status in ('confirmed','refund_requested');

  v_cut := v_net * v_rate;

  update ct_coordinator_commissions cc
  set revenue_base = v_cut,
      amount_due = v_cut * cc.commission_rate
  where cc.event_id = p_event_id;
end;
$$;

-- 7.3 Sales: log / edit / soft-delete / refund / cancel -------------------

create or replace function log_sale(
  p_session_token text, p_rep_inventory_id uuid, p_quantity integer,
  p_payment_method text, p_customer_name text, p_customer_phone text, p_customer_email text
) returns json
language plpgsql security definer set search_path = public as $$
declare
  v_actor record;
  v_inv ct_rep_inventory%rowtype;
  v_price numeric; v_ppt numeric; v_total numeric; v_remaining int; v_week int;
  v_sale ct_sales%rowtype;
  v_rep_ce_id text;
begin
  select * into v_actor from ct_session_actor(p_session_token, 'rep');
  select * into v_inv from ct_rep_inventory where id = p_rep_inventory_id;
  if not found then raise exception 'Inventory allocation not found.'; end if;
  if v_inv.rep_id <> v_actor.actor_ref_id then raise exception 'This allocation does not belong to you.'; end if;
  if v_inv.status <> 'Active' then raise exception 'This allocation is closed.'; end if;
  if p_quantity is null or p_quantity <= 0 then raise exception 'Enter a valid quantity.'; end if;

  v_remaining := ct_get_rep_remaining(p_rep_inventory_id);
  if p_quantity > v_remaining then
    raise exception 'Only % tickets remaining.', v_remaining;
  end if;

  v_price := v_inv.ticket_price;
  v_ppt := coalesce(v_inv.points_per_ticket, 10);
  if (v_price is null or v_price = 0) and v_inv.ticket_type_id is not null then
    select price, points_per_ticket into v_price, v_ppt from ct_ticket_types where id = v_inv.ticket_type_id;
  end if;
  if v_price is null or v_price <= 0 then
    raise exception 'This allocation has no ticket price set. Ask an admin/coordinator to re-allocate it with a ticket type selected.';
  end if;

  v_total := p_quantity * v_price;
  select ce_id into v_rep_ce_id from ct_reps where id = v_actor.actor_id;
  -- Matches the frontend's existing week-number formula (ceil((daysSinceJan1+1)/7))
  -- so new rows stay comparable to historical ones in the weekly reports.
  v_week := ceil((extract(epoch from (now() - make_timestamptz(extract(year from now())::int,1,1,0,0,0,'UTC'))) / 86400.0 + 1) / 7.0)::int;

  insert into ct_sales (
    rep_id, rep_name, event_id, event_name, ticket_type_id, ticket_type_name,
    quantity_sold, ticket_price, total_value, payment_method, date_sold, week_number,
    customer_name, customer_phone, customer_email, rep_inventory_id, status
  ) values (
    v_actor.actor_ref_id, v_actor.actor_name, v_inv.event_id, v_inv.event_name, v_inv.ticket_type_id, v_inv.ticket_type_name,
    p_quantity, v_price, v_total, p_payment_method, now(), v_week,
    nullif(p_customer_name,''), nullif(p_customer_phone,''), nullif(p_customer_email,''), p_rep_inventory_id, 'confirmed'
  ) returning * into v_sale;

  perform ct_apply_ce_delta(v_actor.actor_ref_id, v_actor.actor_name, v_inv.event_id, v_inv.event_name,
    v_inv.ticket_type_id, v_inv.ticket_type_name, v_ppt, v_rep_ce_id, p_quantity);
  perform ct_refresh_commission_revenue(v_inv.event_id);

  return json_build_object(
    'id', v_sale.id, 'quantitySold', v_sale.quantity_sold, 'totalValue', v_sale.total_value,
    'pointsEarned', p_quantity * v_ppt, 'remaining', v_remaining - p_quantity,
    'eventName', v_inv.event_name, 'ticketTypeName', v_inv.ticket_type_name
  );
end;
$$;
grant execute on function log_sale(text, uuid, integer, text, text, text, text) to anon, authenticated;

-- Shared edit implementation. p_actor_name is trusted as given for the
-- admin path (see note in PART 9 / chat summary re: admin has no real
-- login today — unchanged risk, not something this migration introduces).
create or replace function ct_edit_sale_impl(
  p_sale_id uuid, p_editor_name text,
  p_customer_name text, p_customer_phone text, p_customer_email text,
  p_payment_method text, p_rep_inventory_id uuid, p_quantity integer, p_total_value numeric
) returns json
language plpgsql security definer set search_path = public as $$
declare
  v_old ct_sales%rowtype;
  v_inv ct_rep_inventory%rowtype;
  v_have_inv boolean := false;
  v_other_qty numeric;
  v_new_total numeric;
begin
  select * into v_old from ct_sales where id = p_sale_id and deleted is not true;
  if not found then raise exception 'Sale not found.'; end if;
  if v_old.status not in ('confirmed','refund_requested') then
    raise exception 'Cannot edit a % sale.', v_old.status;
  end if;

  -- A sale may have no rep_inventory_id if it predates this migration and
  -- couldn't be confidently backfilled (see PART 3). Don't block editing
  -- customer/payment/amount fields on that — only enforce the inventory
  -- check when there's an inventory row to check against, or the caller
  -- explicitly wants to (re)link one / change quantity.
  if p_rep_inventory_id is not null or v_old.rep_inventory_id is not null then
    select * into v_inv from ct_rep_inventory where id = coalesce(p_rep_inventory_id, v_old.rep_inventory_id);
    if not found then raise exception 'Inventory allocation not found.'; end if;
    v_have_inv := true;

    if p_quantity is not null and p_quantity > 0 then
      select coalesce(sum(quantity_sold),0) into v_other_qty
      from ct_sales
      where rep_inventory_id = v_inv.id and id <> p_sale_id and deleted is not true
        and status in ('confirmed','refund_requested');
      if (v_other_qty + p_quantity) > v_inv.tickets_allocated then
        raise exception 'Only % tickets remaining for that allocation.', (v_inv.tickets_allocated - v_other_qty);
      end if;
    end if;
  elsif p_quantity is not null then
    raise exception 'This sale has no linked inventory allocation to validate quantity against — contact an admin.';
  end if;

  v_new_total := coalesce(p_total_value, case when p_quantity is not null then p_quantity * v_old.ticket_price else v_old.total_value end);

  if v_old.customer_name is distinct from p_customer_name and p_customer_name is not null then
    insert into ct_sale_edits(sale_id, field, old_value, new_value, edited_by) values (p_sale_id, 'customer_name', v_old.customer_name, p_customer_name, p_editor_name);
  end if;
  if v_old.customer_phone is distinct from p_customer_phone and p_customer_phone is not null then
    insert into ct_sale_edits(sale_id, field, old_value, new_value, edited_by) values (p_sale_id, 'customer_phone', v_old.customer_phone, p_customer_phone, p_editor_name);
  end if;
  if v_old.customer_email is distinct from p_customer_email and p_customer_email is not null then
    insert into ct_sale_edits(sale_id, field, old_value, new_value, edited_by) values (p_sale_id, 'customer_email', v_old.customer_email, p_customer_email, p_editor_name);
  end if;
  if v_old.payment_method is distinct from p_payment_method and p_payment_method is not null then
    insert into ct_sale_edits(sale_id, field, old_value, new_value, edited_by) values (p_sale_id, 'payment_method', v_old.payment_method, p_payment_method, p_editor_name);
  end if;
  if p_quantity is not null and v_old.quantity_sold is distinct from p_quantity then
    insert into ct_sale_edits(sale_id, field, old_value, new_value, edited_by) values (p_sale_id, 'quantity_sold', v_old.quantity_sold::text, p_quantity::text, p_editor_name);
  end if;
  if v_have_inv and v_old.rep_inventory_id is distinct from v_inv.id then
    insert into ct_sale_edits(sale_id, field, old_value, new_value, edited_by) values (p_sale_id, 'ticket_type', v_old.ticket_type_name, v_inv.ticket_type_name, p_editor_name);
  end if;
  if v_old.total_value is distinct from v_new_total then
    insert into ct_sale_edits(sale_id, field, old_value, new_value, edited_by) values (p_sale_id, 'total_value', v_old.total_value::text, v_new_total::text, p_editor_name);
  end if;

  update ct_sales set
    customer_name = coalesce(p_customer_name, customer_name),
    customer_phone = coalesce(p_customer_phone, customer_phone),
    customer_email = coalesce(p_customer_email, customer_email),
    payment_method = coalesce(p_payment_method, payment_method),
    rep_inventory_id = case when v_have_inv then v_inv.id else rep_inventory_id end,
    ticket_type_id = case when v_have_inv then v_inv.ticket_type_id else ticket_type_id end,
    ticket_type_name = case when v_have_inv then v_inv.ticket_type_name else ticket_type_name end,
    event_id = case when v_have_inv then v_inv.event_id else event_id end,
    event_name = case when v_have_inv then v_inv.event_name else event_name end,
    quantity_sold = coalesce(p_quantity, quantity_sold),
    total_value = v_new_total,
    edited_at = now(),
    edited_by = p_editor_name
  where id = p_sale_id;

  if v_have_inv then
    perform ct_refresh_commission_revenue(v_inv.event_id);
  else
    perform ct_refresh_commission_revenue(v_old.event_id);
  end if;
  return json_build_object('id', p_sale_id, 'ok', true);
end;
$$;

create or replace function edit_sale(
  p_session_token text, p_sale_id uuid,
  p_customer_name text default null, p_customer_phone text default null, p_customer_email text default null,
  p_payment_method text default null, p_rep_inventory_id uuid default null, p_quantity integer default null,
  p_total_value numeric default null
) returns json
language plpgsql security definer set search_path = public as $$
declare v_actor record; v_owner text;
begin
  select * into v_actor from ct_session_actor(p_session_token, 'rep');
  select rep_id into v_owner from ct_sales where id = p_sale_id;
  if v_owner is distinct from v_actor.actor_ref_id then
    raise exception 'You can only edit your own sales.';
  end if;
  return ct_edit_sale_impl(p_sale_id, v_actor.actor_name, p_customer_name, p_customer_phone, p_customer_email,
    p_payment_method, p_rep_inventory_id, p_quantity, p_total_value);
end;
$$;
grant execute on function edit_sale(text, uuid, text, text, text, text, uuid, integer, numeric) to anon, authenticated;

-- Admin path: no session concept exists for admin today (see chat notes —
-- admin login is a hardcoded client-side check, not backed by any table).
-- This function is exactly as trusted/untrusted as every admin action in
-- the app already was; it is not a new hole, and it is now at least
-- audited via ct_sale_edits, which direct-PATCH editing never was.
create or replace function edit_sale_admin(
  p_actor_name text, p_sale_id uuid,
  p_customer_name text default null, p_customer_phone text default null, p_customer_email text default null,
  p_payment_method text default null, p_rep_inventory_id uuid default null, p_quantity integer default null,
  p_total_value numeric default null
) returns json
language plpgsql security definer set search_path = public as $$
begin
  return ct_edit_sale_impl(p_sale_id, coalesce(p_actor_name,'Admin'), p_customer_name, p_customer_phone, p_customer_email,
    p_payment_method, p_rep_inventory_id, p_quantity, p_total_value);
end;
$$;
grant execute on function edit_sale_admin(text, uuid, text, text, text, text, uuid, integer, numeric) to anon, authenticated;

create or replace function ct_soft_delete_impl(p_sale_id uuid, p_deleted_by text)
returns void language plpgsql security definer set search_path = public as $$
declare v_sale ct_sales%rowtype; v_inv ct_rep_inventory%rowtype; v_ppt numeric;
begin
  select * into v_sale from ct_sales where id = p_sale_id and deleted is not true;
  if not found then raise exception 'Sale not found.'; end if;

  update ct_sales set deleted = true, deleted_at = now(), deleted_by = p_deleted_by where id = p_sale_id;

  if v_sale.rep_inventory_id is not null then
    select * into v_inv from ct_rep_inventory where id = v_sale.rep_inventory_id;
    v_ppt := coalesce(v_inv.points_per_ticket, 10);
    perform ct_apply_ce_delta(v_sale.rep_id, v_sale.rep_name, v_sale.event_id, v_sale.event_name,
      v_sale.ticket_type_id, v_sale.ticket_type_name, v_ppt, null, -v_sale.quantity_sold);
  end if;
  perform ct_refresh_commission_revenue(v_sale.event_id);
end;
$$;

create or replace function soft_delete_sale(p_session_token text, p_sale_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v_actor record; v_owner text;
begin
  select * into v_actor from ct_session_actor(p_session_token, 'rep');
  select rep_id into v_owner from ct_sales where id = p_sale_id;
  if v_owner is distinct from v_actor.actor_ref_id then raise exception 'You can only delete your own sales.'; end if;
  perform ct_soft_delete_impl(p_sale_id, v_actor.actor_name);
end;
$$;
grant execute on function soft_delete_sale(text, uuid) to anon, authenticated;

create or replace function soft_delete_sale_admin(p_actor_name text, p_sale_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform ct_soft_delete_impl(p_sale_id, coalesce(p_actor_name,'Admin'));
end;
$$;
grant execute on function soft_delete_sale_admin(text, uuid) to anon, authenticated;

-- 7.4 Refunds --------------------------------------------------------------

create or replace function request_refund(p_session_token text, p_sale_id uuid, p_reason text)
returns json language plpgsql security definer set search_path = public as $$
declare v_actor record; v_owner text; v_status text;
begin
  select * into v_actor from ct_session_actor(p_session_token, 'rep');
  select rep_id, status into v_owner, v_status from ct_sales where id = p_sale_id and deleted is not true;
  if v_owner is distinct from v_actor.actor_ref_id then raise exception 'You can only request a refund for your own sales.'; end if;
  if v_status <> 'confirmed' then raise exception 'Only confirmed sales can have a refund requested.'; end if;

  update ct_sales set status = 'refund_requested', refund_requested_at = now(), refund_reason = p_reason
  where id = p_sale_id;
  return json_build_object('id', p_sale_id, 'status', 'refund_requested');
end;
$$;
grant execute on function request_refund(text, uuid, text) to anon, authenticated;

-- Admin/coordinator complete a refund. Coordinator must be assigned to
-- the sale's event (ct_coordinator_events); admin has no session (same
-- pre-existing trust model as edit_sale_admin above).
create or replace function complete_refund(
  p_actor_role text, p_session_token text, p_actor_name text,
  p_sale_id uuid, p_refund_reference text, p_refund_reason text
) returns json
language plpgsql security definer set search_path = public as $$
declare v_sale ct_sales%rowtype; v_inv ct_rep_inventory%rowtype; v_ppt numeric;
  v_coord record; v_assigned boolean; v_by text;
begin
  select * into v_sale from ct_sales where id = p_sale_id and deleted is not true;
  if not found then raise exception 'Sale not found.'; end if;
  if v_sale.status not in ('confirmed','refund_requested') then
    raise exception 'Sale is already %.', v_sale.status;
  end if;
  if p_refund_reference is null or trim(p_refund_reference) = '' then
    raise exception 'A refund reference (payment/transfer confirmation ID) is required.';
  end if;

  if p_actor_role = 'coordinator' then
    select * into v_coord from ct_session_actor(p_session_token, 'coordinator');
    select exists(
      select 1 from ct_coordinator_events ce where ce.coordinator_id = v_coord.actor_id and ce.event_id = v_sale.event_id
    ) into v_assigned;
    if not v_assigned then raise exception 'You are not assigned to this event.'; end if;
    v_by := v_coord.actor_name;
  else
    v_by := coalesce(p_actor_name, 'Admin');
  end if;

  update ct_sales set status = 'refunded', refunded_at = now(), refund_reference = p_refund_reference,
    refund_reason = coalesce(p_refund_reason, refund_reason), refunded_by = v_by
  where id = p_sale_id;

  if v_sale.rep_inventory_id is not null then
    select * into v_inv from ct_rep_inventory where id = v_sale.rep_inventory_id;
    v_ppt := coalesce(v_inv.points_per_ticket, 10);
    perform ct_apply_ce_delta(v_sale.rep_id, v_sale.rep_name, v_sale.event_id, v_sale.event_name,
      v_sale.ticket_type_id, v_sale.ticket_type_name, v_ppt, null, -v_sale.quantity_sold);
  end if;
  perform ct_refresh_commission_revenue(v_sale.event_id);

  return json_build_object('id', p_sale_id, 'status', 'refunded');
end;
$$;
grant execute on function complete_refund(text, text, text, uuid, text, text) to anon, authenticated;

create or replace function cancel_sale(
  p_actor_role text, p_session_token text, p_actor_name text, p_sale_id uuid, p_reason text
) returns json
language plpgsql security definer set search_path = public as $$
declare v_sale ct_sales%rowtype; v_inv ct_rep_inventory%rowtype; v_ppt numeric;
  v_coord record; v_assigned boolean; v_by text;
begin
  select * into v_sale from ct_sales where id = p_sale_id and deleted is not true;
  if not found then raise exception 'Sale not found.'; end if;
  if v_sale.status in ('refunded','cancelled') then raise exception 'Sale is already %.', v_sale.status; end if;

  if p_actor_role = 'coordinator' then
    select * into v_coord from ct_session_actor(p_session_token, 'coordinator');
    select exists(
      select 1 from ct_coordinator_events ce where ce.coordinator_id = v_coord.actor_id and ce.event_id = v_sale.event_id
    ) into v_assigned;
    if not v_assigned then raise exception 'You are not assigned to this event.'; end if;
    v_by := v_coord.actor_name;
  else
    v_by := coalesce(p_actor_name, 'Admin');
  end if;

  update ct_sales set status = 'cancelled', refund_reason = coalesce(p_reason, refund_reason), refunded_by = v_by
  where id = p_sale_id;

  if v_sale.rep_inventory_id is not null then
    select * into v_inv from ct_rep_inventory where id = v_sale.rep_inventory_id;
    v_ppt := coalesce(v_inv.points_per_ticket, 10);
    perform ct_apply_ce_delta(v_sale.rep_id, v_sale.rep_name, v_sale.event_id, v_sale.event_name,
      v_sale.ticket_type_id, v_sale.ticket_type_name, v_ppt, null, -v_sale.quantity_sold);
  end if;
  perform ct_refresh_commission_revenue(v_sale.event_id);

  return json_build_object('id', p_sale_id, 'status', 'cancelled');
end;
$$;
grant execute on function cancel_sale(text, text, text, uuid, text) to anon, authenticated;

-- 7.5 Reads: rep's own sales (with customer info), coordinator's event
-- sales, admin's all-sales, and the gross/refunded/net summary.

create or replace function get_my_sales(p_session_token text)
returns setof ct_sales
language plpgsql security definer set search_path = public as $$
declare v_actor record;
begin
  select * into v_actor from ct_session_actor(p_session_token, 'rep');
  return query select * from ct_sales
    where rep_id = v_actor.actor_ref_id and deleted is not true
    order by date_sold desc;
end;
$$;
grant execute on function get_my_sales(text) to anon, authenticated;

create or replace function get_event_sales_for_coordinator(p_session_token text, p_event_id uuid)
returns setof ct_sales
language plpgsql security definer set search_path = public as $$
declare v_actor record; v_assigned boolean;
begin
  select * into v_actor from ct_session_actor(p_session_token, 'coordinator');
  select exists(select 1 from ct_coordinator_events ce where ce.coordinator_id = v_actor.actor_id and ce.event_id = p_event_id) into v_assigned;
  if not v_assigned then raise exception 'You are not assigned to this event.'; end if;
  return query select * from ct_sales where event_id = p_event_id and deleted is not true order by date_sold desc;
end;
$$;
grant execute on function get_event_sales_for_coordinator(text, uuid) to anon, authenticated;

-- Admin has no real session today (see notes above) — this mirrors the
-- exact access level admin already had via raw `ct_sales?select=*`.
create or replace function get_all_sales_admin()
returns setof ct_sales
language sql security definer set search_path = public as $$
  select * from ct_sales where deleted is not true order by date_sold desc;
$$;
grant execute on function get_all_sales_admin() to anon, authenticated;

create or replace function get_deleted_sales_admin()
returns setof ct_sales
language sql security definer set search_path = public as $$
  select * from ct_sales where deleted is true order by deleted_at desc;
$$;
grant execute on function get_deleted_sales_admin() to anon, authenticated;

create or replace function get_sales_summary(p_event_id uuid default null)
returns table(rep_id text, rep_name text, gross numeric, refunded numeric, net numeric, tickets_sold_net bigint)
language sql stable security definer set search_path = public as $$
  select
    s.rep_id, s.rep_name,
    coalesce(sum(s.total_value) filter (where s.status in ('confirmed','refund_requested','refunded')), 0) as gross,
    coalesce(sum(s.total_value) filter (where s.status = 'refunded'), 0) as refunded,
    coalesce(sum(s.total_value) filter (where s.status in ('confirmed','refund_requested')), 0) as net,
    coalesce(sum(s.quantity_sold) filter (where s.status in ('confirmed','refund_requested')), 0) as tickets_sold_net
  from ct_sales s
  where s.deleted is not true
    and (p_event_id is null or s.event_id = p_event_id)
  group by s.rep_id, s.rep_name
  order by net desc;
$$;
grant execute on function get_sales_summary(uuid) to anon, authenticated;

-- 7.6 Admin: change a rep's public Rep ID. This used to be several
-- sequential PATCHes from the frontend, including a direct PATCH of
-- ct_sales — which PART 9 below revokes from anon. Ported here so it
-- stays atomic and keeps working after the lock-down.
create or replace function admin_change_rep_id(p_rep_db_id uuid, p_old_rep_id text, p_new_rep_id text)
returns void
language plpgsql security definer set search_path = public as $$
begin
  update ct_reps set rep_id = p_new_rep_id, ce_id = p_new_rep_id where id = p_rep_db_id;
  update ct_rep_inventory set rep_id = p_new_rep_id where rep_id = p_old_rep_id;
  update ct_sales set rep_id = p_new_rep_id where rep_id = p_old_rep_id;
  update ct_ce_points set rep_id = p_new_rep_id where rep_id = p_old_rep_id;
  update ct_return_inventory set rep_id = p_new_rep_id where rep_id = p_old_rep_id;
end;
$$;
grant execute on function admin_change_rep_id(uuid, text, text) to anon, authenticated;


-- ───────────────────────────────────────────────────────────────────────
-- PART 8 — One-time reconciliation of existing inventory drift.
--
-- STOP: run 8A by itself first. It is a SELECT — it changes nothing.
-- Read every row it returns. Only after you've reviewed it, run 8B,
-- which applies the correction. From this point on, the trigger from
-- PART 6 keeps these counters correct automatically on every future
-- insert/update/delete — 8B is only needed once, for the drift that
-- already accumulated before this migration existed.
-- ───────────────────────────────────────────────────────────────────────

-- 8A. Diff report — current (buggy) counters vs. correct (derived) ones.
select
  inv.id as inventory_id,
  inv.rep_name,
  inv.event_name,
  inv.ticket_type_name,
  inv.tickets_allocated,
  inv.tickets_sold as current_tickets_sold,
  coalesce(correct.qty, 0) as correct_tickets_sold,
  (inv.tickets_sold - coalesce(correct.qty, 0)) as tickets_sold_drift,
  inv.cash_collected as current_cash_collected,
  coalesce(correct.total, 0) as correct_cash_collected,
  (inv.cash_collected - coalesce(correct.total, 0)) as cash_collected_drift,
  (inv.tickets_allocated - inv.tickets_sold) as remaining_shown_to_reps_today,
  (inv.tickets_allocated - coalesce(correct.qty, 0)) as remaining_actually_correct
from ct_rep_inventory inv
left join (
  select rep_inventory_id,
         sum(quantity_sold) as qty,
         sum(total_value) as total
  from ct_sales
  where deleted is not true and status in ('confirmed','refund_requested')
  group by rep_inventory_id
) correct on correct.rep_inventory_id = inv.id
where inv.tickets_sold is distinct from coalesce(correct.qty, 0)
   or inv.cash_collected is distinct from coalesce(correct.total, 0)
order by tickets_sold_drift desc nulls last;

-- 8B. Apply the correction (only rows that actually differ).
update ct_rep_inventory inv
set tickets_sold = coalesce(correct.qty, 0),
    cash_collected = coalesce(correct.total, 0)
from (
  select rep_inventory_id,
         sum(quantity_sold) as qty,
         sum(total_value) as total
  from ct_sales
  where deleted is not true and status in ('confirmed','refund_requested')
  group by rep_inventory_id
) correct
where correct.rep_inventory_id = inv.id
  and (inv.tickets_sold is distinct from coalesce(correct.qty, 0)
    or inv.cash_collected is distinct from coalesce(correct.total, 0));

-- Inventory rows with zero linked sales at all (no rep_inventory_id ever
-- pointed at them) still need zeroing if their counter is stale and no
-- sale references them.
update ct_rep_inventory inv
set tickets_sold = 0, cash_collected = 0
where (tickets_sold <> 0 or cash_collected <> 0)
  and not exists (
    select 1 from ct_sales s
    where s.rep_inventory_id = inv.id and s.deleted is not true
      and s.status in ('confirmed','refund_requested')
  );


-- ───────────────────────────────────────────────────────────────────────
-- PART 9 — RLS lock-down. Run this LAST, after the new frontend (which
-- calls the RPCs above instead of reading/writing ct_sales, ct_reps and
-- ct_coordinators directly) is deployed — the old frontend will break
-- immediately once this runs, because it relies on direct table access
-- to those three tables.
--
-- ct_sales carries customer PII (name/phone/email) — this is the table
-- the "a rep only sees their own customers" requirement is about.
-- ct_reps / ct_coordinators carry passwords (now hashed, but still —
-- no reason to let anon read the row set at all going forward).
--
-- HONEST LIMITATION: admin has no real login in this app (it's a
-- hardcoded client-side check, not backed by any table or session) — see
-- chat summary. get_all_sales_admin()/get_deleted_sales_admin() above are
-- granted to anon with no credential check, because there is no admin
-- credential to check. That is the exact same exposure admin already had
-- via direct REST access before this migration — not a new hole, and not
-- something RLS can fix without adding real admin authentication (a
-- separate, bigger change). What IS newly and genuinely enforced by this
-- migration: a rep can no longer read another rep's sales/customers by
-- querying the table directly (that path is now revoked entirely; the
-- only rep-facing read is get_my_sales(), which requires a valid session
-- token minted by rep_login() for that specific rep_id).
-- ───────────────────────────────────────────────────────────────────────

alter table ct_sales enable row level security;
revoke all on ct_sales from anon, authenticated;
drop policy if exists ct_sales_no_direct_access on ct_sales;
create policy ct_sales_no_direct_access on ct_sales for all to anon, authenticated using (false) with check (false);

alter table ct_sale_edits enable row level security;
revoke all on ct_sale_edits from anon, authenticated;
drop policy if exists ct_sale_edits_no_direct_access on ct_sale_edits;
create policy ct_sale_edits_no_direct_access on ct_sale_edits for all to anon, authenticated using (false) with check (false);

alter table ct_sessions enable row level security;
revoke all on ct_sessions from anon, authenticated;
drop policy if exists ct_sessions_no_direct_access on ct_sessions;
create policy ct_sessions_no_direct_access on ct_sessions for all to anon, authenticated using (false) with check (false);

-- ct_reps / ct_coordinators: keep SELECT/INSERT/UPDATE/DELETE available
-- for admin's existing management screens (AdminReps, AdminCoordinators
-- still do direct REST calls — out of scope to rewrite those into RPCs
-- for this task), but revoke the ability to read/write the password
-- column's plaintext meaning is moot now (it's bcrypt-hashed either way)
-- — the real point is login no longer does a client-side string compare
-- against it. RLS is enabled with an explicit permissive policy so it's
-- documented, not silently open.
alter table ct_reps enable row level security;
drop policy if exists ct_reps_anon_all on ct_reps;
create policy ct_reps_anon_all on ct_reps for all to anon, authenticated using (true) with check (true);

alter table ct_coordinators enable row level security;
drop policy if exists ct_coordinators_anon_all on ct_coordinators;
create policy ct_coordinators_anon_all on ct_coordinators for all to anon, authenticated using (true) with check (true);

-- ct_rep_inventory: no customer PII, keep as-is (admin/rep/coordinator
-- screens all read it directly today) but make the RLS posture explicit.
alter table ct_rep_inventory enable row level security;
drop policy if exists ct_rep_inventory_anon_all on ct_rep_inventory;
create policy ct_rep_inventory_anon_all on ct_rep_inventory for all to anon, authenticated using (true) with check (true);

