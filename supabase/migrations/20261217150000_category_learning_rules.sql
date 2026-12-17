-- Smart Learning DEV: policy layer for repeated category corrections.
-- Feedback remains an audit trail; this policy never mutates canonical merchant memory.

create table if not exists public.gemin_category_rules (
  owner_id uuid primary key references auth.users(id) on delete cascade,
  enabled boolean not null default true,
  correction_min_count integer not null default 2
    check (correction_min_count >= 2),
  correction_min_share numeric(5,4) not null default 0.7000
    check (correction_min_share >= 0.5000 and correction_min_share <= 1.0000),
  correction_auto_apply boolean not null default false,
  updated_at timestamptz not null default now()
);

alter table public.gemin_category_rules enable row level security;

drop policy if exists "Owner can read own category learning rules" on public.gemin_category_rules;
create policy "Owner can read own category learning rules"
  on public.gemin_category_rules
  for select
  to authenticated
  using ((select auth.uid()) = owner_id);

revoke all on table public.gemin_category_rules from anon, authenticated;
grant select on table public.gemin_category_rules to authenticated;

insert into public.gemin_category_rules (
  owner_id, enabled, correction_min_count, correction_min_share, correction_auto_apply
) values (
  '4b1d3ff6-dd9b-4e08-856a-c49d76c7dd7d', true, 2, 0.7000, false
)
on conflict (owner_id) do nothing;

create or replace function public.gemin_evaluate_category_learning_rule(
  p_owner_id uuid,
  p_merchant_key text
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_memory public.gemin_merchant_memory%rowtype;
  v_enabled boolean := true;
  v_min_count integer := 2;
  v_min_share numeric := 0.7000;
  v_auto_apply boolean := false;
  v_total integer := 0;
  v_top_count integer := 0;
  v_top_ties integer := 0;
  v_candidate text;
  v_share numeric := 0;
  v_candidate_name text;
begin
  if auth.uid() is null or auth.uid() <> p_owner_id then
    raise exception 'owner_mismatch' using errcode = '42501';
  end if;

  if coalesce(trim(p_merchant_key), '') = '' then
    raise exception 'missing_merchant_key' using errcode = '22023';
  end if;

  select * into v_memory
    from public.gemin_merchant_memory
   where owner_id = p_owner_id
     and merchant_key = trim(p_merchant_key)
   order by created_at asc, first_confirmed_at asc
   limit 1;

  if not found then
    return jsonb_build_object(
      'evaluated', true, 'status', 'merchant_memory_not_found',
      'merchant_key', trim(p_merchant_key), 'rule_applied', false
    );
  end if;

  select enabled, correction_min_count, correction_min_share, correction_auto_apply
    into v_enabled, v_min_count, v_min_share, v_auto_apply
    from public.gemin_category_rules
   where owner_id = p_owner_id;

  if not found then
    v_enabled := true;
    v_min_count := 2;
    v_min_share := 0.7000;
    v_auto_apply := false;
  end if;

  if not v_enabled then
    return jsonb_build_object(
      'evaluated', true, 'status', 'rules_disabled',
      'merchant_key', v_memory.merchant_key, 'canonical_category_id', v_memory.category_id,
      'rule_applied', false, 'auto_apply', false
    );
  end if;

  select count(*)::integer
    into v_total
    from public.gemin_merchant_category_feedback
   where owner_id = p_owner_id
     and merchant_key = v_memory.merchant_key
     and flow_type = v_memory.flow_type
     and suggested_category_id = v_memory.category_id;

  if v_total = 0 then
    return jsonb_build_object(
      'evaluated', true, 'status', 'no_feedback',
      'merchant_key', v_memory.merchant_key,
      'canonical_category_id', v_memory.category_id,
      'feedback_count', 0, 'rule_applied', false, 'auto_apply', false
    );
  end if;

  with candidate_counts as (
    select f.corrected_category_id, count(*)::integer as correction_count
      from public.gemin_merchant_category_feedback f
      join public.categories c
        on c.owner_id = f.owner_id
       and c.category_id = f.corrected_category_id
       and c.status = 'ACTIVE'
       and c.is_active = 1
       and c.flow_type = v_memory.flow_type
     where f.owner_id = p_owner_id
       and f.merchant_key = v_memory.merchant_key
       and f.flow_type = v_memory.flow_type
       and f.suggested_category_id = v_memory.category_id
     group by f.corrected_category_id
  ),
  ranked as (
    select corrected_category_id, correction_count,
           dense_rank() over (order by correction_count desc) as rank_no
      from candidate_counts
  )
  select max(corrected_category_id) filter (where rank_no = 1),
         max(correction_count) filter (where rank_no = 1),
         count(*) filter (where rank_no = 1)::integer
    into v_candidate, v_top_count, v_top_ties
    from ranked;

  if v_top_ties > 1 then
    return jsonb_build_object(
      'evaluated', true, 'status', 'conflicting_feedback',
      'merchant_key', v_memory.merchant_key,
      'canonical_category_id', v_memory.category_id,
      'feedback_count', v_total, 'top_correction_count', v_top_count,
      'rule_applied', false, 'auto_apply', false
    );
  end if;

  v_share := coalesce(v_top_count::numeric / nullif(v_total, 0), 0);

  select category_name into v_candidate_name
    from public.categories
   where owner_id = p_owner_id
     and category_id = v_candidate
     and status = 'ACTIVE'
     and is_active = 1
     and flow_type = v_memory.flow_type;

  if v_candidate is null or v_top_count < v_min_count or v_share < v_min_share then
    return jsonb_build_object(
      'evaluated', true, 'status', 'insufficient_feedback',
      'merchant_key', v_memory.merchant_key,
      'canonical_category_id', v_memory.category_id,
      'feedback_count', v_total,
      'top_correction_count', coalesce(v_top_count, 0),
      'top_correction_share', round(v_share, 4),
      'required_count', v_min_count,
      'required_share', v_min_share,
      'rule_applied', false, 'auto_apply', false
    );
  end if;

  return jsonb_build_object(
    'evaluated', true, 'status', 'correction_pattern_ready',
    'merchant_key', v_memory.merchant_key,
    'flow_type', v_memory.flow_type,
    'canonical_category_id', v_memory.category_id,
    'candidate_category_id', v_candidate,
    'candidate_category_name', v_candidate_name,
    'feedback_count', v_total,
    'matching_correction_count', v_top_count,
    'matching_correction_share', round(v_share, 4),
    'required_count', v_min_count,
    'required_share', v_min_share,
    'rule_applied', false,
    'auto_apply', false,
    'merchant_memory_changed', false
  );
end;
$function$;

revoke all on function public.gemin_evaluate_category_learning_rule(uuid, text) from public, anon;
grant execute on function public.gemin_evaluate_category_learning_rule(uuid, text) to authenticated;
