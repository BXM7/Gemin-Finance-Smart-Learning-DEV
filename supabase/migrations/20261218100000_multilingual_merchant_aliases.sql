-- Smart Learning DEV: explicitly confirmed multilingual merchant aliases.
-- An alias resolves to an existing canonical Merchant Memory; it never creates or changes memory.

create table if not exists public.gemin_merchant_aliases (
  alias_id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references auth.users(id) on delete cascade,
  alias_key text not null,
  alias_name text not null,
  canonical_merchant_key text not null,
  flow_type text not null check (flow_type in ('INCOME','EXPENSE')),
  created_at timestamptz not null default now(),
  created_by uuid not null references auth.users(id),
  constraint gemin_merchant_aliases_owner_alias_flow_uq unique (owner_id, alias_key, flow_type),
  constraint gemin_merchant_aliases_not_self check (alias_key <> canonical_merchant_key)
);

create index if not exists gemin_merchant_aliases_canonical_idx
  on public.gemin_merchant_aliases(owner_id, canonical_merchant_key, flow_type);

alter table public.gemin_merchant_aliases enable row level security;
drop policy if exists "Owner can read own merchant aliases" on public.gemin_merchant_aliases;
create policy "Owner can read own merchant aliases"
  on public.gemin_merchant_aliases for select to authenticated
  using ((select auth.uid()) = owner_id);

revoke all on table public.gemin_merchant_aliases from anon, authenticated;
grant select on table public.gemin_merchant_aliases to authenticated;

