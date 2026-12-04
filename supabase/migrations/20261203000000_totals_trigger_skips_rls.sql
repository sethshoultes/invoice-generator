-- Multi-line invoice saves time out (#6).
-- The passcode policies (20261114000000_passcode_rls.sql) run one bcrypt check per
-- statement. The per-row totals trigger on line_items issues its own UPDATE of
-- invoices and two reads of line_items for every inserted, changed or deleted line,
-- and each of those is a new statement with its own check. An 11-line save made
-- dozens of bcrypt calls and passed the anon role's statement timeout (57014).
--
-- The trigger now runs as its owner, which bypasses RLS, so a save makes one check
-- for the line_items statement itself and none per line. That opens nothing: the
-- trigger only fires after the caller's insert, update or delete on line_items has
-- passed the passcode policy, and it only rewrites the totals of that line's invoice.
-- The passcode rule itself does not change.
--
-- The owner must bypass RLS (every app table has FORCE ROW LEVEL SECURITY, which
-- binds a plain owner too). On Supabase the owner is `postgres`, which has
-- rolbypassrls. The check at the end refuses to finish otherwise, because a trigger
-- that still checked RLS would leave saves timing out with no other sign.
-- Idempotent: run it in the Supabase SQL editor as `postgres`.

create or replace function public.update_invoice_totals()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
    update public.invoices
    set
        subtotal = (
            select coalesce(sum(total_price), 0)
            from public.line_items
            where invoice_id = coalesce(new.invoice_id, old.invoice_id)
        ),
        total = (
            select coalesce(sum(total_price), 0)
            from public.line_items
            where invoice_id = coalesce(new.invoice_id, old.invoice_id)
        ) + coalesce(adjustments, 0),
        updated_at = current_timestamp
    where id = coalesce(new.invoice_id, old.invoice_id);

    return coalesce(new, old);
end;
$$;

-- Keep this revoke. It is what stops a caller attaching this owner-privileged function
-- to a table of their own and rewriting any invoice's totals with no passcode. Firing
-- a trigger does not check EXECUTE, so the real triggers still run.
revoke all on function public.update_invoice_totals() from public, anon, authenticated;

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
