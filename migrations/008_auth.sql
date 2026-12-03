-- 008：Email 登入、顯示名稱、認領舊名字、只有登入的人能寫入
-- 1) 每個登入帳號一個顯示名稱
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  name text unique not null check (length(trim(name)) between 1 and 20),
  is_admin boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.profiles enable row level security;
drop policy if exists "profiles read" on public.profiles;
create policy "profiles read" on public.profiles for select to anon, authenticated using (true);
grant select on public.profiles to anon, authenticated;

create or replace function public.my_name() returns text
language sql stable security definer set search_path = public as $$
  select name from profiles where id = auth.uid();
$$;
create or replace function public.i_am_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select is_admin from profiles where id = auth.uid()), false);
$$;

-- 已經被用過的舊名字（不能直接取，要認領）
create or replace function public.used_names() returns table(name text)
language sql stable security definer set search_path = public as $$
  select distinct n from (
    select who as n from credits union select created_by from songs union select updated_by from songs
  ) x where coalesce(trim(n),'') <> '' and n not in ('自動扒和弦','自動建歌')
    and n not in (select p.name from profiles p);
$$;

-- 第一次登入：取一個新名字（不能和舊名字或別人重複）
create or replace function public.set_my_name(p_name text) returns text
language plpgsql security definer set search_path = public as $$
declare n text := trim(p_name);
begin
  if auth.uid() is null then return '請先登入'; end if;
  if n = '' or length(n) > 20 then return '名字要 1～20 個字'; end if;
  if exists (select 1 from profiles where name = n and id <> auth.uid()) then return '這個名字已經有人用了'; end if;
  if exists (select 1 from used_names() u where u.name = n) then return '這是舊名字，請用「認領舊名字」'; end if;
  insert into profiles (id, name) values (auth.uid(), n)
    on conflict (id) do update set name = excluded.name;
  return 'ok';
end $$;

-- 2) 認領舊名字：送出申請，管理員核准後名字改成舊名字，舊的分數與署名自動接上
create table if not exists public.name_claims (
  id bigserial primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  old_name text not null,
  status text not null default 'pending',  -- pending／approved／rejected
  at timestamptz not null default now()
);
alter table public.name_claims enable row level security;
drop policy if exists "claims read" on public.name_claims;
create policy "claims read" on public.name_claims for select to authenticated using (user_id = auth.uid() or public.i_am_admin());
grant select on public.name_claims to authenticated;

create or replace function public.claim_name(p_old text) returns text
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return '請先登入'; end if;
  if not exists (select 1 from used_names() u where u.name = trim(p_old)) then return '找不到這個舊名字，或已經被認領'; end if;
  if exists (select 1 from name_claims where user_id = auth.uid() and status = 'pending') then return '你已經有一個申請在等核准'; end if;
  insert into name_claims (user_id, old_name) values (auth.uid(), trim(p_old));
  return 'ok';
end $$;

create or replace function public.decide_claim(p_id bigint, p_ok boolean) returns text
language plpgsql security definer set search_path = public as $$
declare c name_claims%rowtype;
begin
  if not i_am_admin() then return '只有管理員可以核准'; end if;
  select * into c from name_claims where id = p_id and status = 'pending';
  if not found then return '找不到這個申請'; end if;
  if p_ok then
    if exists (select 1 from profiles where name = c.old_name) then return '這個名字已經被別人用了'; end if;
    insert into profiles (id, name) values (c.user_id, c.old_name)
      on conflict (id) do update set name = excluded.name;
  end if;
  update name_claims set status = case when p_ok then 'approved' else 'rejected' end where id = p_id;
  return 'ok';
end $$;

-- 3) 只有登入、而且有名字的人能寫入；署名由資料庫自動填，不能冒名
create or replace function public.stamp_editor() returns trigger
language plpgsql security definer set search_path = public as $$
declare n text := my_name();
begin
  if n is null then raise exception '請先登入並設定名字'; end if;
  if tg_op = 'INSERT' and tg_table_name = 'songs' then new.created_by := n; end if;
  new.updated_by := n;
  return new;
end $$;
drop trigger if exists songs_stamp on public.songs;
create trigger songs_stamp before insert or update on public.songs for each row execute function public.stamp_editor();
drop trigger if exists setlists_stamp on public.setlists;
create trigger setlists_stamp before insert or update on public.setlists for each row execute function public.stamp_editor();

drop policy if exists "band insert" on public.songs;
drop policy if exists "band update" on public.songs;
drop policy if exists "band delete" on public.songs;
create policy "band insert" on public.songs for insert to authenticated with check (public.my_name() is not null);
create policy "band update" on public.songs for update to authenticated using (true) with check (public.my_name() is not null);
create policy "band delete" on public.songs for delete to authenticated using (public.my_name() is not null);
revoke insert, update, delete on public.songs from anon;

