-- Отара: учёт стада, расходов и вложений.
-- Таблицы закрыты полностью; страница работает только через функции ниже.
-- Каждый человек входит по своему коду. Менять данные может только role = 'admin'.
--
-- После установки создать администратора (код покажется один раз):
--   select public.otara_new_admin('Имя');

create table public.otara_access (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(trim(name)) between 1 and 60),
  role text not null check (role in ('admin', 'viewer')),
  code_hash text not null unique,
  created_at timestamptz not null default now()
);

create table public.otara_records (
  id uuid primary key,
  kind text not null check (kind in ('animal', 'purchase', 'expense', 'invest', 'partner', 'settings')),
  data jsonb not null check (jsonb_typeof(data) = 'object'),
  photo text,                      -- большое фото, отдаётся отдельно
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz           -- удалённое не стирается
);

-- номер не может повторяться у двух животных, которые сейчас в стаде
create unique index otara_num_unique on public.otara_records (lower(data->>'num'))
  where kind = 'animal' and deleted_at is null and data->>'status' = 'in';
create unique index otara_one_settings on public.otara_records (kind) where kind = 'settings';

alter table public.otara_access enable row level security;
alter table public.otara_records enable row level security;
revoke all on public.otara_access, public.otara_records from public, anon, authenticated;

create function public.otara_hash(p_code text) returns text
language sql immutable set search_path = '' as $$
  select encode(sha256(convert_to(upper(regexp_replace(coalesce(p_code, ''), '[^0-9A-Za-z]', '', 'g')), 'UTF8')), 'hex')
$$;

create function public.otara_issue(p_name text, p_role text) returns text
language plpgsql security definer set search_path = '' as $$
declare c text := upper(left(replace(gen_random_uuid()::text, '-', ''), 12));
begin
  insert into public.otara_access (name, role, code_hash) values (trim(p_name), p_role, public.otara_hash(c));
  return substr(c, 1, 4) || '-' || substr(c, 5, 4) || '-' || substr(c, 9, 4);
end $$;

create function public.otara_new_admin(p_name text) returns text
language sql security definer set search_path = '' as $$ select public.otara_issue(p_name, 'admin') $$;

create function public.otara_check(p_code text, p_admin boolean) returns public.otara_access
language plpgsql stable security definer set search_path = '' as $$
declare a public.otara_access;
begin
  select * into a from public.otara_access where code_hash = public.otara_hash(p_code);
  if a.id is null then raise exception 'otara:denied'; end if;
  if p_admin and a.role <> 'admin' then raise exception 'otara:readonly'; end if;
  return a;
end $$;

create function public.otara_load(p_code text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare a public.otara_access := public.otara_check(p_code, false);
begin
  return jsonb_build_object(
    'me', jsonb_build_object('name', a.name, 'role', a.role),
    'records', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'kind', r.kind, 'data', r.data,
        'photo', r.photo is not null, 'at', r.created_at, 'upd', r.updated_at) order by r.created_at)
      from public.otara_records r where r.deleted_at is null), '[]'::jsonb),
    'people', case when a.role = 'admin' then (select jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'role', p.role)
      order by p.created_at) from public.otara_access p) else '[]'::jsonb end);
end $$;

create function public.otara_photo(p_code text, p_id uuid) returns text
language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.otara_check(p_code, false);
  return (select photo from public.otara_records where id = p_id and deleted_at is null);
end $$;

create function public.otara_save(p_code text, p_id uuid, p_kind text, p_data jsonb, p_photo text default null) returns void
language plpgsql security definer set search_path = '' as $$
declare
  jpg constant text := '^data:image/jpeg;base64,[A-Za-z0-9+/=]+$';
  money constant text := '^[0-9]{1,12}$';
  day constant text := '^[0-9]{4}-[0-9]{2}-[0-9]{2}$';
  ok boolean;
