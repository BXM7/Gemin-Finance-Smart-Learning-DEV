-- DEV only: record category correction feedback without changing canonical merchant memory.
create table if not exists public.gemin_merchant_category_feedback (
  feedback_id uuid primary key default gen_random_uuid(),
  owner_id uuid not null,
  merchant_key text not null,
  suggested_category_id text not null,
  corrected_category_id text not null,
  flow_type text not null check (flow_type in ('INCOME','EXPENSE')),
  feedback_type text not null default 'CATEGORY_CORRECTION'
    check (feedback_type = 'CATEGORY_CORRECTION'),
  created_at timestamptz not null default now()
);

create index if not exists idx_gemin_category_feedback_owner_merchant_created
  on public.gemin_merchant_category_feedback (owner_id, merchant_key, created_at desc);

alter table public.gemin_merchant_category_feedback enable row level security;

drop policy if exists "Owner can read own merchant category feedback"
  on public.gemin_merchant_category_feedback;
create policy "Owner can read own merchant category feedback"
  on public.gemin_merchant_category_feedback
  for select to authenticated
  using ((select auth.uid()) = owner_id);

revoke all on public.gemin_merchant_category_feedback from anon, authenticated;
grant select on public.gemin_merchant_category_feedback to authenticated;

create or replace function public.gemin_record_category_correction(
  p_owner_id uuid,
  p_merchant_key text,
  p_suggested_category_id text,
  p_corrected_category_id text
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_memory public.gemin_merchant_memory%rowtype;
  v_suggested_flow text;
  v_corrected_flow text;
  v_feedback_id uuid;
begin
  if auth.uid() is null or auth.uid() <> p_owner_id then
    raise exception 'owner_mismatch' using errcode = '42501';
  end if;

  if coalesce(trim(p_merchant_key), '') = ''
     or coalesce(trim(p_suggested_category_id), '') = ''
     or coalesce(trim(p_corrected_category_id), '') = '' then
    raise exception 'missing_required_input' using errcode = '22023';
  end if;

  if p_suggested_category_id = p_corrected_category_id then
    raise exception 'correction_must_differ_from_suggestion' using errcode = '22023';
  end if;

  select *
    into v_memory
    from public.gemin_merchant_memory
   where owner_id = p_owner_id
     and merchant_key = p_merchant_key;

  if not found then
    raise exception 'merchant_memory_not_found' using errcode = 'P0002';
  end if;

  if v_memory.category_id <> p_suggested_category_id then
    raise exception 'suggestion_is_not_current_merchant_category' using errcode = '22023';
  end if;

  select flow_type
    into v_suggested_flow
    from public.categories
   where owner_id = p_owner_id
     and category_id = p_suggested_category_id
     and status = 'ACTIVE'
     and is_active = 1;

  select flow_type
    into v_corrected_flow
    from public.categories
   where owner_id = p_owner_id
     and category_id = p_corrected_category_id
     and status = 'ACTIVE'
     and is_active = 1;

  if v_suggested_flow is null or v_corrected_flow is null then
    raise exception 'category_not_active_or_not_owned' using errcode = '22023';
  end if;

  if v_suggested_flow <> v_memory.flow_type
     or v_corrected_flow <> v_memory.flow_type then
    raise exception 'category_flow_mismatch' using errcode = '22023';
  end if;

  insert into public.gemin_merchant_category_feedback (
    owner_id, merchant_key, suggested_category_id,
    corrected_category_id, flow_type
  )
  values (
    p_owner_id, p_merchant_key, p_suggested_category_id,
    p_corrected_category_id, v_memory.flow_type
  )
  returning feedback_id into v_feedback_id;

  return jsonb_build_object(
    'recorded', true,
    'feedback_id', v_feedback_id,
    'merchant_key', p_merchant_key,
    'suggested_category_id', p_suggested_category_id,
    'corrected_category_id', p_corrected_category_id,
    'flow_type', v_memory.flow_type,
    'merchant_memory_changed', false
  );
end;
$$;

revoke all on function public.gemin_record_category_correction(uuid, text, text, text)
  from public, anon;
grant execute on function public.gemin_record_category_correction(uuid, text, text, text)
  to authenticated, service_role;