create or replace function public.gemin_link_merchant_alias(
  p_owner_id uuid,
  p_raw_alias text,
  p_canonical_merchant_key text,
  p_flow_type text
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_match text[];
  v_alias text;
  v_candidate text;
  v_alias_key text;
  v_canonical public.gemin_merchant_memory%rowtype;
  v_existing public.gemin_merchant_aliases%rowtype;
begin
  if auth.uid() is null or auth.uid() <> p_owner_id then
    raise exception 'owner_mismatch' using errcode = '42501';
  end if;

  if upper(coalesce(p_flow_type,'')) not in ('INCOME','EXPENSE') then
    raise exception 'invalid_flow_type' using errcode = '22023';
  end if;

  v_match := regexp_match(coalesce(p_raw_alias,''), 'Merchant( reference)?[[:space:]]*:[[:space:]]*([^' || chr(10) || chr(13) || ']+)', 'i');
  v_alias := nullif(btrim(v_match[2]), '');
  if v_alias is null then
    return jsonb_build_object('success',false,'reason','merchant_not_found');
  end if;

  v_alias := left(normalize(regexp_replace(v_alias,'[[:space:]]+',' ','g'), NFC),360);
  v_candidate := lower(normalize(v_alias,NFC));
  if v_candidate ~ '^(https?://|www[.]|[^[:space:]/]+[.](com|net|org|co)([.][a-z]{2})?([/?#]|$))' then
    v_candidate := regexp_replace(v_candidate,'^https?://(www[.])?','');
    v_candidate := regexp_replace(v_candidate,'^www[.]','');
    v_candidate := regexp_replace(v_candidate,'[/ ?#].*$','');
    v_candidate := regexp_replace(v_candidate,'[.](com|net|org|co)([.][a-z]{2})?$','');
  end if;
  v_alias_key := lower(regexp_replace(normalize(v_candidate,NFC),'[[:space:][:punct:]]+','','g'));

  if length(v_alias_key) < 2 then
    return jsonb_build_object('success',false,'reason','merchant_key_too_short');
  end if;

  if v_alias_key = lower(trim(p_canonical_merchant_key)) then
    return jsonb_build_object('success',false,'reason','alias_is_canonical_name');
  end if;

  select * into v_canonical
    from public.gemin_merchant_memory
   where owner_id=p_owner_id
     and merchant_key=trim(p_canonical_merchant_key)
     and flow_type=upper(p_flow_type)
   order by created_at asc, first_confirmed_at asc
   limit 1;
  if not found then
    return jsonb_build_object('success',false,'reason','canonical_merchant_not_found');
  end if;

  if exists (
    select 1 from public.gemin_merchant_memory
     where owner_id=p_owner_id and merchant_key=v_alias_key
       and flow_type=upper(p_flow_type)
  ) then
    return jsonb_build_object('success',false,'reason','alias_is_an_existing_merchant');
  end if;

  select * into v_existing
    from public.gemin_merchant_aliases
   where owner_id=p_owner_id and alias_key=v_alias_key and flow_type=upper(p_flow_type);

  if found then
    if v_existing.canonical_merchant_key <> v_canonical.merchant_key then
      return jsonb_build_object('success',false,'reason','alias_already_linked_elsewhere',
        'existing_canonical_merchant_key',v_existing.canonical_merchant_key);
    end if;
    return jsonb_build_object('success',true,'already_linked',true,
      'alias_name',v_existing.alias_name,'alias_key',v_existing.alias_key,
      'canonical_merchant_name',v_canonical.merchant_name,
      'canonical_merchant_key',v_canonical.merchant_key,
      'category_id',v_canonical.category_id,'flow_type',v_canonical.flow_type);
  end if;

  insert into public.gemin_merchant_aliases(
    owner_id,alias_key,alias_name,canonical_merchant_key,flow_type,created_by
  ) values (
    p_owner_id,v_alias_key,v_alias,v_canonical.merchant_key,v_canonical.flow_type,p_owner_id
  );

  return jsonb_build_object('success',true,'already_linked',false,
    'alias_name',v_alias,'alias_key',v_alias_key,
    'canonical_merchant_name',v_canonical.merchant_name,
    'canonical_merchant_key',v_canonical.merchant_key,
    'category_id',v_canonical.category_id,'flow_type',v_canonical.flow_type);
end;
$function$;

revoke all on function public.gemin_link_merchant_alias(uuid,text,text,text) from public, anon;
grant execute on function public.gemin_link_merchant_alias(uuid,text,text,text) to authenticated;

create or replace function public.gemin_lookup_merchant_category(
  p_owner_id uuid,
  p_raw_notification text
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_match text[];
  v_merchant text;
  v_key text;
  v_candidate text;
  v_memory public.gemin_merchant_memory%rowtype;
  v_alias public.gemin_merchant_aliases%rowtype;
  v_terminal text;
  v_terminals jsonb := '[]'::jsonb;
  v_matched_alias boolean := false;
begin
  if p_owner_id is null then
    return jsonb_build_object('found',false,'reason','missing_owner');
  end if;
  if auth.uid() is null or auth.uid() <> p_owner_id then
    raise exception 'owner_mismatch' using errcode = '42501';
  end if;

  v_match := regexp_match(coalesce(p_raw_notification,''),'Merchant( reference)?[[:space:]]*:[[:space:]]*([^' || chr(10) || chr(13) || ']+)','i');
  v_merchant := nullif(btrim(v_match[2]),'');
  if v_merchant is null then
    return jsonb_build_object('found',false,'reason','merchant_not_found');
  end if;

  v_merchant := left(normalize(regexp_replace(v_merchant,'[[:space:]]+',' ','g'),NFC),360);
  v_candidate := lower(normalize(v_merchant,NFC));
  if v_candidate ~ '^(https?://|www[.]|[^[:space:]/]+[.](com|net|org|co)([.][a-z]{2})?([/?#]|$))' then
    v_candidate := regexp_replace(v_candidate,'^https?://(www[.])?','');
    v_candidate := regexp_replace(v_candidate,'^www[.]','');
    v_candidate := regexp_replace(v_candidate,'[/ ?#].*$','');
    v_candidate := regexp_replace(v_candidate,'[.](com|net|org|co)([.][a-z]{2})?$','');
  end if;
  v_key := lower(regexp_replace(normalize(v_candidate,NFC),'[[:space:][:punct:]]+','','g'));

  select * into v_memory
    from public.gemin_merchant_memory
   where owner_id=p_owner_id and merchant_key=v_key
   order by created_at asc, first_confirmed_at asc
   limit 1;

  if not found then
    select * into v_alias
      from public.gemin_merchant_aliases
     where owner_id=p_owner_id and alias_key=v_key
     order by created_at asc limit 1;
    if found then
      select * into v_memory
        from public.gemin_merchant_memory
       where owner_id=p_owner_id
         and merchant_key=v_alias.canonical_merchant_key
         and flow_type=v_alias.flow_type
       order by created_at asc, first_confirmed_at asc
       limit 1;
      v_matched_alias := found;
    end if;
  end if;

  if v_memory.memory_id is null then
    return jsonb_build_object('found',false,'merchant',v_merchant,'merchant_key',v_key,'reason','merchant_not_learned');
  end if;

  v_match := regexp_match(coalesce(p_raw_notification,''),'Terminal[[:space:]]*ID[[:space:]]*[:：]?[[:space:]]*([A-Za-z0-9-]+)','i');
  v_terminal := nullif(btrim(v_match[1]),'');

  select coalesce(jsonb_agg(jsonb_build_object(
    'terminal_id',terminal_id,
    'notification_count',notification_count,
    'first_seen_at',first_seen_at,
    'last_seen_at',last_seen_at
  ) order by last_seen_at desc),'[]'::jsonb)
    into v_terminals
    from public.gemin_merchant_terminal_history
   where owner_id=p_owner_id and merchant_key=v_memory.merchant_key;

  return jsonb_build_object(
    'found',true,
    'merchant',v_memory.merchant_name,
    'matched_input',v_merchant,
    'merchant_key',v_memory.merchant_key,
    'matched_alias',v_matched_alias,
    'alias_key',case when v_matched_alias then v_key else null end,
    'category_id',v_memory.category_id,
    'flow_type',v_memory.flow_type,
    'confirmation_count',v_memory.confirmation_count,
    'terminal_id',v_terminal,
    'terminal_known',case when v_terminal is null then null else exists(
      select 1 from public.gemin_merchant_terminal_history
       where owner_id=p_owner_id and merchant_key=v_memory.merchant_key and terminal_id=v_terminal
    ) end,
    'terminal_history',v_terminals
  );
end;
$function$;

revoke all on function public.gemin_lookup_merchant_category(uuid,text) from public, anon;
grant execute on function public.gemin_lookup_merchant_category(uuid,text) to authenticated;
