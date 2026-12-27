-- Fabric Shop Tracker -> TEXO automatic delivery bridge
-- Run this in the SQL Editor of the NEW Supabase project used by TEXO.
-- TEXO must already have the device-pairing tables/functions installed.

create or replace function public.texo_receive_fabric_delivery(
  p_workspace_id uuid,
  p_delivery jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_payload jsonb;
  v_state jsonb;
  v_inventory jsonb;
  v_stock_ins jsonb;
  v_imports jsonb;
  v_delivery_id text;
  v_name text;
  v_date text;
  v_notes text;
  v_qty numeric;
  v_cost numeric;
  v_unit text;
  v_old_qty numeric;
  v_old_cost numeric;
  v_item_id text;
  v_item jsonb;
  v_found boolean := false;
  v_idx integer := 0;
  v_new_inventory jsonb := '[]'::jsonb;
begin
  if auth.uid() is null then
    raise exception 'Sign-in required';
  end if;

  if not exists (
    select 1 from public.texo_workspace_members
    where workspace_id = p_workspace_id and user_id = auth.uid()
  ) then
    raise exception 'This Fabric Shop Tracker device is not paired with the TEXO workspace';
  end if;

  if jsonb_typeof(p_delivery) <> 'object' then
    raise exception 'Delivery data is invalid';
  end if;

  v_delivery_id := coalesce(p_delivery->>'id', '');
  v_name := btrim(coalesce(p_delivery->>'material', p_delivery->>'item', ''));
  v_qty := coalesce(nullif(p_delivery->>'qty','')::numeric,
                    nullif(p_delivery->>'meters','')::numeric,
                    (coalesce(nullif(p_delivery->>'rolls','')::numeric,0) *
                     coalesce(nullif(p_delivery->>'per','')::numeric,0)));
  v_unit := case lower(coalesce(p_delivery->>'unit','meter')) when 'kg' then 'kg' when 'piece' then 'other' else 'meter' end;
  v_cost := coalesce(nullif(p_delivery->>'price','')::numeric,
                     nullif(p_delivery->>'purchasePrice','')::numeric,
                     nullif(p_delivery->>'costPrice','')::numeric, 0);
  v_date := coalesce(p_delivery->>'date', to_char(now() at time zone 'UTC','YYYY-MM-DD'));
  v_notes := coalesce(p_delivery->>'notes','');

  if v_delivery_id = '' or v_name = '' or v_qty is null or v_qty <= 0 or v_cost < 0 then
    raise exception 'Delivery needs an ID, fabric name, positive quantity and valid cost';
  end if;

  select payload into v_payload
  from public.texo_cloud_snapshots
  where workspace_id = p_workspace_id
  for update;

  if v_payload is null then
    raise exception 'TEXO has not uploaded its first cloud snapshot yet. Open TEXO and sync once, then retry.';
  end if;

  if coalesce(v_payload->>'app','') <> 'TEXO' or jsonb_typeof(v_payload->'state') <> 'object' then
    raise exception 'The TEXO cloud snapshot format is not recognized';
  end if;

  v_state := v_payload->'state';
  v_inventory := coalesce(v_state->'inventory','[]'::jsonb);
  v_stock_ins := coalesce(v_state->'stockIns','[]'::jsonb);
  v_imports := coalesce(v_state->'legacyImports','[]'::jsonb);

  if exists (
    select 1 from jsonb_array_elements(v_imports) x
    where x->>'sourceKey' = 'fabric-shop-delivery:' || v_delivery_id
  ) then
    return jsonb_build_object('status','duplicate','delivery_id',v_delivery_id);
  end if;

  for v_item in select value from jsonb_array_elements(v_inventory)
  loop
    if lower(btrim(coalesce(v_item->>'name',''))) = lower(v_name)
       and coalesce(v_item->>'unit','meter') = v_unit then
      v_found := true;
      v_item_id := v_item->>'id';
      v_old_qty := coalesce(nullif(v_item->>'qty','')::numeric,0);
      v_old_cost := coalesce(nullif(v_item->>'avgCost','')::numeric,
                             nullif(v_item->>'purchasePrice','')::numeric,0);
      v_item := jsonb_set(v_item,'{qty}',to_jsonb(v_old_qty + v_qty),true);
      v_item := jsonb_set(v_item,'{avgCost}',
        to_jsonb(case when v_old_qty + v_qty > 0
          then ((v_old_qty*v_old_cost)+(v_qty*v_cost))/(v_old_qty+v_qty)
          else v_cost end),true);
    end if;
    v_new_inventory := v_new_inventory || jsonb_build_array(v_item);
  end loop;

  if not v_found then
    v_item_id := 'fabric-shop-' || regexp_replace(v_delivery_id, '[^a-zA-Z0-9_-]', '', 'g');
    if v_item_id = 'fabric-shop-' then
      v_item_id := 'fabric-shop-' || md5(v_delivery_id);
    end if;
    v_item := jsonb_build_object(
      'id',v_item_id,'name',v_name,'unit',v_unit,'qty',v_qty,
      'avgCost',v_cost,'purchasePrice',v_cost,'sellPrice',0
    );
    v_new_inventory := v_new_inventory || jsonb_build_array(v_item);
  end if;

  v_stock_ins := v_stock_ins || jsonb_build_array(jsonb_build_object(
    'id','fabric-delivery-' || md5(v_delivery_id),
    'itemId',v_item_id,'itemName',v_name,'qty',v_qty,'meters',case when v_unit='meter' then v_qty else 0 end,
    'unit',v_unit,'cost',v_cost,'date',v_date,
    'supplier','Fabric Shop Tracker',
    'notes',v_notes,'source','fabric-shop-tracker',
    'sourceDeliveryId',v_delivery_id
  ));

  v_imports := v_imports || jsonb_build_array(jsonb_build_object(
    'sourceKey','fabric-shop-delivery:' || v_delivery_id,
    'importedAt',now(),'source','Fabric Shop Tracker',
    'deliveryId',v_delivery_id,'quantity',v_qty
  ));

  v_state := jsonb_set(v_state,'{inventory}',v_new_inventory,true);
  v_state := jsonb_set(v_state,'{stockIns}',v_stock_ins,true);
  v_state := jsonb_set(v_state,'{legacyImports}',v_imports,true);
  v_payload := jsonb_set(v_payload,'{state}',v_state,true);

  update public.texo_cloud_snapshots
  set payload = v_payload, updated_at = now(), updated_by = auth.uid()
  where workspace_id = p_workspace_id;

  return jsonb_build_object('status','imported','delivery_id',v_delivery_id,
                            'fabric',v_name,'quantity',v_qty,'item_id',v_item_id);
end;
$$;

revoke all on function public.texo_receive_fabric_delivery(uuid,jsonb) from public;
grant execute on function public.texo_receive_fabric_delivery(uuid,jsonb) to authenticated;


-- Generate an additional one-time pairing code for an existing TEXO workspace.
-- This lets another app (such as Fabric Shop Tracker) join without replacing
-- the workspace already used by the user's two TEXO devices.
create or replace function public.texo_create_additional_pair_code(p_workspace_id uuid)
returns text
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_code text;
begin
  if auth.uid() is null then raise exception 'Sign-in required'; end if;
  if not exists (
    select 1 from public.texo_workspace_members
    where workspace_id = p_workspace_id and user_id = auth.uid()
  ) then raise exception 'You are not a member of this TEXO workspace'; end if;

  loop
    v_code := lpad((floor(random() * 1000000))::bigint::text, 6, '0');
    begin
      insert into public.texo_pair_codes(code_hash, workspace_id, expires_at)
      values (encode(extensions.digest(v_code, 'sha256'), 'hex'), p_workspace_id, now() + interval '10 minutes');
      exit;
    exception when unique_violation then
      -- Retry if the generated code has already been used or is still present.
    end;
  end loop;
  return v_code;
end;
$$;

revoke all on function public.texo_create_additional_pair_code(uuid) from public;
grant execute on function public.texo_create_additional_pair_code(uuid) to authenticated;
