-- Several menus can be open at once (e.g. this week's pickup + the Christmas menu).
-- The shop page shows each open menu as its own section, and one checkout can include
-- items from several menus: one order per menu, each with its own pickup time.

-- 1. No more "only one active menu".
drop trigger if exists menus_one_active on public.menus;
drop function if exists public.one_active_menu();

-- 2. Checkout for a cart that spans menus, all-or-nothing.
-- p: {orderId, name, phone, email, pay, groups: [{drop, slot, items:{itemId: qty}}, ...]}
-- Each group is placed with place_order() (same checks, locking and duplicate protection),
-- using orderId + ":" + menu id as that order's key. If any group fails, every order from
-- this checkout is rolled back and the customer gets that group's message.
create function public.place_orders(p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_key    text := left(btrim(coalesce(p ->> 'orderId', '')), 40);
  v_groups jsonb := case when jsonb_typeof(p -> 'groups') = 'array' then p -> 'groups' else '[]'::jsonb end;
  g        jsonb;
  r        jsonb;
  v_orders jsonb := '[]'::jsonb;
  v_total  numeric(10,2) := 0;
  v_seen   text[] := '{}';
  v_msg    text;
  v_hint   text;
begin
  if v_key = '' then return public.fail('Refresh the page and try again.', true); end if;
  if jsonb_array_length(v_groups) = 0 then return public.fail('Your order is empty.'); end if;
  if jsonb_array_length(v_groups) > 6 then return public.fail('Your order has too many menus.'); end if;

  begin
    -- Fixed order by menu id, so two checkouts never wait on each other's locks.
    for g in select value from jsonb_array_elements(v_groups) order by value ->> 'drop' loop
      if (g ->> 'drop') = any(v_seen) then continue; end if;
      v_seen := v_seen || (g ->> 'drop');
      r := public.place_order(jsonb_build_object(
        'orderId', v_key || ':' || left(coalesce(g ->> 'drop', ''), 23),
        'drop', g -> 'drop', 'slot', g -> 'slot', 'items', g -> 'items',
        'name', p -> 'name', 'phone', p -> 'phone', 'email', p -> 'email', 'pay', p -> 'pay'));
      if not coalesce((r ->> 'ok')::boolean, false) then
        raise exception using errcode = 'P0001', message = coalesce(r ->> 'error', 'Your order didn''t go through.'),
          hint = coalesce(r ->> 'refresh', 'false');
      end if;
      v_orders := v_orders || jsonb_build_array(r);
      v_total := v_total + (r ->> 'total')::numeric;
    end loop;
  exception when sqlstate 'P0001' then
    get stacked diagnostics v_msg = message_text, v_hint = pg_exception_hint;
    return public.fail(v_msg, v_hint = 'true');
  end;

  return jsonb_build_object('ok', true, 'orders', v_orders, 'total', v_total);
end $$;

revoke execute on function public.place_orders(jsonb) from public;
grant execute on function public.place_orders(jsonb) to anon, authenticated;
