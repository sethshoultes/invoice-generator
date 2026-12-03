-- Totals trigger follow-ups (#8, from the Fable read of #7).
-- 1. A line moved to another invoice now recomputes both invoices. The old trigger
--    used coalesce(new.invoice_id, old.invoice_id), so the invoice the line left kept
--    a stale total.
-- 2. The owner check now runs BEFORE the function is redefined. A failed check then
--    changes nothing, even when the file is run statement by statement.
-- The function stays security definer with an empty search_path, so a multi-line save
-- still makes one passcode check (#6). Idempotent: run it as `postgres`.

-- `create or replace` keeps the existing owner, so check that owner first. It must
-- bypass RLS: every app table has FORCE ROW LEVEL SECURITY, which binds a plain owner
-- too, and a trigger that still checked RLS would bring back the per-line passcode
-- checks and the save timeouts with no other sign.
do $$
declare
    owner_bypasses boolean;
begin
    select r.rolsuper or r.rolbypassrls into owner_bypasses
    from pg_proc p join pg_roles r on r.oid = p.proowner
    where p.oid = 'public.update_invoice_totals()'::regprocedure;

    if not owner_bypasses then
        raise exception 'update_invoice_totals() is owned by a role without BYPASSRLS; run this as postgres';
    end if;
end $$;

create or replace function public.update_invoice_totals()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
    inv record;
begin
    -- NEW is null on delete and OLD on insert; on an update that moves a line, both
    -- invoices change.
    for inv in
        select distinct id from unnest(array[new.invoice_id, old.invoice_id]) as id
        where id is not null
    loop
        update public.invoices
        set
            subtotal = (
                select coalesce(sum(total_price), 0)
                from public.line_items
                where invoice_id = inv.id
            ),
            total = (
                select coalesce(sum(total_price), 0)
                from public.line_items
                where invoice_id = inv.id
            ) + coalesce(adjustments, 0),
            updated_at = current_timestamp
        where id = inv.id;
    end loop;

    return coalesce(new, old);
end;
$$;

-- Keep this revoke. It is what stops a caller attaching this owner-privileged function
-- to a table of their own and rewriting any invoice's totals with no passcode. Firing
-- a trigger does not check EXECUTE, so the real triggers still run.
revoke all on function public.update_invoice_totals() from public, anon, authenticated;
