-- Run once in Supabase: SQL Editor -> New query -> paste -> Run

create table public.profiles(
  id uuid primary key references auth.users(id) on delete cascade,
  email text, full_name text default '',
  role text not null default 'technician' check (role in ('admin','technician')),
  approved boolean not null default false,
  created_at timestamptz default now());

create table public.app_settings(
  id int primary key default 1 check (id=1),
  data jsonb not null default '{}',
  next_no int not null default 12160,
  suffix text not null default 'A');
insert into public.app_settings(id) values (1);

create table public.documents(
  id uuid primary key default gen_random_uuid(),
  no text not null unique,
  type int not null default 0,
  ext text, -- external reference, e.g. CRM customer id
  client text default '', doc_date date, total numeric default 0, tech text default '',
  data jsonb not null,
  created_by uuid default auth.uid() references auth.users(id),
  created_at timestamptz default now(),
  updated_at timestamptz default now());
create index on public.documents (lower(client));
create index on public.documents (updated_at desc);
create index on public.documents (ext);

create function public.is_approved() returns boolean language sql stable security definer set search_path=public as
$$ select coalesce((select approved from profiles where id=auth.uid()),false) $$;
create function public.is_admin() returns boolean language sql stable security definer set search_path=public as
$$ select coalesce((select approved and role='admin' from profiles where id=auth.uid()),false) $$;
create function public.my_role() returns text language sql stable security definer set search_path=public as
$$ select role from profiles where id=auth.uid() $$;

-- first registered user = approved admin; everyone else waits for approval
create function public.handle_new_user() returns trigger language plpgsql security definer set search_path=public as $$
declare first_user boolean := not exists(select 1 from profiles);
begin
  insert into profiles(id,email,full_name,role,approved)
  values(new.id,new.email,coalesce(new.raw_user_meta_data->>'full_name',''),
         case when first_user then 'admin' else 'technician' end, first_user);
  return new;
end $$;
create trigger on_auth_user_created after insert on auth.users for each row execute function public.handle_new_user();

-- atomic document numbering
create function public.take_number() returns text language plpgsql security definer set search_path=public as $$
declare n int; s text;
begin
  if not is_approved() then raise exception 'not approved'; end if;
  update app_settings set next_no=next_no+1 where id=1 returning next_no-1, suffix into n,s;
  return n::text || case when coalesce(s,'')<>'' then ' '||s else '' end;
end $$;
revoke all on function public.take_number() from public, anon;
grant execute on function public.take_number() to authenticated;

create or replace function public.is_assigned(doc_tech text) returns boolean language sql stable security definer set search_path=public as
$$ select coalesce((select p.approved and btrim(coalesce(doc_tech,''))<>'' and lower(btrim(doc_tech)) in (lower(btrim(coalesce(p.full_name,''))), lower(btrim(coalesce(p.email,'')))) from profiles p where p.id=auth.uid()),false) $$;

alter table public.profiles enable row level security;
alter table public.app_settings enable row level security;
alter table public.documents enable row level security;

-- Administrators see and edit everything. A technician sees and edits only documents whose
-- "Technician" is that technician (matches his full name or email). The author does not matter.
create policy "docs read" on public.documents for select to authenticated using (is_admin() or is_assigned(tech));
create policy "docs insert" on public.documents for insert to authenticated
  with check (is_admin() or (is_approved() and created_by=auth.uid() and is_assigned(tech)));
create policy "docs update" on public.documents for update to authenticated
  using (is_admin() or is_assigned(tech)) with check (is_admin() or is_assigned(tech));

create policy "profiles read" on public.profiles for select to authenticated using (id=auth.uid() or is_approved());
create policy "profiles own update" on public.profiles for update to authenticated
  using (id=auth.uid()) with check (id=auth.uid() and role=my_role() and approved=is_approved());
create policy "profiles admin update" on public.profiles for update to authenticated using (is_admin()) with check (is_admin());

create policy "settings read" on public.app_settings for select to authenticated using (is_approved());
create policy "settings admin update" on public.app_settings for update to authenticated using (is_admin()) with check (is_admin());

create policy "docs delete (admin)" on public.documents for delete to authenticated using (is_admin());

-- site photos (stored in the database, one row per photo)
create table if not exists public.document_photos(
  id uuid primary key default gen_random_uuid(),
  document_id uuid not null references public.documents(id) on delete cascade,
  pos int not null default 0,
  cap text default '',
  img text not null,            -- compressed JPEG as a data URL
  created_at timestamptz default now());
create index if not exists document_photos_doc_idx on public.document_photos (document_id, pos);
alter table public.document_photos enable row level security;
-- a photo is accessible exactly when its document is accessible (documents policies apply inside the subquery)
drop policy if exists "photos read" on public.document_photos;
drop policy if exists "photos insert" on public.document_photos;
drop policy if exists "photos update" on public.document_photos;
drop policy if exists "photos delete" on public.document_photos;
create policy "photos read" on public.document_photos for select to authenticated using (exists (select 1 from public.documents d where d.id=document_id));
create policy "photos insert" on public.document_photos for insert to authenticated with check (exists (select 1 from public.documents d where d.id=document_id));
create policy "photos update" on public.document_photos for update to authenticated using (exists (select 1 from public.documents d where d.id=document_id)) with check (exists (select 1 from public.documents d where d.id=document_id));
create policy "photos delete" on public.document_photos for delete to authenticated using (exists (select 1 from public.documents d where d.id=document_id));
