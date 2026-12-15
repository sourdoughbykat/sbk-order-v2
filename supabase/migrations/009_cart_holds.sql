-- Items in a cart are held for 4 minutes, so nobody else can buy them while the
-- customer checks out. Any change to the cart (or opening checkout) restarts the 4
-- minutes. A hold that runs out simply stops counting: nothing to clean up by hand.
-- Kat's stock numbers (menu_items.available) are unchanged: a hold is not a sale.
-- The shop page sends a random cart id with get_menu, hold_cart and place_orders.

-- 1. Holds: one row per cart and item.
create table public.cart_holds (
  cart_id    text not null,
  menu_id    text not null,
  item_id    text not null,
  qty        int  not null check (qty > 0 and qty <= 50),
  expires_at timestamptz not null,
  primary key (cart_id, menu_id, item_id)
);
create index cart_holds_item_idx on public.cart_holds (menu_id, item_id, expires_at);
alter table public.cart_holds enable row level security;
revoke all on public.cart_holds from anon, authenticated;
grant select on public.cart_holds to authenticated;
create policy "admins read holds" on public.cart_holds for select to authenticated using (public.is_admin());

-- How many of an item other carts are holding right now.
create function public.held_by_others(p_menu text, p_item text, p_cart text) returns int
language sql stable security definer set search_path = '' as $$
  select coalesce(sum(qty), 0)::int from public.cart_holds
   where menu_id = p_menu and item_id = p_item and cart_id <> coalesce(p_cart, '') and expires_at > now();
$$;
revoke execute on function public.held_by_others(text, text, text) from public, anon, authenticated;

-- 2. Hold (or release) a cart's items. p: {cart, items: {"menuId|itemId": qty}}
-- Holds what it can and says how many it got and how many this cart could have.
create function public.hold_cart(p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_cart  text := left(btrim(coalesce(p ->> 'cart', '')), 64);
  v_items jsonb := case when jsonb_typeof(p -> 'items') = 'object' then p -> 'items' else '{}'::jsonb end;
  v_exp   timestamptz := now() + interval '4 minutes';
  v_out   jsonb := '{}'::jsonb;
  w       record;
  it      public.menu_items;
  v_free  int;
  v_got   int;
begin
  if v_cart = '' then return public.fail('Refresh the page and try again.', true); end if;
  if (select count(*) from jsonb_object_keys(v_items)) > 30 then return public.fail('Your order has too many items.'); end if;

  -- Tidy up holds that ran out a while ago.
  delete from public.cart_holds where expires_at < now() - interval '10 minutes';

  if not (select shop_open from public.settings where id = 1) then
    delete from public.cart_holds where cart_id = v_cart;
    return public.fail('Pre-orders are closed right now.', true);
  end if;

  -- Let go of anything no longer in the cart.
  delete from public.cart_holds h where h.cart_id = v_cart and not (v_items ? (h.menu_id || '|' || h.item_id));

  -- Same lock order as place_orders (menu, then item), so they never wait on each other.
  for w in
    select split_part(k, '|', 1) as menu_id, substr(k, length(split_part(k, '|', 1)) + 2) as item_id, k,
           least(50, greatest(0, case when jsonb_typeof(v_items -> k) = 'number' then floor((v_items ->> k)::numeric) else 0 end))::int as qty
      from jsonb_object_keys(v_items) k
     order by 1, 2
  loop
    select i.* into it from public.menu_items i join public.menus m on m.id = i.menu_id
     where i.menu_id = w.menu_id and i.item_id = w.item_id and i.show and m.taking_orders
       for update of i;
    if not found then
      v_free := 0;
    else
      v_free := greatest(0, it.available - public.held_by_others(w.menu_id, w.item_id, v_cart));
    end if;
    v_got := least(w.qty, v_free);
    if v_got > 0 then
      insert into public.cart_holds (cart_id, menu_id, item_id, qty, expires_at)
      values (v_cart, w.menu_id, w.item_id, v_got, v_exp)
      on conflict (cart_id, menu_id, item_id) do update set qty = excluded.qty, expires_at = excluded.expires_at;
    else
      delete from public.cart_holds where cart_id = v_cart and menu_id = w.menu_id and item_id = w.item_id;
    end if;
    v_out := v_out || jsonb_build_object(w.k, jsonb_build_object('held', v_got, 'left', v_free));
  end loop;

  return jsonb_build_object('ok', true, 'seconds', 240, 'items', v_out);
end $$;
revoke execute on function public.hold_cart(jsonb) from public;
grant execute on function public.hold_cart(jsonb) to anon, authenticated;

-- 3. The menu counts other carts' holds as taken. get_menu() (old pages) still works.
create function public.get_menu(p_cart text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'ok', true,
    'shopOpen', s.shop_open,
    'bakery', s.bakery_name,
    'zelle', s.zelle,
    'zelleName', s.zelle_name,
    'venmo', ltrim(s.venmo, '@'),
    'acceptCash', s.accept_cash,
    'holdSeconds', 240,
    'drops', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', d.id, 'name', d.name, 'pickup', d.pickup, 'closes', d.order_deadline, 'open', d.taking_orders,
        'items', coalesce((
          select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
            'id', i.item_id, 'name', i.name, 'desc', i.description, 'price', i.price,
            'qty', greatest(0, i.available - h.held),
            'inCarts', case when i.available > 0 and i.available - h.held <= 0 then true end,
            'art', coalesce(nullif(i.emoji, ''), '🍞'), 'photo', nullif(i.photo, '')))
            order by i.sort, i.name)
          from public.menu_items i
          cross join lateral (select public.held_by_others(i.menu_id, i.item_id, p_cart) as held) h
          where i.menu_id = d.id and i.show), '[]'::jsonb),
        'slots', coalesce((
          select jsonb_agg(jsonb_build_object(
            'id', x.slot_id, 'label', x.pickup_time,
            'left', greatest(0, x.max_orders - (
              select count(*) from public.orders o
              where o.menu_id = d.id and o.slot_id = x.slot_id and o.status <> 'Canceled' and o.archived_at is null)))
            order by x.sort, x.slot_id)
          from public.slots x where x.menu_id = d.id), '[]'::jsonb))
        order by d.sort, d.id)
      from public.menus d), '[]'::jsonb))
  from public.settings s where s.id = 1;