begin
  perform public.otara_check(p_code, true);
  ok := p_id is not null and jsonb_typeof(p_data) = 'object' and length(p_data::text) < 80000
    and coalesce(length(p_photo), 0) < 1500000 and coalesce(p_photo ~ jpg, true);
  if ok then
    ok := case p_kind
      when 'animal' then p_data->>'type' in ('ram', 'ewe', 'lamb')
        and length(trim(coalesce(p_data->>'num', '-'))) between 1 and 20
        and p_data->>'status' in ('in', 'sold', 'slaughtered', 'died')
        and coalesce(p_data->>'price', '0') ~ money
        and coalesce(p_data->>'date', '2000-01-01') ~ day
        and coalesce(p_data->>'thumb' ~ jpg, true)
        and (p_data->>'status' = 'in' or p_data->>'outDate' ~ day)
        and (p_data->>'status' <> 'sold' or p_data->>'outPrice' ~ money)
        and (p_data->>'status' <> 'slaughtered' or p_data->>'why' in ('ehson', 'self'))
        and (p_data->>'lot' is null or exists (select 1 from public.otara_records r
             where r.kind = 'purchase' and r.deleted_at is null and r.id::text = p_data->>'lot'))
      when 'purchase' then p_data->>'sum' ~ money and p_data->>'date' ~ day
      when 'expense' then length(trim(p_data->>'what')) between 1 and 200
        and p_data->>'sum' ~ money and p_data->>'date' ~ day
      when 'invest' then p_data->>'sum' ~ money and p_data->>'date' ~ day
        and exists (select 1 from public.otara_records r
                    where r.kind = 'partner' and r.deleted_at is null and r.id::text = p_data->>'partner')
      when 'partner' then length(trim(p_data->>'name')) between 1 and 60
      when 'settings' then length(coalesce(p_data->>'title', '')) <= 30
      else false end;
  end if;
  ok := ok and coalesce(jsonb_typeof(p_data->'payers') = 'array', true);
  if ok is not true then raise exception 'otara:bad'; end if;

  insert into public.otara_records as r (id, kind, data, photo) values (p_id, p_kind, p_data, p_photo)
  on conflict (id) do update set data = excluded.data, photo = coalesce(excluded.photo, r.photo), updated_at = now()
    where r.kind = excluded.kind and r.deleted_at is null;
  if not found then raise exception 'otara:gone'; end if;
exception when unique_violation then
  raise exception 'otara:num_taken';
end $$;

-- несколько записей сразу: или сохраняются все, или ни одной
create function public.otara_save_many(p_code text, p_rows jsonb) returns void
language plpgsql security definer set search_path = '' as $$
declare x jsonb;
begin
  perform public.otara_check(p_code, true);
  if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 200 then raise exception 'otara:bad'; end if;
  for x in select v from jsonb_array_elements(p_rows) with ordinality as e(v, n) order by n loop
    perform public.otara_save(p_code, (x->>'id')::uuid, x->>'kind', x->'data');
  end loop;
end $$;

create function public.otara_delete(p_code text, p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.otara_check(p_code, true);
  if exists (select 1 from public.otara_records where kind = 'invest' and deleted_at is null and data->>'partner' = p_id::text) then
    raise exception 'otara:partner_used';
  end if;
  update public.otara_records set deleted_at = now()
    where kind <> 'settings' and deleted_at is null
      and (id = p_id or (kind = 'animal' and data->>'lot' = p_id::text));  -- покупка удаляется вместе со своими животными
end $$;

create function public.otara_add_viewer(p_code text, p_name text) returns text
language plpgsql security definer set search_path = '' as $$
begin
  perform public.otara_check(p_code, true);
  if length(trim(coalesce(p_name, ''))) not between 1 and 60 then raise exception 'otara:bad'; end if;
  return public.otara_issue(p_name, 'viewer');
end $$;

create function public.otara_remove_viewer(p_code text, p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform public.otara_check(p_code, true);
  delete from public.otara_access where id = p_id and role = 'viewer';
end $$;

revoke all on function public.otara_hash(text), public.otara_issue(text, text), public.otara_new_admin(text),
  public.otara_check(text, boolean), public.otara_load(text), public.otara_photo(text, uuid),
  public.otara_save(text, uuid, text, jsonb, text), public.otara_save_many(text, jsonb), public.otara_delete(text, uuid),
  public.otara_add_viewer(text, text), public.otara_remove_viewer(text, uuid) from public, anon, authenticated;
grant execute on function public.otara_load(text), public.otara_photo(text, uuid),
  public.otara_save(text, uuid, text, jsonb, text), public.otara_save_many(text, jsonb), public.otara_delete(text, uuid),
  public.otara_add_viewer(text, text), public.otara_remove_viewer(text, uuid) to anon, authenticated;

insert into public.otara_records (id, kind, data, created_at)
select gen_random_uuid(), 'partner', jsonb_build_object('name', 'Sherik ' || n), now() + n * interval '1 ms'
from generate_series(1, 3) n;