drop policy if exists "open all setlists" on public.setlists;
drop policy if exists "setlists read" on public.setlists;
drop policy if exists "setlists write" on public.setlists;
create policy "setlists read" on public.setlists for select to anon, authenticated using (true);
create policy "setlists write" on public.setlists for all to authenticated using (public.my_name() is not null) with check (public.my_name() is not null);
revoke insert, update, delete on public.setlists from anon;

drop policy if exists "demos upload" on storage.objects;
drop policy if exists "demos delete" on storage.objects;
create policy "demos upload" on storage.objects for insert to authenticated with check (bucket_id = 'demos' and public.my_name() is not null);
create policy "demos delete" on storage.objects for delete to authenticated using (bucket_id = 'demos' and public.my_name() is not null);

do $$ begin
  if to_regclass('public.import_batches') is not null then
    execute 'alter table public.import_batches enable row level security';
    execute 'drop policy if exists "batches read" on public.import_batches';
    execute 'drop policy if exists "batches write" on public.import_batches';
    execute 'create policy "batches read" on public.import_batches for select to anon, authenticated using (true)';
    execute 'create policy "batches write" on public.import_batches for all to authenticated using (public.my_name() is not null) with check (public.my_name() is not null)';
    execute 'revoke insert, update, delete on public.import_batches from anon';
  end if;
end $$;

-- 4) 積分相關函式改用登入身分，不再相信網頁傳來的名字
create or replace function public.verify_song(p_song uuid, p_who text) returns text
language plpgsql security definer set search_path = public as $$
declare s songs%rowtype; me text := my_name();
begin
  if me is null then return '請先登入'; end if;
  select * into s from songs where id = p_song;
  if not found then return '找不到這首歌'; end if;
  if score_of(me) < 30 then return '需要 30 分才能確認校對'; end if;
  if s.updated_by = me then return '最後修改的人是你，請別人來確認'; end if;
  if s.status = 'verified' then return '已經確認過了'; end if;
  update songs set status = 'verified', verified_by = me where id = p_song;
  insert into credits (who, pts, reason, song_id, artist) values (me, 5, 'verify', p_song, s.artist);
  return 'ok';
end $$;

create or replace function public.request_song(p_title text, p_artist text, p_who text) returns text
language plpgsql security definer set search_path = public as $$
declare r song_requests%rowtype; sid uuid; me text := my_name();
begin
  if me is null then return '請先登入'; end if;
  if coalesce(trim(p_title),'') = '' then return '請填歌名'; end if;
  select * into r from song_requests where not done and lower(title) = lower(trim(p_title))
    and (lower(artist) = lower(trim(coalesce(p_artist,''))) or trim(coalesce(p_artist,'')) = '' or artist = '') limit 1;
  if not found then
    select id into sid from songs where lower(title) = lower(trim(p_title)) limit 1;
    insert into song_requests (title, artist, who, votes, song_id) values (trim(p_title), trim(coalesce(p_artist,'')), me, 0, sid) returning * into r;
  end if;
  if exists (select 1 from wish_votes where req_id = r.id and who = me) then return '你已經許願過這首了'; end if;
  insert into wish_votes (req_id, who) values (r.id, me);
  update song_requests set votes = (select count(*) from wish_votes where req_id = r.id) where id = r.id;
  return 'ok';
end $$;

create or replace function public.toggle_like(p_song uuid, p_who text) returns int
language plpgsql security definer set search_path = public as $$
declare ed text; me text := my_name();
begin
  if me is null then return -1; end if;
  select updated_by into ed from songs where id = p_song;
  if exists (select 1 from song_likes where song_id = p_song and who = me) then
    delete from song_likes where song_id = p_song and who = me;
    delete from credits where id = (select id from credits where reason = 'like' and song_id = p_song and artist = me order by at desc limit 1);
  else
    insert into song_likes (song_id, who) values (p_song, me);
    if ed is not null and ed <> '' and ed <> me then
      insert into credits (who, pts, reason, song_id, artist) values (ed, 1, 'like', p_song, me);
    end if;
  end if;
  return (select count(*) from song_likes where song_id = p_song);
end $$;

grant execute on function public.my_name(), public.i_am_admin(), public.used_names(), public.set_my_name(text),
  public.claim_name(text), public.decide_claim(bigint, boolean) to anon, authenticated;

-- 5) 清掉清除自動和弦時誤算給 Jacky 的分數（改了之後歌裡沒有和弦的那些 +2）
delete from credits c where c.who = 'Jacky' and c.reason = 'edit'
  and exists (select 1 from songs s where s.id = c.song_id and coalesce(s.src,'') !~ '\[[A-G]');