$$;
revoke execute on function public.get_menu(text) from public;
grant execute on function public.get_menu(text) to anon, authenticated;

create or replace function public.get_menu() returns jsonb
language sql stable security definer set search_path = '' as $$
  select public.get_menu(''::text);
$$;

-- 4. Placing an order: other carts' holds don't count as stock; this cart's hold is used up.
create or replace function public.place_order(p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_key   text := left(btrim(coalesce(p ->> 'orderId', '')), 64);
  v_name  text := left(btrim(coalesce(p ->> 'name', '')), 60);
  v_phone text := left(btrim(coalesce(p ->> 'phone', '')), 30);
  v_email text := lower(left(btrim(coalesce(p ->> 'email', '')), 100));
  v_menu  text := btrim(coalesce(p ->> 'drop', ''));
  v_slot  text := btrim(coalesce(p ->> 'slot', ''));
  v_pay   text := case lower(btrim(coalesce(p ->> 'pay', ''))) when 'zelle' then 'Zelle' when 'venmo' then 'Venmo' when 'cash' then 'Cash' end;
  v_cart  text := left(btrim(coalesce(p ->> 'cart', '')), 64);
  v_items jsonb := case when jsonb_typeof(p -> 'items') = 'object' then p -> 'items' else '{}'::jsonb end;
  s       public.settings;
  d       public.menus;
  sl      public.slots;
  it      public.menu_items;
  k       text;
  q       int;
  n       numeric;
  v_taken int;
  v_num   int;
  v_total numeric(10,2) := 0;
  v_summary text := '';
  v_wanted jsonb := '[]'::jsonb;
  v_w     jsonb;
  v_free  int;
begin
  if v_key = '' then return public.fail('Refresh the page and try again.', true); end if;
  if v_name = '' or v_phone = '' or v_slot = '' then
    return public.fail('Add your name, a phone number and a pickup time to place your order.');
  end if;
  if v_email <> '' and v_email !~ '^[^\s@]+@[^\s@]+\.[^\s@]+$' then return public.fail('Check your email address.'); end if;

  -- Retry of an order that already went through: same receipt back.
  select order_num into v_num from public.orders where order_key = v_key;
  if found then return public.order_receipt(v_num); end if;

  select * into s from public.settings where id = 1;
  if not s.shop_open then return public.fail('Pre-orders are closed right now.', true); end if;

  select * into d from public.menus where id = v_menu;
  if not found or not d.taking_orders then return public.fail('This menu just closed. Refresh to see what''s available.', true); end if;

  if v_pay is null then return public.fail('Choose how you''d like to pay.'); end if;
  if v_pay = 'Venmo' and btrim(s.venmo) = '' then return public.fail('Venmo isn''t available. Choose another way to pay.', true); end if;
  if v_pay = 'Cash' and not s.accept_cash then return public.fail('Cash isn''t available. Choose another way to pay.', true); end if;

  if (select count(*) from jsonb_object_keys(v_items)) > 30 then return public.fail('Your order has too many items.'); end if;
  for k in select jsonb_object_keys(v_items) order by 1 loop
    n := case when jsonb_typeof(v_items -> k) = 'number' then floor((v_items ->> k)::numeric) else 0 end;
    if n > 50 then return public.fail('That''s more than we can bake in one order. Message Kat for large orders.'); end if;
    q := n::int;
    if q > 0 then v_wanted := v_wanted || jsonb_build_array(jsonb_build_object('id', k, 'qty', q)); end if;
  end loop;
  if jsonb_array_length(v_wanted) = 0 then return public.fail('Your order is empty.'); end if;

  -- One order per slot at a time from here (the slot row is locked until this order is saved).
  select * into sl from public.slots where menu_id = v_menu and slot_id = v_slot for update;
  if not found then return public.fail('That pickup time isn''t available anymore. Choose another.', true); end if;

  -- Re-check for a duplicate now that we hold the lock.
  select order_num into v_num from public.orders where order_key = v_key;
  if found then return public.order_receipt(v_num); end if;

  select count(*) into v_taken from public.orders
   where menu_id = v_menu and slot_id = v_slot and status <> 'Canceled' and archived_at is null;
  if v_taken >= sl.max_orders then return public.fail(sl.pickup_time || ' just filled up. Choose another pickup time.', true); end if;

  -- Lock each item (in a fixed order, so two orders never wait on each other) and check stock.
  for v_w in select value from jsonb_array_elements(v_wanted) order by value ->> 'id' loop
    select * into it from public.menu_items
     where menu_id = v_menu and item_id = v_w ->> 'id' and show for update;
    if not found then return public.fail('Something on your order isn''t on the menu anymore.', true); end if;
    -- Items held in other people's carts aren't for sale; this checkout's own hold is.
    v_free := it.available - public.held_by_others(v_menu, it.item_id, v_cart);
    if (v_w ->> 'qty')::int > v_free then
      return public.fail(case when v_free > 0
        then 'Only ' || v_free || ' ' || it.name || ' left. Adjust your order and try again.'
        when it.available > 0
        then it.name || ' is in other people''s carts right now. Try again in a few minutes.'
        else it.name || ' just sold out. Adjust your order and try again.' end, true);
    end if;
    v_total := v_total + it.price * (v_w ->> 'qty')::int;
    v_summary := v_summary || case when v_summary = '' then '' else ', ' end || (v_w ->> 'qty') || ' x ' || it.name;
  end loop;

  insert into public.orders (order_key, menu_id, menu_name, customer_name, phone, email, slot_id, pickup, items_summary, total, payment)
  values (v_key, v_menu, d.name, v_name, v_phone, v_email, v_slot, sl.pickup_time, v_summary, v_total, v_pay)
  returning order_num into v_num;

  insert into public.order_lines (order_num, menu_id, item_id, item_name, qty, price)
  select v_num, v_menu, i.item_id, i.name, (w.value ->> 'qty')::int, i.price
    from jsonb_array_elements(v_wanted) w
    join public.menu_items i on i.menu_id = v_menu and i.item_id = w.value ->> 'id';

  update public.menu_items i set available = i.available - (w.value ->> 'qty')::int
    from jsonb_array_elements(v_wanted) w
   where i.menu_id = v_menu and i.item_id = w.value ->> 'id';

  -- The order is saved, so this cart's hold on these items is done.
  if v_cart <> '' then delete from public.cart_holds where cart_id = v_cart and menu_id = v_menu; end if;

  return public.order_receipt(v_num);
exception
  when unique_violation then
    -- Two tabs sent the same checkout at the same instant: return the one that won.
    select order_num into v_num from public.orders where order_key = v_key;
    if found then return public.order_receipt(v_num); end if;
    raise;
end $$;

-- 5. place_orders passes the cart id through.
create or replace function public.place_orders(p jsonb) returns jsonb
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
        'cart', p -> 'cart', 'name', p -> 'name', 'phone', p -> 'phone', 'email', p -> 'email', 'pay', p -> 'pay'));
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
