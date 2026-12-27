-- TEXO private device-pairing cloud sync
-- Run once in Supabase SQL Editor for project leofxqxunajzcmsnuezt.
create extension if not exists pgcrypto;

create table if not exists public.texo_workspaces (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now()
);

create table if not exists public.texo_workspace_members (
  workspace_id uuid not null references public.texo_workspaces(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (workspace_id, user_id)
);

create table if not exists public.texo_pair_codes (
  code_hash text primary key,
  workspace_id uuid not null references public.texo_workspaces(id) on delete cascade,
  expires_at timestamptz not null,
  used_at timestamptz,
  created_at timestamptz not null default now()
);

create table if not exists public.texo_cloud_snapshots (
  workspace_id uuid primary key references public.texo_workspaces(id) on delete cascade,
  payload jsonb not null,
  updated_at timestamptz not null default now(),
  updated_by uuid references auth.users(id)
);

alter table public.texo_workspace_members enable row level security;
alter table public.texo_cloud_snapshots enable row level security;
alter table public.texo_workspaces enable row level security;
alter table public.texo_pair_codes enable row level security;

drop policy if exists "TEXO members can view own memberships" on public.texo_workspace_members;
create policy "TEXO members can view own memberships"
on public.texo_workspace_members for select to authenticated
using (user_id = auth.uid());

drop policy if exists "TEXO members can read workspace snapshot" on public.texo_cloud_snapshots;
create policy "TEXO members can read workspace snapshot"
on public.texo_cloud_snapshots for select to authenticated
using (exists (
  select 1 from public.texo_workspace_members m
  where m.workspace_id = texo_cloud_snapshots.workspace_id
    and m.user_id = auth.uid()
));

drop policy if exists "TEXO members can create workspace snapshot" on public.texo_cloud_snapshots;
create policy "TEXO members can create workspace snapshot"
on public.texo_cloud_snapshots for insert to authenticated
with check (exists (
  select 1 from public.texo_workspace_members m
  where m.workspace_id = texo_cloud_snapshots.workspace_id
    and m.user_id = auth.uid()
));

drop policy if exists "TEXO members can update workspace snapshot" on public.texo_cloud_snapshots;
create policy "TEXO members can update workspace snapshot"
on public.texo_cloud_snapshots for update to authenticated
using (exists (
  select 1 from public.texo_workspace_members m
  where m.workspace_id = texo_cloud_snapshots.workspace_id
    and m.user_id = auth.uid()
))
with check (exists (
  select 1 from public.texo_workspace_members m
  where m.workspace_id = texo_cloud_snapshots.workspace_id
    and m.user_id = auth.uid()
));

create or replace function public.texo_create_workspace_pair_code()
returns table(workspace_id uuid, pair_code text)
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_workspace uuid;
  v_code text;
begin
  if auth.uid() is null then raise exception 'Sign-in required'; end if;
  insert into public.texo_workspaces default values returning id into v_workspace;
  insert into public.texo_workspace_members(workspace_id, user_id)
  values (v_workspace, auth.uid());

  loop
    v_code := lpad((floor(random() * 1000000))::bigint::text, 6, '0');
    begin
      insert into public.texo_pair_codes(code_hash, workspace_id, expires_at)
      values (encode(extensions.digest(v_code, 'sha256'), 'hex'), v_workspace, now() + interval '10 minutes');
      exit;
    exception when unique_violation then
      -- Generate another code if this one is already active or retained.
    end;
  end loop;
  return query select v_workspace, v_code;
end;
$$;

create or replace function public.texo_join_workspace_pair_code(p_code text)
returns uuid
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_workspace uuid;
begin
  if auth.uid() is null then raise exception 'Sign-in required'; end if;
  if p_code is null or p_code !~ '^[0-9]{6}$' then raise exception 'Enter a valid six-digit pairing code'; end if;

  update public.texo_pair_codes
     set used_at = now()
   where code_hash = encode(extensions.digest(p_code, 'sha256'), 'hex')
     and used_at is null
     and expires_at > now()
   returning texo_pair_codes.workspace_id into v_workspace;

  if v_workspace is null then raise exception 'Pairing code is invalid, expired, or already used'; end if;

  insert into public.texo_workspace_members(workspace_id, user_id)
  values (v_workspace, auth.uid())
  on conflict do nothing;

  return v_workspace;
end;
$$;

revoke all on function public.texo_create_workspace_pair_code() from public;
revoke all on function public.texo_join_workspace_pair_code(text) from public;
grant execute on function public.texo_create_workspace_pair_code() to authenticated;
grant execute on function public.texo_join_workspace_pair_code(text) to authenticated;

grant select on public.texo_workspace_members to authenticated;
grant select, insert, update on public.texo_cloud_snapshots to authenticated;

-- Anonymous device sessions are used instead of email confirmation.
-- Enable Anonymous Sign-Ins in Supabase Authentication > Providers > Anonymous.
