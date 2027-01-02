-- =====================================================================
--  UNION MEMBER APP — DATABASE SETUP
--  Paste this whole file into Supabase → SQL Editor → "Run".
--  Safe to run more than once.
--
--  What this creates:
--    • Member profiles with roles: member, board, admin
--    • Invite-code sign-up (only people with a valid code can join)
--    • Announcements (board/admin post, everyone reads)
--    • Secret-ballot voting (one vote per member, votes never linked to people)
--    • "Ask the Board" private conversations
--    • Community board (member posts appear only after admin approval)
--    • Documents library, board directory, push-notification subscriptions
--    • Audit log of every admin action
--    • Ask the Contract: AI answers from the CBA, HR Manual, KCSO policy, bylaws and seniority lists
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. TABLES
-- ---------------------------------------------------------------------

create table if not exists public.profiles (
  id            uuid primary key references auth.users(id) on delete cascade,
  full_name     text not null default '',
  badge_number  text,
  email         text,
  phone         text,
  role          text not null default 'member' check (role in ('member','board','admin')),
  title         text,                       -- e.g. "President", "Steward"
  active        boolean not null default true,
  created_at    timestamptz not null default now()
);

-- Preferred name ("Bob" for Robert). Shown in place of the legal first name.
alter table public.profiles add column if not exists preferred_name text;
do $$ begin
  alter table public.profiles add constraint preferred_name_len check (preferred_name is null or length(preferred_name) <= 60);
exception when duplicate_object then null; end $$;
create or replace function public.display_name(p_full text, p_pref text) returns text
language sql immutable as $$
  select case
    when nullif(trim(coalesce(p_pref, '')), '') is null then coalesce(p_full, '')
    when position(' ' in trim(p_pref)) > 0 then trim(p_pref)
    when position(' ' in trim(coalesce(p_full, ''))) > 0 then trim(p_pref) || substring(trim(p_full) from position(' ' in trim(p_full)))
    else trim(p_pref) end
$$;

alter table public.profiles add column if not exists seniority_date date;
alter table public.profiles add column if not exists seniority_check text;
alter table public.profiles add column if not exists seniority_list_date date;
alter table public.profiles add column if not exists seniority_list_name text;
alter table public.profiles add column if not exists dues_employee_id text;
alter table public.profiles add column if not exists dues_override boolean not null default false;

create table if not exists public.invite_codes (
  code          text primary key,
  full_name     text,
  badge_number  text,
  role          text not null default 'member' check (role in ('member','board','admin')),
  created_by    uuid references public.profiles(id) on delete set null,
  created_at    timestamptz not null default now(),
  expires_at    timestamptz,
  used_by       uuid references public.profiles(id) on delete set null,
  used_at       timestamptz,
  revoked       boolean not null default false
);

create table if not exists public.announcements (
  id          uuid primary key default gen_random_uuid(),
  title       text not null check (char_length(title) between 1 and 200),
  body        text not null check (char_length(body) between 1 and 20000),
  pinned      boolean not null default false,
  author_id   uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now()
);

create table if not exists public.polls (
  id               uuid primary key default gen_random_uuid(),
  title            text not null check (char_length(title) between 1 and 300),
  description      text not null default '',
  options          text[] not null check (array_length(options,1) between 2 and 10),
  opens_at         timestamptz not null default now(),
  closes_at        timestamptz not null,
  closed_early_at  timestamptz,
  created_by       uuid references public.profiles(id) on delete set null,
  created_at       timestamptz not null default now(),
  check (closes_at > opens_at)
);

-- WHO voted (one row per member per poll). Never stores the choice.
create table if not exists public.poll_voters (
  poll_id   uuid not null references public.polls(id) on delete cascade,
  -- "set null": if a member who voted is deleted, their line stays (as a former member),
  -- so past turnout numbers always match the ballots counted.
  user_id   uuid references public.profiles(id) on delete set null,
  receipt   text not null,
  constraint poll_voters_once unique (poll_id, user_id)
);
-- Upgrade older installs (which blocked deleting anyone who had voted).
do $$ begin
  if exists (select 1 from pg_constraint where conname = 'poll_voters_pkey') then
    alter table public.poll_voters drop constraint poll_voters_pkey;
  end if;
  if not exists (select 1 from pg_constraint where conname = 'poll_voters_once') then
    alter table public.poll_voters add constraint poll_voters_once unique (poll_id, user_id);
  end if;
  alter table public.poll_voters alter column user_id drop not null;
  alter table public.poll_voters drop constraint if exists poll_voters_user_id_fkey;
  alter table public.poll_voters add constraint poll_voters_user_id_fkey foreign key (user_id) references public.profiles(id) on delete set null;
end $$;

-- HOW MANY votes each option got. Never stores who.
create table if not exists public.poll_tallies (
  poll_id       uuid not null references public.polls(id) on delete cascade,
  option_index  int  not null,
  votes         int  not null default 0,
  primary key (poll_id, option_index)
);
-- Write-ins (election ballots): the last choice is "Write-in" and the member types a name.
-- Like poll_tallies, only a running count per name is kept, never who wrote it.
alter table public.polls add column if not exists allow_writein boolean not null default false;
create table if not exists public.poll_writein_tallies (
  poll_id   uuid not null references public.polls(id) on delete cascade,
  name_key  text not null,
  name      text not null check (length(name) between 2 and 80),
  votes     int  not null default 0,
  primary key (poll_id, name_key)
);
alter table public.poll_writein_tallies enable row level security;
-- No policies: write-in names come only from list_polls(), and only after voting closes.

create table if not exists public.threads (
  id                   uuid primary key default gen_random_uuid(),
  member_id            uuid not null references public.profiles(id) on delete cascade default auth.uid(),
  subject              text not null check (char_length(subject) between 1 and 200),
  status               text not null default 'open' check (status in ('open','closed')),
  created_at           timestamptz not null default now(),
  last_activity_at     timestamptz not null default now(),
  awaiting_board       boolean not null default true
);
alter table public.threads add column if not exists to_user uuid references public.profiles(id) on delete set null;
-- Sent to the executive board (President, Vice President, Secretary, Treasurer) instead of the whole board.
alter table public.threads add column if not exists to_exec boolean not null default false;

create table if not exists public.thread_messages (
  id          uuid primary key default gen_random_uuid(),
  thread_id   uuid not null references public.threads(id) on delete cascade,
  sender_id   uuid references public.profiles(id) on delete set null default auth.uid(),
  body        text not null check (char_length(body) between 1 and 10000),
  created_at  timestamptz not null default now()
);

create table if not exists public.posts (
  id             uuid primary key default gen_random_uuid(),
  author_id      uuid references public.profiles(id) on delete cascade default auth.uid(),
  parent_id      uuid references public.posts(id) on delete cascade,
  title          text,
  body           text not null check (char_length(body) between 1 and 10000),
  status         text not null default 'pending' check (status in ('pending','approved','rejected')),
  reject_reason  text,
  reviewed_by    uuid references public.profiles(id) on delete set null,
  reviewed_at    timestamptz,
  created_at     timestamptz not null default now()
);

create table if not exists public.documents (
  id          uuid primary key default gen_random_uuid(),
  title       text not null,
  category    text not null default 'General',
  file_path   text,     -- path inside the "documents" storage bucket
  url         text,     -- or an outside link
  created_by  uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now(),
  check (file_path is not null or url is not null)
);

create table if not exists public.board_directory (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,
  title       text not null,
  email       text,
  phone       text,
  sort_order  int not null default 100
);
-- Board directory entries can belong to a board member's own account, who
-- then keeps their own title, phone, contact email and note up to date.
alter table public.board_directory add column if not exists profile_id uuid unique references public.profiles(id) on delete cascade;
alter table public.board_directory add column if not exists invite_code text;  -- set while the invite is unused
alter table public.board_directory add column if not exists note text;
alter table public.board_directory alter column title drop not null;
alter table public.invite_codes add column if not exists email text;
alter table public.invite_codes add column if not exists title text;            -- board title set by an admin on the invite           -- where the invite was sent (admins only)

create table if not exists public.push_subscriptions (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null references public.profiles(id) on delete cascade default auth.uid(),
  endpoint    text not null unique,
  p256dh      text not null,
  auth        text not null,
  created_at  timestamptz not null default now()
);

create table if not exists public.audit_log (
  id        bigserial primary key,
  at        timestamptz not null default now(),
  actor_id  uuid references public.profiles(id) on delete set null,
  action    text not null,
  details   jsonb not null default '{}'::jsonb
);

create index if not exists posts_status_idx      on public.posts(status, created_at desc);
create index if not exists posts_parent_idx      on public.posts(parent_id);
create index if not exists msgs_thread_idx       on public.thread_messages(thread_id, created_at);
create index if not exists threads_member_idx    on public.threads(member_id);
create index if not exists audit_at_idx          on public.audit_log(at desc);

-- ---------------------------------------------------------------------
-- 2. HELPER FUNCTIONS (who is the current user?)
-- ---------------------------------------------------------------------

create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as $$
  select role from public.profiles where id = auth.uid() and active
$$;

create or replace function public.is_member() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and active)
$$;

create or replace function public.is_board() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() in ('board','admin'), false)
$$;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() = 'admin', false)
$$;

create or replace function public.log_action(p_action text, p_details jsonb default '{}'::jsonb)
returns void language sql security definer set search_path = public as $$
  insert into public.audit_log(actor_id, action, details) values (auth.uid(), p_action, coalesce(p_details,'{}'::jsonb));
$$;
revoke execute on function public.log_action(text, jsonb) from public, anon, authenticated;

-- Random, easy-to-read code like "K7QM-2XPA-9DHT" (no 0/O/1/I confusion)
create or replace function public.random_code(p_len int default 12) returns text
language plpgsql volatile set search_path = public as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  b bytea := uuid_send(gen_random_uuid()) || uuid_send(gen_random_uuid());
  v_out text := '';
  i int;
begin
  -- use only fully-random bytes of each UUIDv4 (skip version/variant bytes 6 and 8)
  for i in 0 .. p_len - 1 loop
    v_out := v_out || substr(alphabet, (get_byte(b, (array[0,1,2,3,4,5,7,9,10,11,12,13,14,15,16,17,18,19,20,21,23,25,26,27])[i+1]) % 32) + 1, 1);
    if i % 4 = 3 and i < p_len - 1 then v_out := v_out || '-'; end if;
  end loop;
  return v_out;
end $$;

-- ---------------------------------------------------------------------
-- 3. SIGN-UP WITH INVITE CODE
-- ---------------------------------------------------------------------

-- Lets the sign-up screen check a code before creating the account.
create or replace function public.check_invite(p_code text) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when c.code is null then jsonb_build_object('valid', false)
              else jsonb_build_object('valid', true, 'full_name', c.full_name, 'badge_number', c.badge_number) end
  from (select 1) x
  left join public.invite_codes c
    on c.code = upper(trim(p_code)) and c.used_by is null and not c.revoked
   and (c.expires_at is null or c.expires_at > now())
$$;
grant execute on function public.check_invite(text) to anon, authenticated;

-- Runs automatically whenever a new login is created. No valid code = no account.
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_code text := upper(trim(coalesce(new.raw_user_meta_data->>'invite_code', '')));
  v_emp  text := nullif(trim(coalesce(new.raw_user_meta_data->>'employee_id', '')), '');
  v_name text := left(trim(coalesce(new.raw_user_meta_data->>'full_name', '')), 120);
  inv public.invite_codes%rowtype;
begin
  -- Joining with an employee number (section 37): no invite code, approved when it matches the dues list.
  if v_code = '' and v_emp is not null then
    if public.employee_join_status(v_emp, v_name) <> 'ok' then
      raise exception 'EMPLOYEE_NO_MATCH: That employee number and name don''t match the union''s dues list.';
    end if;
    if length(regexp_replace(coalesce(new.raw_user_meta_data->>'phone', ''), '\D', '', 'g')) < 10 then
      raise exception 'PHONE_REQUIRED: Please enter your mobile phone number.';
    end if;
    if coalesce(trim(new.email), '') = '' then raise exception 'EMAIL_REQUIRED: Please enter your email address.'; end if;
    insert into public.profiles(id, full_name, badge_number, email, role, preferred_name, phone, dues_employee_id)
    values (new.id, v_name, nullif(trim(new.raw_user_meta_data->>'badge_number'), ''), new.email, 'member',
            left(nullif(trim(new.raw_user_meta_data->>'preferred_name'), ''), 60), left(trim(new.raw_user_meta_data->>'phone'), 30), v_emp);
    begin
      if nullif(new.raw_user_meta_data->>'seniority_date', '') is not null then
        perform public.store_seniority(new.id, (new.raw_user_meta_data->>'seniority_date')::date);
      end if;
    exception when others then null;
    end;
    -- A different email from the one on file doesn't hold them up. It's recorded, so it can be checked before a vote.
    if not public.employee_email_ok(v_emp, new.email) then
      insert into public.audit_log(actor_id, action, details)
      select new.id, 'member.email_differs', jsonb_build_object('member', v_name, 'employee_number', v_emp, 'joined_with', new.email,
             'was_on_file', (select string_agg(r.email, ', ') from public.member_roster r where r.employee_id = v_emp and coalesce(trim(r.email), '') <> ''));
    end if;
    -- Their contact-list row: the email they chose to join with becomes the one on file, so the roster shows them as joined.
    update public.member_roster r set
           email = case when not exists (select 1 from public.member_roster o where o.id <> r.id and lower(o.email) = lower(new.email)) then new.email else r.email end,
           phone = coalesce(r.phone, left(trim(new.raw_user_meta_data->>'phone'), 30))
     where r.employee_id = v_emp;
    insert into public.audit_log(actor_id, action, details)
    values (new.id, 'member.joined', jsonb_build_object('via', 'employee number', 'role', 'member'));
    -- Credit the member whose QR code or link brought them here.
    insert into public.referral_joins(user_id, referred_by)
    select new.id, rc.user_id from public.referral_codes rc join public.profiles p on p.id = rc.user_id and p.active
     where rc.code = upper(trim(new.raw_user_meta_data->>'ref')) on conflict do nothing;
    begin perform public.election_link_new_member(new.id); exception when undefined_function then null; end;
    begin
      insert into public.security_events(user_id, kind, detail) values (new.id, 'account_created', jsonb_build_object('role', 'member', 'via', 'employee number'));
    exception when undefined_table then null; end;
    return new;
  end if;

  select * into inv from public.invite_codes
   where code = v_code and used_by is null and not revoked
     and (expires_at is null or expires_at > now())
   for update;
  if not found then
    raise exception 'INVALID_INVITE: This invite code is not valid or has already been used.';
  end if;
  if length(regexp_replace(coalesce(new.raw_user_meta_data->>'phone', ''), '\D', '', 'g')) < 10 then
    raise exception 'PHONE_REQUIRED: Please enter your mobile phone number.';
  end if;
  if coalesce(trim(new.email), '') = '' then
    raise exception 'EMAIL_REQUIRED: Please enter your email address.';
  end if;

  insert into public.profiles(id, full_name, badge_number, email, role, preferred_name, phone)
  values (new.id,
          coalesce(nullif(inv.full_name,''), nullif(new.raw_user_meta_data->>'full_name',''), split_part(new.email,'@',1)),
          coalesce(nullif(inv.badge_number,''), nullif(new.raw_user_meta_data->>'badge_number','')),
          new.email,
          inv.role,
          left(nullif(trim(new.raw_user_meta_data->>'preferred_name'),''), 60),
          left(trim(new.raw_user_meta_data->>'phone'), 30));

  update public.invite_codes set used_by = new.id, used_at = now() where code = inv.code;
  -- Match them to the dues list now, so they can vote right away instead of after the next list loads.
  perform public.dues_link_account(new.id);
  begin
    if nullif(new.raw_user_meta_data->>'seniority_date', '') is not null then
      perform public.store_seniority(new.id, (new.raw_user_meta_data->>'seniority_date')::date);
    end if;
  exception when others then null;  -- a bad date never blocks joining
  end;
  if inv.title is not null then update public.profiles set title = inv.title where id = new.id; end if;
  if inv.role in ('board','admin') then
    update public.board_directory d set profile_id = new.id, invite_code = null,
           name = (select public.display_name(full_name, preferred_name) from public.profiles where id = new.id)
     where d.invite_code = inv.code and d.profile_id is null;
    if not found then perform public.ensure_board_listing(new.id); end if;
  end if;
  insert into public.audit_log(actor_id, action, details)
  values (new.id, 'member.joined', jsonb_build_object('code', inv.code, 'role', inv.role));
  begin perform public.election_link_new_member(new.id); exception when undefined_function then null; end;
  begin
    insert into public.security_events(user_id, kind, detail) values (new.id, 'account_created', jsonb_build_object('role', inv.role));
  exception when undefined_table then null; end;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- Admin: create invite codes. p_people = [{"full_name":"..","badge_number":"..","role":"member"}, ...]
-- or pass p_count to make that many blank codes.
create or replace function public.create_invites(p_count int default 0, p_people jsonb default '[]'::jsonb, p_days_valid int default null)
returns setof public.invite_codes
language plpgsql security definer set search_path = public as $$
declare
  person jsonb;
  i int;
  v_exp timestamptz := case when p_days_valid is null then null else now() + make_interval(days => p_days_valid) end;
begin
  if not public.is_board() then raise exception 'Only board members can create invite codes.'; end if;
  -- Board members (not admins) can invite regular members only.
  if not public.is_admin() and exists (select 1 from jsonb_array_elements(coalesce(p_people,'[]'::jsonb)) x
                                        where coalesce(nullif(x->>'role',''),'member') <> 'member') then
    raise exception 'Only an administrator can invite board members or administrators.';
  end if;
  if coalesce(p_count,0) + jsonb_array_length(coalesce(p_people,'[]'::jsonb)) > 1000 then
    raise exception 'Please create 1000 codes or fewer at a time.';
  end if;
  for person in select * from jsonb_array_elements(coalesce(p_people,'[]'::jsonb)) loop
    return query insert into public.invite_codes(code, full_name, badge_number, role, created_by, expires_at)
      values (public.random_code(), nullif(trim(person->>'full_name'),''), nullif(trim(person->>'badge_number'),''),
              coalesce(nullif(person->>'role',''),'member'), auth.uid(), v_exp)
      returning *;
  end loop;
  for i in 1 .. coalesce(p_count,0) loop
    return query insert into public.invite_codes(code, created_by, expires_at)
      values (public.random_code(), auth.uid(), v_exp) returning *;
  end loop;
  perform public.log_action('invites.created', jsonb_build_object('count', coalesce(p_count,0) + jsonb_array_length(coalesce(p_people,'[]'::jsonb))));
end $$;

create or replace function public.revoke_invite(p_code text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_board() then raise exception 'Only board members can revoke invite codes.'; end if;
  update public.invite_codes set revoked = true where code = p_code and used_by is null
     and (public.is_admin() or role = 'member');
  perform public.log_action('invites.revoked', jsonb_build_object('code', p_code));
end $$;

-- Admin: change a member's role, title, or deactivate them.
create or replace function public.update_member(p_id uuid, p_role text, p_active boolean, p_title text default null)
returns void language plpgsql security definer set search_path = public as $$
declare old public.profiles%rowtype;
begin
  if not public.is_admin() then raise exception 'Only an administrator can change members.'; end if;
  select * into old from public.profiles where id = p_id;
  if not found then raise exception 'Member not found.'; end if;
  if old.role = 'admin' and (p_role <> 'admin' or not p_active)
     and (select count(*) from public.profiles where role = 'admin' and active) <= 1 then
    raise exception 'You cannot remove the last administrator.';
  end if;
  if nullif(trim(coalesce(p_title,'')),'') is not null and trim(p_title) not in
     ('President','Vice President','Secretary','Treasurer','Road Patrol Trustee','Dispatch Trustee')
     and trim(p_title) is distinct from old.title then
    raise exception 'Choose a title from the list.';
  end if;
  if p_role = 'member' then p_title := null; end if;
  update public.profiles set role = p_role, active = p_active, title = nullif(trim(coalesce(p_title,'')),'') where id = p_id;
  -- Disabling someone also signs them out of every device.
  if old.active and not p_active then delete from auth.sessions where user_id = p_id; end if;
  if p_active and p_role in ('board','admin') then
    perform public.ensure_board_listing(p_id);
    update public.board_directory set title = nullif(trim(coalesce(p_title,'')),'') where profile_id = p_id;
  else
    delete from public.board_directory where profile_id = p_id;
  end if;
  perform public.log_action('member.updated', jsonb_build_object(
    'member', old.full_name, 'role', old.role || ' → ' || p_role, 'active', old.active || ' → ' || p_active,
    'title', coalesce(old.title, 'none') || ' → ' || coalesce(nullif(trim(coalesce(p_title,'')),''), 'none')));
end $$;

-- ---------- Board directory: invites and self-managed listings ----------
-- Internal: make sure a board member/admin has a directory entry.
create or replace function public.ensure_board_listing(p_profile uuid) returns void
language sql security definer set search_path = public as $$
  insert into public.board_directory(name, profile_id, title)
  select public.display_name(p.full_name, p.preferred_name), p.id, p.title from public.profiles p
  where p.id = p_profile and p.active and p.role in ('board','admin')
    and not exists (select 1 from public.board_directory d where d.profile_id = p.id)
$$;
revoke execute on function public.ensure_board_listing(uuid) from public, anon, authenticated;

-- Admin: invite a board member by name and email. Returns their invite code.
-- Email is optional (the invite can be texted). A title set here is applied when they join.
create or replace function public.invite_board_member(p_name text, p_email text, p_title text default null) returns text
language plpgsql security definer set search_path = public as $$
declare v_code text := public.random_code(); v_title text := nullif(trim(coalesce(p_title, '')), '');
begin
  if not public.is_admin() then raise exception 'Only an administrator can invite board members.'; end if;
  if coalesce(trim(p_name),'') = '' then raise exception 'Please enter a name.'; end if;
  if nullif(trim(coalesce(p_email, '')), '') is not null and trim(p_email) !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Please enter a valid email address.'; end if;
  if v_title is not null and v_title not in ('President', 'Vice President', 'Secretary', 'Treasurer', 'Road Patrol Trustee', 'Dispatch Trustee') then
    raise exception 'Pick a title from the list.'; end if;
  insert into public.invite_codes(code, full_name, role, created_by, email, title)
  values (v_code, left(trim(p_name), 120), 'board', auth.uid(), nullif(lower(trim(coalesce(p_email, ''))), ''), v_title);
  insert into public.board_directory(name, title, invite_code) values (left(trim(p_name), 120), v_title, v_code);
  perform public.log_action('board.invited', jsonb_build_object('name', trim(p_name), 'title', v_title));
  return v_code;
end $$;
drop function if exists public.invite_board_member(text, text);
revoke all on function public.invite_board_member(text, text, text) from public, anon;
grant execute on function public.invite_board_member(text, text, text) to authenticated;

-- Board member: update your own directory listing (also sets your title).
create or replace function public.update_my_listing(p_title text, p_phone text, p_email text, p_note text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_board() then raise exception 'Only board members have a directory listing.'; end if;
  if length(coalesce(p_title,'')) > 80 or length(coalesce(p_phone,'')) > 40
     or length(coalesce(p_email,'')) > 200 or length(coalesce(p_note,'')) > 300 then
    raise exception 'One of the fields is too long.';
  end if;
  -- Titles are assigned by an administrator in Members & roles; p_title is ignored here.
  perform public.ensure_board_listing(auth.uid());
  update public.board_directory set phone = nullif(trim(p_phone),''),
         email = nullif(lower(trim(p_email)),''), note = nullif(trim(p_note),'')
   where profile_id = auth.uid();
  perform public.log_action('directory.updated', '{}'::jsonb);
end $$;
grant execute on function public.update_my_listing(text, text, text, text) to authenticated;

-- Keep a listing's name in step with the person's profile name.
create or replace function public.sync_listing_name() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update public.board_directory set name = public.display_name(new.full_name, new.preferred_name)
   where profile_id = new.id and name is distinct from public.display_name(new.full_name, new.preferred_name);
  return new;
end $$;
drop trigger if exists sync_listing_name on public.profiles;
create trigger sync_listing_name after update of full_name, preferred_name on public.profiles
  for each row execute function public.sync_listing_name();

-- Stop members from changing their own role/active/badge directly.
-- (runs as the caller, so admin functions above are allowed through)
create or replace function public.protect_profile_fields() returns trigger
language plpgsql set search_path = public as $$
begin
  if current_user in ('authenticated','anon') then
    new.role := old.role; new.active := old.active; new.badge_number := old.badge_number;
    new.email := old.email; new.id := old.id; new.created_at := old.created_at; new.title := old.title;
    new.seniority_date := old.seniority_date; new.seniority_check := old.seniority_check;
    new.seniority_list_date := old.seniority_list_date; new.seniority_list_name := old.seniority_list_name;
    new.dues_employee_id := old.dues_employee_id; new.dues_override := old.dues_override;
  end if;
  return new;
end $$;
drop trigger if exists protect_profile on public.profiles;
create trigger protect_profile before update on public.profiles
  for each row execute function public.protect_profile_fields();

-- Job title (section 42): Road Patrol, Dispatch or Sergeant. Members set their own; admins set anyone's.
alter table public.profiles add column if not exists job text;
alter table public.profiles drop constraint if exists profiles_job_check;
alter table public.profiles add constraint profiles_job_check check (job in ('Road Patrol', 'Dispatch', 'Sergeant'));

-- Names everyone can see (no emails, phones, or badge numbers).
alter table public.profiles add column if not exists avatar_path text;
create or replace view public.member_directory as
  select id, full_name, role, title, preferred_name, public.display_name(full_name, preferred_name) as display_name, avatar_path, job
  from public.profiles where active and public.is_member();

-- ---------------------------------------------------------------------
-- 4. SECRET-BALLOT VOTING
--    • A member's choice is added to a running count. It is never saved
--      next to their name. The voter list only says THAT they voted.
--    • Nobody (admins included) can see results until voting closes.
--    • A motion cannot be edited after it is published.
-- ---------------------------------------------------------------------

create or replace function public.create_poll(p_title text, p_description text, p_options text[], p_opens_at timestamptz, p_closes_at timestamptz)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid; i int;
begin
  if not public.is_admin() then raise exception 'Only an administrator can create a vote.'; end if;
  if p_closes_at <= coalesce(p_opens_at, now()) then raise exception 'Closing time must be after opening time.'; end if;
  insert into public.polls(title, description, options, opens_at, closes_at, created_by)
  values (trim(p_title), coalesce(p_description,''), p_options, coalesce(p_opens_at, now()), p_closes_at, auth.uid())
  returning id into v_id;
  for i in 0 .. array_length(p_options,1) - 1 loop
    insert into public.poll_tallies(poll_id, option_index, votes) values (v_id, i, 0);
  end loop;
  perform public.log_action('poll.created', jsonb_build_object('poll', p_title, 'options', p_options, 'closes_at', p_closes_at));
  return v_id;
end $$;

create or replace function public.close_poll(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Only an administrator can close a vote.'; end if;
  update public.polls set closed_early_at = now() where id = p_id and closed_early_at is null and closes_at > now();
  perform public.log_action('poll.closed_early', jsonb_build_object('poll', (select title from public.polls where id = p_id)));
end $$;

create or replace function public.delete_poll(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  -- Admins only. Used to clear test votes; the ballots and voter list go with it.
  -- The audit log keeps the title, ballot count and final counts for the record.
  if not public.is_admin() then raise exception 'Only an administrator can delete a vote.'; end if;
  perform public.log_action('poll.deleted', jsonb_build_object(
    'poll',    (select title from public.polls where id = p_id),
    'ballots', (select count(*) from public.poll_voters where poll_id = p_id),
    'counts',  (select jsonb_agg(jsonb_build_object('option', option_index, 'votes', votes) order by option_index)
                  from public.poll_tallies where poll_id = p_id)));
  delete from public.polls where id = p_id;
end $$;

drop function if exists public.cast_vote(uuid, int);
create or replace function public.cast_vote(p_poll uuid, p_option int, p_writein text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p public.polls%rowtype; v_receipt text := public.random_code(8);
        v_wi text := regexp_replace(trim(coalesce(p_writein, '')), '\s+', ' ', 'g'); v_is_wi boolean;
begin
  if not public.is_member() then raise exception 'Only active members can vote.'; end if;
  if not public.dues_eligible(auth.uid()) then
    raise exception 'Only members on the current dues list can vote. If that''s a mistake, contact an administrator.';
  end if;
  if coalesce((select value from public.app_settings where key = 'vote_email_link'), 'false'::jsonb) = 'true'::jsonb
     and not public.vote_is_verified('poll', p_poll) then
    raise exception 'EMAIL_LINK_REQUIRED: For security, open the voting link we email you, then vote.';
  end if;
  select * into p from public.polls where id = p_poll;
  if not found then raise exception 'Vote not found.'; end if;
  if now() < p.opens_at then raise exception 'Voting has not opened yet.'; end if;
  if now() >= p.closes_at or p.closed_early_at is not null then raise exception 'Voting is closed.'; end if;
  if p_option < 0 or p_option >= array_length(p.options,1) then raise exception 'Invalid choice.'; end if;
  v_is_wi := p.allow_writein and p_option = array_length(p.options,1) - 1;
  if v_is_wi and length(v_wi) not between 2 and 80 then raise exception 'Write the name of the person you are voting for.'; end if;

  begin
    insert into public.poll_voters(poll_id, user_id, receipt) values (p_poll, auth.uid(), v_receipt);
  exception when unique_violation then
    raise exception 'You have already voted on this.';
  end;
  update public.poll_tallies set votes = votes + 1 where poll_id = p_poll and option_index = p_option;
  if v_is_wi then
    insert into public.poll_writein_tallies(poll_id, name_key, name, votes) values (p_poll, lower(v_wi), v_wi, 1)
    on conflict (poll_id, name_key) do update set votes = public.poll_writein_tallies.votes + 1;
  end if;
  return jsonb_build_object('receipt', v_receipt);
end $$;

-- Everything the Votes screen needs, in one call.
create or replace function public.list_polls() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not public.is_member() then '[]'::jsonb else coalesce(jsonb_agg(row_to_json(x) order by x.sort_key, x.closes_at desc), '[]'::jsonb) end
  from (
    select p.id, p.title, p.description, p.options, p.opens_at, p.closes_at, p.closed_early_at, p.allow_writein,
           s.status,
           case s.status when 'open' then 0 when 'upcoming' then 1 else 2 end as sort_key,
           (select count(*) from public.poll_voters v where v.poll_id = p.id) as turnout,
           (select count(*) from public.profiles where active) as eligible,
           (select receipt from public.poll_voters v where v.poll_id = p.id and v.user_id = auth.uid()) as my_receipt,
           case when s.status = 'closed'
                then (select jsonb_agg(t.votes order by t.option_index) from public.poll_tallies t where t.poll_id = p.id)
           end as results,
           case when s.status = 'closed' and p.allow_writein
                then (select coalesce(jsonb_agg(jsonb_build_object('name', w.name, 'votes', w.votes) order by w.votes desc, w.name), '[]'::jsonb)
                        from public.poll_writein_tallies w where w.poll_id = p.id)
           end as writeins
    from public.polls p
    cross join lateral (select case when p.closed_early_at is not null or now() >= p.closes_at then 'closed'
                                    when now() < p.opens_at then 'upcoming' else 'open' end as status) s
  ) x
$$;

-- Admin: list of members who have voted (a "sign-in sheet"; choices are not stored).
create or replace function public.poll_voter_list(p_id uuid) returns table(full_name text, badge_number text)
language sql stable security definer set search_path = public as $$
  select coalesce(pr.full_name, 'Former member (account deleted)'), pr.badge_number from public.poll_voters v left join public.profiles pr on pr.id = v.user_id
  where v.poll_id = p_id and public.is_admin() order by 1
$$;

-- ---------------------------------------------------------------------
-- 5. ASK THE BOARD + COMMUNITY MODERATION
-- ---------------------------------------------------------------------

create or replace function public.on_thread_message() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update public.threads
     set last_activity_at = now(),
         awaiting_board = (new.sender_id = member_id)
   where id = new.thread_id;
  return new;
end $$;
drop trigger if exists thread_message_activity on public.thread_messages;
create trigger thread_message_activity after insert on public.thread_messages
  for each row execute function public.on_thread_message();

-- New community posts start as "pending" unless written by an admin.
create or replace function public.on_new_post() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.author_id := auth.uid();
  if public.is_admin() then
    new.status := 'approved'; new.reviewed_by := auth.uid(); new.reviewed_at := now();
  else
    new.status := 'pending'; new.reviewed_by := null; new.reviewed_at := null; new.reject_reason := null;
  end if;
  return new;
end $$;
drop trigger if exists new_post on public.posts;
create trigger new_post before insert on public.posts
  for each row execute function public.on_new_post();

create or replace function public.moderate_post(p_id uuid, p_approve boolean, p_reason text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Only an administrator can approve posts.'; end if;
  update public.posts set status = case when p_approve then 'approved' else 'rejected' end,
         reject_reason = case when p_approve then null else nullif(trim(p_reason),'') end,
         reviewed_by = auth.uid(), reviewed_at = now()
   where id = p_id;
  perform public.log_action(case when p_approve then 'post.approved' else 'post.rejected' end,
    jsonb_build_object('post', left((select coalesce(title, body) from public.posts where id = p_id), 80), 'reason', p_reason));
end $$;

-- Keepalive used by the scheduled GitHub ping so the free database never sleeps.
create or replace function public.ping() returns int language sql stable as $$ select 1 $$;
grant execute on function public.ping() to anon, authenticated;

-- Log announcements in the audit trail.
create or replace function public.audit_announcement() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then perform public.log_action('announcement.posted', jsonb_build_object('title', new.title));
  elsif tg_op = 'DELETE' then perform public.log_action('announcement.deleted', jsonb_build_object('title', old.title));
  end if;
  return coalesce(new, old);
end $$;
drop trigger if exists audit_announcements on public.announcements;
create trigger audit_announcements after insert or delete on public.announcements
  for each row execute function public.audit_announcement();

-- ---------------------------------------------------------------------
-- 6. ROW-LEVEL SECURITY (who can read/write each table)
-- ---------------------------------------------------------------------

alter table public.profiles           enable row level security;
alter table public.invite_codes       enable row level security;
alter table public.announcements      enable row level security;
alter table public.polls              enable row level security;
alter table public.poll_voters        enable row level security;
alter table public.poll_tallies       enable row level security;
alter table public.threads            enable row level security;
alter table public.thread_messages    enable row level security;
alter table public.posts              enable row level security;
alter table public.documents          enable row level security;
alter table public.board_directory    enable row level security;
alter table public.push_subscriptions enable row level security;
alter table public.audit_log          enable row level security;

do $$ declare r record; begin
  for r in select policyname, tablename from pg_policies where schemaname = 'public' loop
    execute format('drop policy %I on public.%I', r.policyname, r.tablename);
  end loop;
end $$;

-- profiles: see yourself; board/admin see everyone. Edit own name/phone.
create policy "profiles read"   on public.profiles for select using (id = auth.uid() or public.is_board());
create policy "profiles update" on public.profiles for update using (id = auth.uid()) with check (id = auth.uid());

-- invite codes: admins only (codes are created through create_invites)
create policy "invites read" on public.invite_codes for select using (public.is_admin() or (public.is_board() and role = 'member'));

-- announcements
create policy "ann read"   on public.announcements for select using (public.is_member());
create policy "ann insert" on public.announcements for insert with check (public.is_board());
create policy "ann update" on public.announcements for update using (public.is_board());
create policy "ann delete" on public.announcements for delete using (public.is_board());

-- polls: read only. All changes go through the functions above.
create policy "polls read"  on public.polls for select using (public.is_member());
create policy "voters read own" on public.poll_voters for select using (user_id = auth.uid());
-- (no policy on poll_tallies: results come only from list_polls(), and only after closing)

-- threads / messages: the member who started it + the board.
-- A message sent to one board member is private to that person. If that person
-- is no longer on the board (or is inactive), it falls back to the whole board.
create or replace function public.board_can_see(p_to uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_board() and (p_to is null or p_to = auth.uid()
    or not exists (select 1 from public.profiles p where p.id = p_to and p.active and p.role in ('board','admin')));
$$;
revoke all on function public.board_can_see(uuid) from public, anon;
grant execute on function public.board_can_see(uuid) to authenticated;
-- Executive board = active board members/admins titled President, Vice President, Secretary or Treasurer.
create or replace function public.exec_title(t text) returns boolean
language sql immutable as $$
  select lower(regexp_replace(trim(coalesce(t, '')), '[^A-Za-z]+', ' ', 'g')) in ('president', 'vice president', 'secretary', 'treasurer', 'secretary treasurer')
$$;
create or replace function public.is_exec() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and active and role in ('board', 'admin') and public.exec_title(title))
$$;
revoke all on function public.is_exec() from public, anon;
grant execute on function public.is_exec() to authenticated;
-- Board members who may see a member's message: to one person, to the executive board, or to everyone.
-- If no one currently holds an executive title, an executive-board message goes to the whole board so it isn't lost.
create or replace function public.board_can_see_thread(p_to uuid, p_exec boolean) returns boolean
language sql stable security definer set search_path = public as $$
  select public.board_can_see(p_to) and (not coalesce(p_exec, false) or public.is_exec()
    or not exists (select 1 from public.profiles p where p.active and p.role in ('board','admin') and public.exec_title(p.title)));
$$;
revoke all on function public.board_can_see_thread(uuid, boolean) from public, anon;
grant execute on function public.board_can_see_thread(uuid, boolean) to authenticated;
create or replace function public.is_board_recipient(p_to uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select p_to is null or exists (select 1 from public.profiles p where p.id = p_to and p.active and p.role in ('board','admin'));
$$;
revoke all on function public.is_board_recipient(uuid) from public, anon;
grant execute on function public.is_board_recipient(uuid) to authenticated;

create policy "threads read"   on public.threads for select using (member_id = auth.uid() or public.board_can_see_thread(to_user, to_exec));
create policy "threads insert" on public.threads for insert with check (
  member_id = auth.uid() and public.is_member() and not (to_exec and to_user is not null)
  and (to_user is null or (to_user <> auth.uid() and public.is_board_recipient(to_user))));
create policy "threads update" on public.threads for update using (member_id = auth.uid() or public.board_can_see_thread(to_user, to_exec));
create policy "msgs read" on public.thread_messages for select using (
  exists (select 1 from public.threads t where t.id = thread_id and (t.member_id = auth.uid() or public.board_can_see_thread(t.to_user, t.to_exec))));
create policy "msgs insert" on public.thread_messages for insert with check (
  sender_id = auth.uid() and public.is_member() and
  exists (select 1 from public.threads t where t.id = thread_id and (t.member_id = auth.uid() or public.board_can_see_thread(t.to_user, t.to_exec))));

-- community posts: approved posts for everyone; your own pending posts; admins see all
create policy "posts read" on public.posts for select using (
  public.is_member() and (status = 'approved' or author_id = auth.uid() or public.is_admin()));
create policy "posts insert" on public.posts for insert with check (public.is_member());
create policy "posts delete" on public.posts for delete using (author_id = auth.uid() or public.is_admin());

-- documents & directory
create policy "docs read"   on public.documents for select using (public.is_member());
create policy "docs write"  on public.documents for all using (public.is_admin()) with check (public.is_admin());
-- Members see joined board members and manual entries; only admins see unanswered invites.
create policy "dir read"    on public.board_directory for select
  using (public.is_member() and (profile_id is not null or invite_code is null or public.is_admin()));
create policy "dir write"   on public.board_directory for all using (public.is_admin()) with check (public.is_admin());

-- push subscriptions: your own only
create policy "push own" on public.push_subscriptions for all using (user_id = auth.uid()) with check (user_id = auth.uid());

-- audit log: admin read only, nobody can edit or delete
create policy "audit read" on public.audit_log for select using (public.is_admin());

-- ---------------------------------------------------------------------
-- 7. FILE STORAGE FOR DOCUMENTS (contract, bylaws, minutes...)
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public) values ('documents', 'documents', false)
on conflict (id) do nothing;

drop policy if exists "union docs read"   on storage.objects;
drop policy if exists "union docs write"  on storage.objects;
drop policy if exists "union docs delete" on storage.objects;
create policy "union docs read"   on storage.objects for select using (bucket_id = 'documents' and public.is_member());
create policy "union docs write"  on storage.objects for insert with check (bucket_id = 'documents' and public.is_admin());
create policy "union docs delete" on storage.objects for delete using (bucket_id = 'documents' and public.is_admin());

-- ---------------------------------------------------------------------
-- 8. ASK THE CONTRACT (AI answers from the CBA, HR Manual, KCSO policy, bylaws, seniority lists)
--    Document text lives here, behind member sign-in — never on GitHub.
--    Load it in the app: More → Admin panel → Ask the Contract setup.
-- ---------------------------------------------------------------------
create table if not exists public.doc_sections (
  id        int primary key,
  source    text not null,
  citation  text not null,
  title     text not null default '',
  body      text not null,
  page      text,
  norm      text generated always as (regexp_replace(lower(body), '[^a-z0-9]+', '', 'g')) stored,
  fts       tsvector generated always as (
              setweight(to_tsvector('english', citation || ' ' || title), 'A') ||
              setweight(to_tsvector('english', body), 'B')) stored
);
create index if not exists doc_sections_fts_idx on public.doc_sections using gin (fts);
create index if not exists doc_sections_src_idx on public.doc_sections (source, citation);
alter table public.doc_sections drop constraint if exists doc_sections_source_check;
alter table public.doc_sections add constraint doc_sections_source_check
  check (source in ('CBA','HR','KCSO','Bylaws','Seniority'));

-- Every question asked. Members see their own; board members see all (members are told this).
create table if not exists public.ask_log (
  id             uuid primary key default gen_random_uuid(),
  user_id        uuid references public.profiles(id) on delete set null,
  thread_id      uuid,
  question       text not null,
  answer         text,
  sources        jsonb not null default '[]'::jsonb,
  quotes_total   int not null default 0,
  quotes_ok      int not null default 0,
  model          text,
  input_tokens   int,
  output_tokens  int,
  error          text,
  created_at     timestamptz not null default now()
);
create index if not exists ask_log_user_idx on public.ask_log (user_id, created_at desc);
create index if not exists ask_log_at_idx   on public.ask_log (created_at desc);

create table if not exists public.app_settings (
  key    text primary key,
  value  jsonb not null
);
insert into public.app_settings(key, value) values ('ask_daily_limit', '20'::jsonb), ('ask_enabled', 'true'::jsonb)
on conflict (key) do nothing;

-- Keyword search (any word can match; best matches first).
create or replace function public.search_sections(p_query text, p_source text default 'all', p_limit int default 8)
returns table(id int, source text, citation text, title text, snippet text, rank real)
language sql stable set search_path = public as $$
  with q as (
    select to_tsquery('english', string_agg(quote_literal(lex) || ':*', ' | ')) as tq
    from unnest(tsvector_to_array(to_tsvector('english', coalesce(p_query, '')))) lex
  )
  select d.id, d.source, d.citation, d.title, left(d.body, 260), ts_rank(d.fts, q.tq, 1)
  from public.doc_sections d, q
  where q.tq is not null and d.fts @@ q.tq
    and (coalesce(p_source, 'all') = 'all' or d.source = p_source)
  order by 6 desc
  limit least(greatest(coalesce(p_limit, 8), 1), 25)
$$;
grant execute on function public.search_sections(text, text, int) to authenticated;

-- Is this quoted text really in the documents, word for word? (ignores spacing/punctuation)
create or replace function public.quote_found(p_text text) returns boolean
language sql stable set search_path = public as $$
  select case when length(regexp_replace(lower(p_text), '[^a-z0-9]+', '', 'g')) < 12 then null
    else exists (select 1 from public.doc_sections
                 where norm like '%' || regexp_replace(lower(p_text), '[^a-z0-9]+', '', 'g') || '%') end
$$;

-- Admin: load or replace the document text (the app sends it in batches).
create or replace function public.load_doc_sections(p_rows jsonb, p_reset boolean default false)
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not public.is_admin() then raise exception 'Only an administrator can load documents.'; end if;
  if p_reset then
    delete from public.doc_sections where true;
    perform public.log_action('ask.documents_replaced', '{}'::jsonb);
  end if;
  insert into public.doc_sections(id, source, citation, title, body, page)
  select r.id, r.s, r.r, coalesce(r.t, ''), r.x, nullif(r.p::text, '')
  from jsonb_to_recordset(p_rows) as r(id int, s text, r text, t text, x text, p text)
  where r.s in ('CBA','HR','KCSO','Bylaws','Seniority') and coalesce(r.x, '') <> ''
  on conflict (id) do update set source = excluded.source, citation = excluded.citation,
    title = excluded.title, body = excluded.body, page = excluded.page;
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function public.doc_counts() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_object_agg(source, n), '{}'::jsonb)
  from (select source, count(*) n from public.doc_sections group by source) x
  where public.is_member()
$$;

create or replace function public.set_setting(p_key text, p_value jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Only an administrator can change settings.'; end if;
  insert into public.app_settings(key, value) values (p_key, p_value)
  on conflict (key) do update set value = excluded.value;
  perform public.log_action('setting.changed', jsonb_build_object('setting', p_key, 'value', p_value));
end $$;

alter table public.doc_sections enable row level security;
alter table public.ask_log      enable row level security;
alter table public.app_settings enable row level security;
-- Ask the Contract is for board members and admins only (each answer costs money).
-- Signed-in members can read the union documents, including the seniority lists (read only;
-- only board members can change a list, through seniority_edit).
-- (Ask the Contract's AI search stays board-only.)
create policy "sections read" on public.doc_sections for select
  using (public.is_member());
create policy "ask read"      on public.ask_log for select using (user_id = auth.uid() or public.is_board());
create policy "settings read" on public.app_settings for select using (public.is_member());
-- (ask_log rows are written only by the "ask" server function)

-- =====================================================================
-- 10. SECURITY: sign-in records, private security monitor, emailed voting links
--     Sign-ins, sign-outs and app opens are recorded with time, IP address
--     and device. Nobody can read these records through the app except an
--     account listed in security_officers (set up directly in the database).
--     These records never include how anyone voted.
-- =====================================================================
create table if not exists public.security_events (
  id          bigint generated always as identity primary key,
  at          timestamptz not null default now(),
  user_id     uuid,
  kind        text not null,
  ip          text,
  user_agent  text,
  session_id  uuid,
  detail      jsonb not null default '{}'::jsonb
);
create index if not exists security_events_user_idx    on public.security_events (user_id, at desc);
create index if not exists security_events_at_idx      on public.security_events (at desc);
create index if not exists security_events_session_idx on public.security_events (session_id);
alter table public.security_events enable row level security;     -- no policies: only the functions below read it

create table if not exists public.security_officers (
  user_id uuid primary key references public.profiles(id) on delete cascade
);
alter table public.security_officers enable row level security;   -- no policies
-- To give an account the Security monitor, run (with that account's login email):
--   insert into public.security_officers(user_id) select id from public.profiles where email = 'you@example.com';

create or replace function public.is_security_officer() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.security_officers s join public.profiles p on p.id = s.user_id
                 where s.user_id = auth.uid() and p.active)
$$;
grant execute on function public.is_security_officer() to authenticated;

-- The caller's IP address, as passed along by Supabase's web gateway.
create or replace function public.request_ip() returns text language sql stable as $$
  select nullif(coalesce(
    current_setting('request.headers', true)::json ->> 'cf-connecting-ip',
    trim(split_part(current_setting('request.headers', true)::json ->> 'x-forwarded-for', ',', 1)),
    current_setting('request.headers', true)::json ->> 'x-real-ip'), '')
$$;

-- Record every sign-in and sign-out (Supabase deletes a session when it ends).
create or replace function public.on_auth_session() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    insert into public.security_events(user_id, kind, ip, user_agent, session_id)
    values (new.user_id, 'sign_in', host(new.ip), left(new.user_agent, 400), new.id);
  else
    insert into public.security_events(user_id, kind, ip, user_agent, session_id, detail)
    values (old.user_id, 'sign_out', host(old.ip), left(old.user_agent, 400), old.id, jsonb_build_object('started', old.created_at));
  end if;
  return null;
exception when others then return null;   -- never block anyone from signing in or out
end $$;
do $$ begin   -- if Supabase ever refuses this, the rest of the setup still finishes
  drop trigger if exists security_session_log on auth.sessions;
  create trigger security_session_log after insert or delete on auth.sessions
    for each row execute function public.on_auth_session();
exception when insufficient_privilege then raise notice 'Sign-in tracking could not be attached: %', sqlerrm;
end $$;

-- How they signed in: password, or an emailed link ("otp").
create or replace function public.on_auth_method() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update public.security_events set detail = detail || jsonb_build_object('method', new.authentication_method)
   where session_id = new.session_id and kind = 'sign_in';
  return null;
exception when others then return null;
end $$;
do $$ begin
  drop trigger if exists security_session_method on auth.mfa_amr_claims;
  create trigger security_session_method after insert on auth.mfa_amr_claims
    for each row execute function public.on_auth_method();
exception when insufficient_privilege then raise notice 'Sign-in method tracking could not be attached: %', sqlerrm;
end $$;

-- Password reset requests and password changes.
create or replace function public.on_auth_user_change() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.recovery_sent_at is distinct from old.recovery_sent_at and new.recovery_sent_at is not null then
    insert into public.security_events(user_id, kind) values (new.id, 'password_reset_requested');
  end if;
  if new.encrypted_password is distinct from old.encrypted_password then
    insert into public.security_events(user_id, kind) values (new.id, 'password_changed');
  end if;
  return null;
exception when others then return null;
end $$;
drop trigger if exists security_user_change on auth.users;
create trigger security_user_change after update on auth.users
  for each row execute function public.on_auth_user_change();

-- The app reports when it is opened (and when a voting link is requested),
-- so the monitor shows each device's IP and last activity.
create or replace function public.log_client(p_kind text, p_info jsonb default '{}'::jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare
  v_ua  text := left(current_setting('request.headers', true)::json ->> 'user-agent', 400);
  v_ip  text := public.request_ip();
  v_sid uuid;
begin
  if auth.uid() is null or p_kind not in ('app_open', 'vote_link_requested') then return; end if;
  if p_info is null or length(p_info::text) > 2000 then p_info := '{}'::jsonb; end if;
  begin v_sid := nullif(auth.jwt() ->> 'session_id', '')::uuid; exception when others then v_sid := null; end;
  if p_kind = 'app_open' and exists (
       select 1 from public.security_events where user_id = auth.uid() and kind = 'app_open'
          and ip is not distinct from v_ip and user_agent is not distinct from v_ua and at > now() - interval '10 minutes') then
    return;
  end if;
  insert into public.security_events(user_id, kind, ip, user_agent, session_id, detail)
  values (auth.uid(), p_kind, v_ip, v_ua, v_sid, p_info);
  if random() < 0.01 then delete from public.security_events where at < now() - interval '400 days'; end if;
end $$;
grant execute on function public.log_client(text, jsonb) to authenticated;

-- Security monitor data (security officer only).
create or replace function public.sec_data(p_days int default 30) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_security_officer() then raise exception 'Not available.'; end if;
  return jsonb_build_object(
    'now', now(),
    'members', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.full_name, 'role', p.role, 'active', p.active,
                  'email', p.email, 'badge', p.badge_number, 'joined', p.created_at, 'last_sign_in', u.last_sign_in_at) order by p.full_name), '[]'::jsonb)
                from public.profiles p left join auth.users u on u.id = p.id),
    'sessions', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'user_id', s.user_id, 'started', s.created_at,
                  'last_active', greatest(s.updated_at, s.refreshed_at at time zone 'UTC'), 'ip', host(s.ip), 'ua', s.user_agent,
                  'method', (select string_agg(distinct a.authentication_method, ', ') from auth.mfa_amr_claims a where a.session_id = s.id))), '[]'::jsonb)
                from auth.sessions s),
    'events', (select coalesce(jsonb_agg(jsonb_build_object('at', e.at, 'user_id', e.user_id, 'kind', e.kind, 'ip', e.ip, 'ua', e.user_agent,
                  'session_id', e.session_id, 'detail', e.detail) order by e.at desc), '[]'::jsonb)
                from (select * from public.security_events
                       where at > now() - make_interval(days => least(greatest(coalesce(p_days, 30), 1), 400))
                       order by at desc limit 5000) e)
  );
end $$;
grant execute on function public.sec_data(int) to authenticated;

-- Wipe the test-period logs: audit log and security monitor history.
-- Security officer only. Members, votes, messages, IA cases and the IA change history are kept.
create or replace function public.sec_reset_logs(p_confirm text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a int; s int;
begin
  if not public.is_security_officer() then raise exception 'Not available.'; end if;
  if coalesce(upper(trim(p_confirm)), '') <> 'RESET' then raise exception 'Type RESET to confirm.'; end if;
  delete from public.audit_log where true;       get diagnostics a = row_count;
  delete from public.security_events where true; get diagnostics s = row_count;
  return jsonb_build_object('audit', a, 'security', s);
end $$;
revoke all on function public.sec_reset_logs(text) from public, anon;
grant execute on function public.sec_reset_logs(text) to authenticated;

-- End all of a member's sessions on every device (security officer only).
create or replace function public.sec_signout(p_user uuid) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not public.is_security_officer() then raise exception 'Not available.'; end if;
  delete from auth.sessions where user_id = p_user;
  get diagnostics n = row_count;
  insert into public.security_events(user_id, kind, detail)
  values (p_user, 'signed_out_by_officer', jsonb_build_object('sessions', n));
  return n;
end $$;
grant execute on function public.sec_signout(uuid) to authenticated;
revoke execute on function public.sec_data(int), public.sec_signout(uuid), public.log_client(text, jsonb), public.is_security_officer() from public, anon;

-- Emailed voting links: when "vote_email_link" is on, a ballot is accepted only
-- from a session opened with the emailed link within the last 30 minutes.
insert into public.app_settings(key, value) values ('vote_email_link', 'false'::jsonb) on conflict (key) do nothing;
create or replace function public.vote_link_fresh() returns boolean language sql stable as $$
  select exists (
    select 1 from jsonb_array_elements(coalesce(auth.jwt() -> 'amr', '[]'::jsonb)) a
    where a ->> 'method' in ('otp', 'magiclink')
      and (a ->> 'timestamp')::bigint >= extract(epoch from now())::bigint - 1800)
$$;
grant execute on function public.vote_link_fresh() to authenticated;

-- Delete a member for good (administrators). Removes their login, profile, private
-- messages and posts. Ballots they cast stay counted (voter list shows "Former member").
create or replace function public.delete_member(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare old public.profiles%rowtype;
begin
  if not public.is_admin() then raise exception 'Only an administrator can delete members.'; end if;
  if p_id = auth.uid() then raise exception 'You can''t delete your own account.'; end if;
  select * into old from public.profiles where id = p_id;
  if not found then raise exception 'Member not found.'; end if;
  if old.role = 'admin' and old.active and (select count(*) from public.profiles where role = 'admin' and active) <= 1 then
    raise exception 'You cannot delete the last administrator.';
  end if;
  insert into public.security_events(user_id, kind, detail)
  values (null, 'account_deleted', jsonb_build_object('name', old.full_name, 'email', old.email, 'badge', old.badge_number, 'by', auth.uid()));
  perform public.log_action('member.deleted', jsonb_build_object('member', old.full_name, 'badge', old.badge_number));
  delete from auth.users where id = p_id;
end $$;
revoke execute on function public.delete_member(uuid) from public, anon;
grant execute on function public.delete_member(uuid) to authenticated;

-- Sign a member out of every device (board members: regular members; admins: anyone but themselves).
create or replace function public.member_signout(p_id uuid) returns int
language plpgsql security definer set search_path = public as $$
declare old public.profiles%rowtype; n int;
begin
  if not public.is_board() then raise exception 'Only board members can do this.'; end if;
  select * into old from public.profiles where id = p_id;
  if not found then raise exception 'Member not found.'; end if;
  if not public.is_admin() and old.role <> 'member' then raise exception 'Only an administrator can sign out a board member or administrator.'; end if;
  delete from auth.sessions where user_id = p_id;
  get diagnostics n = row_count;
  insert into public.security_events(user_id, kind, detail) values (p_id, 'signed_out_by_board', jsonb_build_object('sessions', n, 'by', auth.uid()));
  perform public.log_action('member.signed_out', jsonb_build_object('member', old.full_name, 'sessions', n));
  return n;
end $$;
revoke execute on function public.member_signout(uuid) from public, anon;
grant execute on function public.member_signout(uuid) to authenticated;

-- =====================================================================
-- 11. DISCIPLINE: Internal Affairs cases where a board member represents a member
--     The executive board and admins see every case; other board members see only their own.
--     The assigned Union Rep and admins edit.
--     Only admins delete. Every change is kept in the case's history.
-- =====================================================================
create table if not exists public.ia_cases (
  id                uuid primary key default gen_random_uuid(),
  member_name       text not null check (length(trim(member_name)) between 1 and 200),
  member_id         uuid references public.profiles(id) on delete set null,
  case_date         date,
  ia_number         text,
  ia_administrator  text,
  rep_id            uuid references public.profiles(id) on delete set null,
  rep_name          text,
  nature            text,
  punishment        text,
  narrative         text,
  status            text not null default 'open' check (status in ('open','closed')),
  grievance_filed   boolean not null default false,
  grievance_number  text,
  grievance_outcome text,
  created_by        uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at        timestamptz not null default now(),
  updated_by        uuid references public.profiles(id) on delete set null,
  updated_at        timestamptz not null default now()
);
create index if not exists ia_cases_date on public.ia_cases(case_date desc);
create table if not exists public.ia_notes (
  id         bigint generated always as identity primary key,
  case_id    uuid not null references public.ia_cases(id) on delete cascade,
  author_id  uuid references public.profiles(id) on delete set null default auth.uid(),
  body       text not null check (length(trim(body)) between 1 and 20000),
  created_at timestamptz not null default now()
);
create table if not exists public.ia_files (
  id          bigint generated always as identity primary key,
  case_id     uuid not null references public.ia_cases(id) on delete cascade,
  name        text not null,
  path        text not null unique,
  size        bigint,
  uploaded_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now()
);
create table if not exists public.ia_history (
  id        bigint generated always as identity primary key,
  case_id   uuid not null,   -- kept even if the case is deleted
  at        timestamptz not null default now(),
  actor_id  uuid references public.profiles(id) on delete set null,
  action    text not null,
  changes   jsonb not null default '{}'::jsonb
);
create index if not exists ia_history_case on public.ia_history(case_id, at desc);

create or replace function public.try_uuid(p text) returns uuid language plpgsql immutable as $$
begin return p::uuid; exception when others then return null; end $$;
-- Who can see a case:
--   the executive board and administrators see every case;
--   any other board member sees only a case where they are the Union Rep, created it, were asked
--   to cover it, wrote a rep report on it, or were the rep and handed it over themselves.
-- Executive board only cases: seen by the President, Vice President, Secretary and Treasurer,
-- plus the board member who is the rep, created it or was asked to cover it. Administrators without
-- one of those titles don't see them at all (not in lists, counts, calendars or member records).
alter table public.ia_cases add column if not exists exec_only boolean not null default false;
alter table public.ia_cases add column if not exists handed_over_by uuid[] not null default '{}';
-- Read from the row itself, so a new or changed row can be checked while it is being saved.
create or replace function public.can_see_case_row(p_exec boolean, p_rep uuid, p_by uuid, p_id uuid, p_past uuid[]) returns boolean
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_board() then return false; end if;
  if public.is_exec() or p_rep = auth.uid() or p_by = auth.uid() then return true; end if;
  if exists (select 1 from public.ia_rep_requests r where r.case_id = p_id and r.user_id = auth.uid()) then return true; end if;
  if coalesce(p_exec, false) then return false; end if;
  return public.is_admin() or auth.uid() = any(coalesce(p_past, '{}'))
    or exists (select 1 from public.ia_reports w where w.case_id = p_id and w.author_id = auth.uid());
end $$;
create or replace function public.can_see_case(p_case uuid) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare c record;
begin
  if p_case is null or not public.is_board() then return false; end if;
  select exec_only, rep_id, created_by, handed_over_by into c from public.ia_cases where id = p_case;
  if not found then return false; end if;
  return public.can_see_case_row(c.exec_only, c.rep_id, c.created_by, p_case, c.handed_over_by);
end $$;
revoke all on function public.can_see_case_row(boolean, uuid, uuid, uuid, uuid[]) from public, anon;
grant execute on function public.can_see_case_row(boolean, uuid, uuid, uuid, uuid[]) to authenticated;
revoke all on function public.can_see_case(uuid) from public, anon;
grant execute on function public.can_see_case(uuid) to authenticated;
create or replace function public.can_edit_case(p_case uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.can_see_case(p_case) and (public.is_admin() or exists (select 1 from public.ia_cases c where c.id = p_case and public.is_board()
    and (c.rep_id = auth.uid() or (c.rep_id is null and c.created_by = auth.uid()))))
$$;
-- Only the executive board can mark a case Executive board only, or take the mark off.
create or replace function public.ia_exec_guard() returns trigger
language plpgsql set search_path = public as $$
begin
  if (tg_op = 'INSERT' and new.exec_only) or (tg_op = 'UPDATE' and new.exec_only is distinct from old.exec_only) then
    if current_user in ('authenticated', 'anon') and not public.is_exec() then
      raise exception 'Only the executive board can change who sees this case.';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists ia_exec_guard on public.ia_cases;
create trigger ia_exec_guard before insert or update on public.ia_cases for each row execute function public.ia_exec_guard();

-- Keep who/when fields honest and record every change.
alter table public.ia_cases add column if not exists disposition text;
alter table public.ia_cases add column if not exists interview_at timestamptz;
alter table public.ia_cases add column if not exists interview_location text;
alter table public.ia_cases add column if not exists coverage text not null default 'none';
alter table public.ia_cases add column if not exists coverage_requested_by uuid references public.profiles(id) on delete set null;
alter table public.ia_cases add column if not exists coverage_requested_at timestamptz;
do $$ begin
  alter table public.ia_cases add constraint ia_cases_coverage_check check (coverage in ('none','requested','covered'));
exception when duplicate_object then null; end $$;

create or replace function public.ia_case_track() returns trigger
language plpgsql security definer set search_path = public as $$
declare k text; ch jsonb := '{}'::jsonb; o jsonb; n jsonb;
begin
  if tg_op = 'INSERT' then
    new.created_by := auth.uid(); new.created_at := now(); new.updated_by := auth.uid(); new.updated_at := now();
    new.rep_name := coalesce((select full_name from public.profiles where id = new.rep_id), nullif(trim(new.rep_name), ''));
    new.coverage := case when new.rep_id is not null then 'covered' else 'none' end;
    new.coverage_requested_by := null; new.coverage_requested_at := null; new.handed_over_by := '{}';
    return new;
  elsif tg_op = 'UPDATE' then
    new.created_by := old.created_by; new.created_at := old.created_at; new.updated_by := auth.uid(); new.updated_at := now();
    new.handed_over_by := old.handed_over_by;
    if new.rep_id is distinct from old.rep_id then
      -- A rep who hands the case over keeps seeing it. One replaced by an administrator doesn't.
      if old.rep_id = auth.uid() and not old.rep_id = any(old.handed_over_by) then new.handed_over_by := old.handed_over_by || old.rep_id; end if;
      new.rep_name := coalesce((select full_name from public.profiles where id = new.rep_id), nullif(trim(new.rep_name), ''));
    end if;
    if new.rep_id is not null and new.rep_id is distinct from old.rep_id then
      new.coverage := 'covered';
      update public.ia_rep_requests set response = 'closed', responded_at = coalesce(responded_at, now())
       where case_id = new.id and response = 'pending';
    end if;
    o := to_jsonb(old); n := to_jsonb(new);
    for k in select jsonb_object_keys(n) loop
      if k not in ('updated_at','updated_by','created_at','created_by','id','member_id','rep_id','coverage_requested_by','coverage_requested_at','handed_over_by') and (o -> k) is distinct from (n -> k) then
        ch := ch || jsonb_build_object(k, jsonb_build_array(o -> k, n -> k));
      end if;
    end loop;
    if ch <> '{}'::jsonb then insert into public.ia_history(case_id, actor_id, action, changes) values (new.id, auth.uid(), 'edited', ch); end if;
    return new;
  end if;
  return null;
end $$;
create or replace function public.ia_case_logged() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    insert into public.ia_history(case_id, actor_id, action, changes) values (new.id, auth.uid(), 'created', jsonb_build_object('ia_number', new.ia_number, 'member_name', new.member_name));
    perform public.log_action('discipline.case_created', jsonb_build_object('ia_number', new.ia_number));
  elsif tg_op = 'DELETE' then
    insert into public.ia_history(case_id, actor_id, action, changes) values (old.id, auth.uid(), 'deleted', to_jsonb(old));
    perform public.log_action('discipline.case_deleted', jsonb_build_object('ia_number', old.ia_number, 'member', old.member_name));
  end if;
  return null;
end $$;
drop trigger if exists ia_case_track on public.ia_cases;
create trigger ia_case_track before insert or update on public.ia_cases for each row execute function public.ia_case_track();
drop trigger if exists ia_case_logged on public.ia_cases;
create trigger ia_case_logged after insert or delete on public.ia_cases for each row execute function public.ia_case_logged();

create or replace function public.ia_child_logged() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_table_name = 'ia_notes' and tg_op = 'INSERT' then
    insert into public.ia_history(case_id, actor_id, action, changes) values (new.case_id, auth.uid(), 'note_added', '{}'::jsonb);
  elsif tg_table_name = 'ia_files' and tg_op = 'INSERT' then
    insert into public.ia_history(case_id, actor_id, action, changes) values (new.case_id, auth.uid(), 'file_added', jsonb_build_object('name', new.name));
  elsif tg_table_name = 'ia_files' and tg_op = 'DELETE' then
    insert into public.ia_history(case_id, actor_id, action, changes) values (old.case_id, auth.uid(), 'file_removed', jsonb_build_object('name', old.name));
  end if;
  return null;
end $$;
drop trigger if exists ia_note_logged on public.ia_notes;
create trigger ia_note_logged after insert on public.ia_notes for each row execute function public.ia_child_logged();
drop trigger if exists ia_file_logged on public.ia_files;
create trigger ia_file_logged after insert or delete on public.ia_files for each row execute function public.ia_child_logged();

alter table public.ia_cases   enable row level security;
alter table public.ia_notes   enable row level security;
alter table public.ia_files   enable row level security;
alter table public.ia_history enable row level security;
drop policy if exists "ia read"   on public.ia_cases;
drop policy if exists "ia add"    on public.ia_cases;
drop policy if exists "ia edit"   on public.ia_cases;
drop policy if exists "ia delete" on public.ia_cases;
create policy "ia read"   on public.ia_cases for select using (public.can_see_case_row(exec_only, rep_id, created_by, id, handed_over_by));
create policy "ia add"    on public.ia_cases for insert with check (public.is_board() and (not exec_only or public.is_exec()));
create policy "ia edit"   on public.ia_cases for update using (public.can_see_case_row(exec_only, rep_id, created_by, id, handed_over_by) and (public.is_admin() or (public.is_board() and rep_id = auth.uid())))
                                            with check (public.is_board());
create policy "ia delete" on public.ia_cases for delete using (public.can_see_case_row(exec_only, rep_id, created_by, id, handed_over_by) and public.is_admin());
drop function if exists public.can_see_case_row(boolean, uuid, uuid, uuid);   -- the older rule, before handed_over_by
drop policy if exists "ia notes read" on public.ia_notes;
drop policy if exists "ia notes add"  on public.ia_notes;
create policy "ia notes read" on public.ia_notes for select using (public.can_see_case(case_id));
-- Any board member who can see a case can add notes and files (someone may fill in for the Union Rep).
-- Changing the case itself, or removing a file, is still the Union Rep or an administrator.
create policy "ia notes add"  on public.ia_notes for insert with check (public.can_see_case(case_id) and author_id = auth.uid());
drop policy if exists "ia files read"   on public.ia_files;
drop policy if exists "ia files add"    on public.ia_files;
drop policy if exists "ia files remove" on public.ia_files;
create policy "ia files read"   on public.ia_files for select using (public.can_see_case(case_id));
create policy "ia files add"    on public.ia_files for insert with check (public.can_see_case(case_id) and uploaded_by = auth.uid());
create policy "ia files remove" on public.ia_files for delete using (public.can_edit_case(case_id));
drop policy if exists "ia history read" on public.ia_history;
create policy "ia history read" on public.ia_history for select using (public.can_see_case(case_id));

-- Private file storage for case attachments (files are stored as <case id>/<file>).
insert into storage.buckets (id, name, public, file_size_limit) values ('discipline', 'discipline', false, 52428800)
on conflict (id) do update set public = false, file_size_limit = 52428800;
drop policy if exists "ia storage read"   on storage.objects;
drop policy if exists "ia storage add"    on storage.objects;
drop policy if exists "ia storage remove" on storage.objects;
create policy "ia storage read"   on storage.objects for select using (bucket_id = 'discipline' and public.can_see_case(public.try_uuid(split_part(name, '/', 1))));
create policy "ia storage add"    on storage.objects for insert with check (bucket_id = 'discipline'
  and public.can_see_case(public.try_uuid(split_part(name, '/', 1))));
create policy "ia storage remove" on storage.objects for delete using (bucket_id = 'discipline'
  and public.can_edit_case(public.try_uuid(split_part(name, '/', 1))));

-- =====================================================================
-- 12. EVENTS, RESOURCES, REPS & PEER SUPPORT, INVITE REQUESTS
--     Members read. Board members and admins add, edit and delete.
-- =====================================================================
create table if not exists public.events (
  id         uuid primary key default gen_random_uuid(),
  title      text not null check (length(trim(title)) between 1 and 200),
  starts_at  timestamptz not null,
  ends_at    timestamptz,
  all_day    boolean not null default false,
  location   text,
  details    text,
  created_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now()
);
create index if not exists events_start on public.events(starts_at);
-- Who an event is for: the entire membership, or the board only.
alter table public.events add column if not exists audience text not null default 'all';
alter table public.events drop constraint if exists events_audience_check;
alter table public.events add constraint events_audience_check check (audience in ('all','board'));
-- Day-before reminders (sent by the event-reminders function, run hourly by pg_cron).
alter table public.events add column if not exists reminded_at timestamptz;
create or replace function public.events_reset_reminder() returns trigger language plpgsql as $$
begin
  if new.starts_at is distinct from old.starts_at then new.reminded_at := null; end if;
  return new;
end $$;
drop trigger if exists events_reset_reminder on public.events;
create trigger events_reset_reminder before update on public.events for each row execute function public.events_reset_reminder();
-- The hourly schedule is created once by the administrator setup (it holds a private key
-- from Vault), so it is not in this file. See SETUP-GUIDE.md, "Event reminders".
create table if not exists public.resources (
  id         bigint generated always as identity primary key,
  category   text not null default 'General',
  name       text not null check (length(trim(name)) between 1 and 200),
  phone      text,
  url        text check (url is null or url ~* '^(https?://|mailto:|tel:)'),
  note       text,
  sort_order int not null default 100,
  updated_at timestamptz not null default now()
);
create table if not exists public.reps (
  id         bigint generated always as identity primary key,
  name       text not null check (length(trim(name)) between 1 and 200),
  role       text not null default 'Steward',
  phone      text,
  email      text,
  area       text,
  note       text,
  on_call    boolean not null default false,
  sort_order int not null default 100,
  updated_at timestamptz not null default now()
);
alter table public.reps add column if not exists title      text;
alter table public.reps add column if not exists bio        text;
alter table public.reps add column if not exists interests  text;
alter table public.reps add column if not exists photo_path text;

-- Private photo storage for Reps & Peer Support (signed-in members only).
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values ('people', 'people', false, 2097152, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public = false, file_size_limit = 2097152, allowed_mime_types = array['image/jpeg','image/png','image/webp'];
drop policy if exists "people photos read"   on storage.objects;
drop policy if exists "people photos add"    on storage.objects;
drop policy if exists "people photos remove" on storage.objects;
create policy "people photos read"   on storage.objects for select using (bucket_id = 'people' and public.is_member());
create policy "people photos add"    on storage.objects for insert with check (bucket_id = 'people' and public.is_board());
create policy "people photos remove" on storage.objects for delete using (bucket_id = 'people' and public.is_board());
create table if not exists public.invite_requests (
  id           uuid primary key default gen_random_uuid(),
  full_name    text not null,
  badge_number text,
  email        text not null,
  phone        text,
  note         text,
  ip           text,
  status       text not null default 'pending' check (status in ('pending','approved','declined')),
  invite_code  text,
  handled_by   uuid references public.profiles(id) on delete set null,
  handled_at   timestamptz,
  created_at   timestamptz not null default now()
);
alter table public.invite_requests add column if not exists alerted_at timestamptz;  -- when the board got a phone alert about it

alter table public.events          enable row level security;
alter table public.resources       enable row level security;
alter table public.reps            enable row level security;
alter table public.invite_requests enable row level security;
do $$ declare t text; begin
  foreach t in array array['events','resources','reps'] loop
    execute format('drop policy if exists "%s read" on public.%I', t, t);
    execute format('drop policy if exists "%s write" on public.%I', t, t);
    execute format('create policy "%s read" on public.%I for select using (public.is_member())', t, t);
    execute format('create policy "%s write" on public.%I for all using (public.is_board()) with check (public.is_board())', t, t);
  end loop;
end $$;
-- Board-only events are hidden from members.
drop policy if exists "events read" on public.events;
create policy "events read" on public.events for select using (public.is_member() and (audience = 'all' or public.is_board()));
drop policy if exists "invite requests read" on public.invite_requests;
create policy "invite requests read" on public.invite_requests for select using (public.is_board());

-- Record board changes to these lists in the audit log.
create or replace function public.log_list_change() returns trigger
language plpgsql security definer set search_path = public as $$
declare r jsonb := to_jsonb(coalesce(new, old));
begin
  -- The automatic reminder stamp isn't a board change; don't log it.
  if tg_op = 'UPDATE' and (to_jsonb(new) - 'reminded_at') = (to_jsonb(old) - 'reminded_at') then return null; end if;
  perform public.log_action(tg_table_name || '.' || lower(tg_op), jsonb_build_object('item', coalesce(r->>'title', r->>'name')));
  return null;
end $$;
drop trigger if exists events_logged on public.events;
create trigger events_logged after insert or update or delete on public.events for each row execute function public.log_list_change();
drop trigger if exists resources_logged on public.resources;
create trigger resources_logged after insert or update or delete on public.resources for each row execute function public.log_list_change();
drop trigger if exists reps_logged on public.reps;
create trigger reps_logged after insert or update or delete on public.reps for each row execute function public.log_list_change();

-- Anyone (not signed in) can ask for an invite. Limited to stop spam.
-- Whose QR code brought them in. Each member gets a short random tag that rides along in their QR code and link.
-- The tag says nothing about the person and grants no access.
create table if not exists public.referral_codes (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  code    text not null unique
);
alter table public.referral_codes enable row level security;  -- no policies: only the functions below use it
alter table public.invite_requests add column if not exists referred_by uuid references public.profiles(id) on delete set null;

-- Joined with an employee number after opening someone's QR code (no invite request to carry the credit).
create table if not exists public.referral_joins (
  user_id     uuid primary key references public.profiles(id) on delete cascade,
  referred_by uuid not null references public.profiles(id) on delete cascade,
  at          timestamptz not null default now()
);
alter table public.referral_joins enable row level security;  -- no policies: only functions use it

create or replace function public.my_referral_code() returns text
language plpgsql security definer set search_path = public as $$
declare v text;
begin
  if not public.is_member() then raise exception 'Please sign in first.'; end if;
  insert into public.referral_codes(user_id, code)
  values (auth.uid(), upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8))) on conflict (user_id) do nothing;
  select code into v from public.referral_codes where user_id = auth.uid();
  return v;
end $$;
revoke all on function public.my_referral_code() from public, anon;
grant execute on function public.my_referral_code() to authenticated;

drop function if exists public.request_invite(text, text, text, text, text);
create or replace function public.request_invite(p_name text, p_badge text, p_email text, p_phone text default null, p_note text default null, p_ref text default null)
returns void language plpgsql security definer set search_path = public as $$
declare v_ip text := public.request_ip();
begin
  p_name := left(trim(coalesce(p_name, '')), 120); p_email := lower(left(trim(coalesce(p_email, '')), 200));
  if length(p_name) < 2 then raise exception 'Please enter your full name.'; end if;
  if p_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Please enter a valid email address.'; end if;
  if length(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g')) < 10 then raise exception 'Please enter your mobile phone number.'; end if;
  -- Same answer whether or not the email has an account, so this can't be used to find out who's a member.
  if exists (select 1 from public.profiles where lower(email) = p_email)
     or exists (select 1 from public.invite_requests where email = p_email and status = 'pending') then
    return;
  end if;
  if (select count(*) from public.invite_requests where ip is not distinct from v_ip and created_at > now() - interval '1 hour') >= 40  -- a whole shift can share one station Wi-Fi address
     or (select count(*) from public.invite_requests where status = 'pending') >= 400 then
    raise exception 'Too many requests right now. Please try again later or contact a board member.';
  end if;
  insert into public.invite_requests(full_name, badge_number, email, phone, note, ip, referred_by)
  values (p_name, nullif(left(trim(p_badge), 30), ''), p_email, nullif(left(trim(p_phone), 30), ''), nullif(left(trim(p_note), 500), ''), v_ip,
          (select rc.user_id from public.referral_codes rc join public.profiles p on p.id = rc.user_id and p.active where rc.code = upper(trim(p_ref))));
end $$;
revoke execute on function public.request_invite(text, text, text, text, text, text) from public;
grant execute on function public.request_invite(text, text, text, text, text, text) to anon, authenticated;

-- Administrators: how many people each member brought in. "Joined" = approved AND created their account.
-- The row with no user_id is the poster and any untagged link. personal = joined from an invite that person made by hand.
create or replace function public.referral_stats()
returns table(user_id uuid, name text, requests bigint, waiting bigint, joined bigint, personal bigint, joined_names text[])
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Administrators only.'; end if;
  return query
  with req as (
    select r.referred_by uid, count(*) n, count(*) filter (where r.status = 'pending') w, count(j.id) j,
           array_agg(j.full_name order by j.created_at desc) filter (where j.id is not null) names
      from public.invite_requests r
      left join public.invite_codes ic on ic.code = r.invite_code
      left join public.profiles j on j.id = ic.used_by
     group by r.referred_by),
  per as (
    select ic.created_by uid, count(*) n, array_agg(j.full_name order by j.created_at desc) names
      from public.invite_codes ic join public.profiles j on j.id = ic.used_by
     where ic.created_by is not null and ic.created_by <> j.id
       and not exists (select 1 from public.invite_requests r where r.invite_code = ic.code)
     group by ic.created_by),
  emp as (
    select rj.referred_by uid, count(*) n, array_agg(j.full_name order by j.created_at desc) names
      from public.referral_joins rj join public.profiles j on j.id = rj.user_id group by rj.referred_by),
  who as (select req.uid from req union select per.uid from per union select emp.uid from emp)
  select who.uid, p.full_name, coalesce(req.n, 0), coalesce(req.w, 0), coalesce(req.j, 0) + coalesce(emp.n, 0), coalesce(per.n, 0),
         coalesce(req.names, '{}') || coalesce(emp.names, '{}') || coalesce(per.names, '{}')
    from who
    left join req on req.uid is not distinct from who.uid
    left join per on per.uid = who.uid
    left join emp on emp.uid = who.uid
    left join public.profiles p on p.id = who.uid
   order by coalesce(req.j, 0) + coalesce(emp.n, 0) + coalesce(per.n, 0) desc, coalesce(req.n, 0) desc, p.full_name;
end $$;
revoke all on function public.referral_stats() from public, anon;
grant execute on function public.referral_stats() to authenticated;

-- Board: approve (creates a one-time member invite code) or decline.
create or replace function public.handle_invite_request(p_id uuid, p_approve boolean) returns text
language plpgsql security definer set search_path = public as $$
declare r public.invite_requests%rowtype; v_code text;
begin
  if not public.is_board() then raise exception 'Only board members can do this.'; end if;
  select * into r from public.invite_requests where id = p_id for update;
  if not found then raise exception 'Request not found.'; end if;
  if r.status <> 'pending' then raise exception 'This request was already handled.'; end if;
  if p_approve then
    insert into public.invite_codes(code, full_name, badge_number, role, created_by, email)
    values (public.random_code(), r.full_name, r.badge_number, 'member', auth.uid(), r.email) returning code into v_code;
  end if;
  update public.invite_requests set status = case when p_approve then 'approved' else 'declined' end,
         invite_code = v_code, handled_by = auth.uid(), handled_at = now() where id = p_id;
  perform public.log_action(case when p_approve then 'invite_request.approved' else 'invite_request.declined' end, jsonb_build_object('name', r.full_name));
  return v_code;
end $$;
revoke execute on function public.handle_invite_request(uuid, boolean) from public, anon;
grant execute on function public.handle_invite_request(uuid, boolean) to authenticated;

-- =====================================================================
-- 13. IA REP COVERAGE
--     The board member who enters a new IA asks chosen board members (or the
--     whole board) to cover the interview. The first to accept becomes the rep.
-- =====================================================================
create table if not exists public.ia_rep_requests (
  case_id      uuid not null references public.ia_cases(id) on delete cascade,
  user_id      uuid not null references public.profiles(id) on delete cascade,
  response     text not null default 'pending' check (response in ('pending','accepted','declined','closed')),
  asked_at     timestamptz not null default now(),
  responded_at timestamptz,
  primary key (case_id, user_id)
);
alter table public.ia_rep_requests enable row level security;
drop policy if exists "rep requests read" on public.ia_rep_requests;
create policy "rep requests read" on public.ia_rep_requests for select using (public.can_see_case(case_id));

-- Ask board members to cover. p_users null = the whole board. Returns how many were newly asked.
create or replace function public.request_rep(p_case uuid, p_users uuid[] default null) returns int
language plpgsql security definer set search_path = public as $$
declare c record; n int;
begin
  if not public.is_board() then raise exception 'Board members only.'; end if;
  if not public.can_see_case(p_case) then raise exception 'This case was not found.'; end if;
  select * into c from public.ia_cases where id = p_case for update;
  if not found then raise exception 'This case was not found.'; end if;
  if c.rep_id is not null then raise exception 'This IA already has a rep.'; end if;
  insert into public.ia_rep_requests(case_id, user_id)
  select p_case, p.id from public.profiles p
   where p.active and p.role in ('board','admin') and p.id <> auth.uid()
     and (p_users is null or p.id = any(p_users))
     and (p_users is not null or not c.exec_only or public.exec_title(p.title))
  on conflict (case_id, user_id) do nothing;
  get diagnostics n = row_count;
  update public.ia_cases set coverage = 'requested', coverage_requested_by = auth.uid(), coverage_requested_at = now() where id = p_case;
  insert into public.ia_history(case_id, actor_id, action, changes)
  values (p_case, auth.uid(), 'rep_requested', jsonb_build_object('asked', n, 'whole_board', p_users is null));
  return n;
end $$;

-- Answer a request. Returns 'assigned', 'already_covered', 'declined' or 'nobody' (everyone asked said no).
create or replace function public.respond_rep_request(p_case uuid, p_accept boolean) returns text
language plpgsql security definer set search_path = public as $$
declare c record; r record;
begin
  if not public.is_board() then raise exception 'Board members only.'; end if;
  select * into r from public.ia_rep_requests where case_id = p_case and user_id = auth.uid();
  if not found then raise exception 'You were not asked to cover this IA.'; end if;
  select * into c from public.ia_cases where id = p_case for update;
  if c.rep_id is not null then
    update public.ia_rep_requests set response = 'closed', responded_at = coalesce(responded_at, now())
     where case_id = p_case and user_id = auth.uid() and response = 'pending';
    return case when c.rep_id = auth.uid() then 'assigned' else 'already_covered' end;
  end if;
  if p_accept then
    update public.ia_rep_requests set response = 'accepted', responded_at = now() where case_id = p_case and user_id = auth.uid();
    update public.ia_cases set rep_id = auth.uid(), rep_name = null where id = p_case;  -- trigger marks it covered and closes the rest
    return 'assigned';
  end if;
  update public.ia_rep_requests set response = 'declined', responded_at = now() where case_id = p_case and user_id = auth.uid();
  if not exists (select 1 from public.ia_rep_requests where case_id = p_case and response = 'pending') then return 'nobody'; end if;
  return 'declined';
end $$;
revoke all on function public.request_rep(uuid, uuid[]) from public, anon;
revoke all on function public.respond_rep_request(uuid, boolean) from public, anon;
grant execute on function public.request_rep(uuid, uuid[]) to authenticated;
grant execute on function public.respond_rep_request(uuid, boolean) to authenticated;

-- =====================================================================
-- 14. SENIORITY DATES
--     The seniority lists are loaded privately (board can read them). Members
--     enter their own seniority date; it is compared with the list without
--     ever showing the list's date to the member.
-- =====================================================================
create table if not exists public.seniority_list (
  id             bigint generated always as identity primary key,
  list_name      text not null,
  rank           int,
  raw_name       text not null,
  last_names     text[] not null,
  first_name     text,
  seniority_date date,
  company_date   date,
  list_updated   date
);
alter table public.seniority_list enable row level security;
drop policy if exists "seniority list read" on public.seniority_list;
create policy "seniority list read" on public.seniority_list for select using (public.is_board());

create or replace function public.norm_name(t text) returns text
language sql immutable as $$ select lower(regexp_replace(coalesce(t, ''), '[^A-Za-z]', '', 'g')) $$;

-- Find a person on the seniority lists and compare a date. Internal: returns the list's date too.
create or replace function public.seniority_lookup(p_name text, p_date date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  toks text[]; v_first text; v_lasts text[]; r record; best record; v_exact boolean := false;
begin
  select array_agg(t order by i) into toks
    from (select public.norm_name(x) t, i from unnest(regexp_split_to_array(trim(coalesce(p_name, '')), '[\s,]+')) with ordinality u(x, i)) z
   where t <> '' and t not in ('jr','sr','ii','iii','iv');
  if coalesce(array_length(toks, 1), 0) < 2 then return jsonb_build_object('status', 'not_on_list'); end if;
  v_first := toks[1]; v_lasts := toks[2:array_length(toks, 1)];
  for r in
    select s.*, public.norm_name(s.first_name) = v_first as exact_first
      from public.seniority_list s
     where exists (select 1 from unnest(s.last_names) l where public.norm_name(l) = any(v_lasts))
       and (public.norm_name(s.first_name) = v_first or left(public.norm_name(s.first_name), 1) = left(v_first, 1))
     order by (s.seniority_date = p_date) desc nulls last, (public.norm_name(s.first_name) = v_first) desc,
              case s.list_name when 'Road Patrol' then 1 when 'Sergeant' then 2 else 3 end
  loop
    best := r; exit;
  end loop;
  if best is null then return jsonb_build_object('status', 'not_on_list'); end if;
  return jsonb_build_object('status', case when best.seniority_date = p_date then 'matched' else 'differs' end,
                            'list', best.list_name, 'list_date', best.seniority_date);
end $$;
revoke all on function public.seniority_lookup(text, date) from public, anon, authenticated;

-- Save a member's seniority date with the comparison result.
create or replace function public.store_seniority(p_id uuid, p_date date) returns text
language plpgsql security definer set search_path = public as $$
declare v jsonb;
begin
  v := public.seniority_lookup((select full_name from public.profiles where id = p_id), p_date);
  update public.profiles set seniority_date = p_date, seniority_check = v->>'status',
         seniority_list_date = (v->>'list_date')::date, seniority_list_name = v->>'list'
   where id = p_id;
  return v->>'status';
end $$;
revoke all on function public.store_seniority(uuid, date) from public, anon, authenticated;

-- Before signing up: compare the date with the list (needs a valid, unused invite code).
-- Returns only matched / differs / not_on_list, never the list's date.
create or replace function public.check_seniority(p_code text, p_name text, p_date date) returns text
language plpgsql stable security definer set search_path = public as $$
declare inv public.invite_codes%rowtype;
begin
  select * into inv from public.invite_codes
   where code = upper(trim(coalesce(p_code, ''))) and used_by is null and not revoked and (expires_at is null or expires_at > now());
  if not found then raise exception 'INVALID_INVITE: This invite code is not valid or has already been used.'; end if;
  return public.seniority_lookup(coalesce(nullif(inv.full_name, ''), p_name), p_date)->>'status';
end $$;
revoke all on function public.check_seniority(text, text, date) from public;
grant execute on function public.check_seniority(text, text, date) to anon, authenticated;

-- Signed-in members: check (p_save false) or save (p_save true) their own date.
create or replace function public.my_seniority(p_date date, p_save boolean default false) returns text
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_member() then raise exception 'Members only.'; end if;
  if p_date is null or p_date < date '1960-01-01' or p_date > current_date then raise exception 'Please enter a valid date.'; end if;
  if not p_save then return public.seniority_lookup((select full_name from public.profiles where id = auth.uid()), p_date)->>'status'; end if;
  return public.store_seniority(auth.uid(), p_date);
end $$;
revoke all on function public.my_seniority(date, boolean) from public, anon;
grant execute on function public.my_seniority(date, boolean) to authenticated;

-- A message's recipient is fixed once sent.
create or replace function public.thread_lock_to() returns trigger
language plpgsql as $$
begin
  if new.to_user is distinct from old.to_user and old.to_user is not null then new.to_user := old.to_user; end if;
  if new.member_id is distinct from old.member_id then new.member_id := old.member_id; end if;
  new.to_exec := old.to_exec;
  return new;
end $$;
drop trigger if exists thread_lock_to on public.threads;
create trigger thread_lock_to before update on public.threads for each row execute function public.thread_lock_to();

-- ---------------------------------------------------------------------
-- 15. WHAT DO I DO NOW? (step-by-step guides for members)
--     Every member can read them. Board members can add and edit; admins delete.
--     The starter guides below are added only once, so board edits are never overwritten.
-- ---------------------------------------------------------------------
create table if not exists public.guides (
  id          uuid primary key default gen_random_uuid(),
  slug        text unique,
  title       text not null check (length(trim(title)) between 1 and 200),
  summary     text,
  icon        text,
  body        text not null default '' check (length(body) <= 50000),
  sort_order  int not null default 100,
  updated_at  timestamptz not null default now(),
  updated_by  uuid references public.profiles(id) on delete set null default auth.uid()
);
alter table public.guides add column if not exists audience text not null default 'all';
alter table public.guides drop constraint if exists guides_audience_check;
alter table public.guides add constraint guides_audience_check check (audience in ('all','board','exec'));
alter table public.guides enable row level security;
drop policy if exists "guides read"   on public.guides;
drop policy if exists "guides add"    on public.guides;
drop policy if exists "guides edit"   on public.guides;
drop policy if exists "guides delete" on public.guides;
create policy "guides read"   on public.guides for select using (public.is_member() and (audience = 'all' or (audience = 'board' and public.is_board()) or (audience = 'exec' and public.is_exec())));
create policy "guides add"    on public.guides for insert with check (public.is_board());
create policy "guides edit"   on public.guides for update using (public.is_board()) with check (public.is_board());
create policy "guides delete" on public.guides for delete using (public.is_admin());

create or replace function public.guides_track() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'DELETE' then
    perform public.log_action('guide.deleted', jsonb_build_object('title', old.title));
    return old;
  end if;
  new.updated_at := now();
  new.updated_by := coalesce(auth.uid(), new.updated_by);
  if auth.uid() is not null then
    perform public.log_action(case when tg_op = 'INSERT' then 'guide.added' else 'guide.edited' end, jsonb_build_object('title', new.title));
  end if;
  return new;
end $$;
drop trigger if exists guides_track on public.guides;
drop trigger if exists guides_track_del on public.guides;
create trigger guides_track before insert or update on public.guides for each row execute function public.guides_track();
create trigger guides_track_del after delete on public.guides for each row execute function public.guides_track();

insert into public.guides(slug, title, summary, icon, body, sort_order) values ($g$critical-incident$g$, $g$Officer-involved shooting or critical incident$g$, $g$You used deadly force, fired your weapon, or were in a use of force that caused death or serious injury.$g$, $g$🚨$g$, $g$!!# Tell command when they arrive
!! I'm OK.
!! I want a lawyer.
!! I want my Union Rep.

> Breathe. You are not alone. The union, a companion deputy and the Peer Support Team are there for you. Call the union as soon as you can.

## Right now, at the scene
1. Make the scene safe, secure any suspects, and get medical aid to anyone hurt once it's safe to do so. (KCSO Policy 4.5.5 §IV.C)
2. Give the **Public Safety Statement** only. It's a short, compelled statement for immediate safety: the type of force used, the direction and number of shots, where anyone is hurt, the suspect's description and direction of travel, and where victims and witnesses are. It is not used to judge whether your force was justified. (KCSO 4.5.5 §III.F and §IV.D.3)
3. Don't explain *why* you used force or give a full account at the scene. Politely say you'll give a full statement after you've spoken with the union and an attorney.
4. Keep your firearm or electronic control device (Taser) with you until investigators ask for it, then turn it over. You may be issued a replacement. (KCSO 4.5.5 §IV.C.3 and §IV.E.2)
5. Don't discuss the incident with anyone, including other deputies at the scene. A companion deputy will be assigned to help you with water, the restroom, privacy and calling your family, not to talk through what happened. (KCSO 4.5.5 §IV.D.6)

## Call the union
- Your supervisor is required to notify the union steward (KCSO 4.5.5 §IV.D.5.g), but don't wait. Call the union yourself.
- Ask the union about legal counsel **before** you give any statement beyond the Public Safety Statement.
- You may talk about the details only with your attorney, investigators, Union Representatives, licensed mental health professionals and immediate family as the law allows. (KCSO 3.3.4 §IV.B.6)

## What happens next
- You'll be placed on **paid critical incident leave**. It is non-disciplinary and you stay on full pay. (KCSO 3.3.4 §II and §III.D)
- There are two separate investigations: a **criminal** one, often by an outside agency such as Wyoming DPS, and an **administrative** one by Professional Standards. Garrity statements stay with the administrative side and are not shared with criminal investigators. (KCSO 4.5.5 §IV.E and §IV.F)
- In a criminal interview you have the same constitutional rights as any citizen, including the right to remain silent and to an attorney. (KCSO 4.5.5 §IV.H.2.a) See the **Garrity statement** guide.
- You'll be allowed to review your body camera and in-car video before any written statement. Ask for it. (KCSO 4.5.5 §IV.H.4)
- Your incident report is written at a time set by the Sheriff, not necessarily that night. (KCSO 4.5.5 §IV.H.3)
- While on leave, stay available during business hours for interviews, ask before traveling out of the region, send any media questions to the PIO, and don't post about the incident. (KCSO 3.3.4 §IV.B.6 and §IV.C)
- Return to full duty comes after the administrative review, the prosecutor's review, your EAP appointments and a readiness check with the Training Unit. (KCSO 4.5.5 Post-Critical Incident Support and KCSO 3.3.4 §IV.F)

## Take care of yourself and your family
- The Peer Support Team may come to the scene, and you can pick a peer team member to stay with you. Support conversations are confidential under state law (MCL 333.20982), and IA can't interview the team member about them. Talk about how you feel; save the facts for your attorney and the union. (KCSO 2.1.6 §IV.D and §IV.E)
- EAP (Encompass) is available to you and your immediate family. Using wellness services is not an admission of fault. (KCSO 2.1.6 §II and KCSO 3.3.4 §IV.D)
- Trouble sleeping, appetite changes, losing interest in things, or feeling on edge are normal reactions. Reach out to peer support or EAP if they don't ease. (KCSO 2.1.6 §III.B)$g$, 1) on conflict (slug) do nothing;
insert into public.guides(slug, title, summary, icon, body, sort_order) values ($g$ia$g$, $g$I got notified of an IA$g$, $g$You've been told you're the subject of an internal affairs investigation or asked to come in for an interview.$g$, $g$🛡️$g$, $g$> Being investigated doesn't mean you'll be disciplined. Call the union before the interview.

## Do this first
1. Call the union right away and tell them the date and time of the interview.
2. Ask what it's about. You have the right to be told the subject and the nature of the complaint before the interview (though not the specific rule). (CBA §2.4 B)
3. Ask whether it's **administrative** or **criminal**. If it could be criminal, read the **Garrity statement** guide.
4. Don't talk about it with coworkers or witnesses, and don't contact anyone involved in the investigation unless you're authorized to. (KCSO Policy 1.3.1 §IV.B)
5. Write down, for your Union Rep only: what happened, dates and times, who was there, and any reports or video.

## Your rights
- If you reasonably expect the interview could lead to discipline, you can have a FOPLC/Association representative with you. **You have to ask for one.** (CBA §2.4 A)
- You can have a short private meeting with your rep before the interview. (CBA §2.4 C)
- Your rep can help bring out favorable facts, clarify things, and point to other witnesses. (CBA §2.4 D)
- You have the right to a Union Rep at any hearing that could lead to suspension or discharge, including a pre-determination hearing. (CBA §15.11 B and KCSO 1.4.1 §IV.B)

## In the interview
- Answer honestly and completely. Dishonesty in an internal investigation can get you fired on its own. (KCSO 1.3.1 §IV.B)
- Answer only the question asked. If you don't remember, say so. Don't guess.
- You can ask for a short break to talk with your rep.

## What happens after
- Possible results range from corrective action (coaching or a counseling memo, which are not discipline) to a written verbal reprimand, written reprimand, suspension, demotion or termination. (KCSO 1.4.1 §IV.C)
- Discipline must be for just cause and given to you in writing. (CBA §15.11 A and D)
- You may be placed on paid or unpaid administrative leave during the investigation. (KCSO 3.3.4 §IV.G)
- If you're disciplined, read **Discipline or a grievance** right away. The deadlines are only days.$g$, 2) on conflict (slug) do nothing;
insert into public.guides(slug, title, summary, icon, body, sort_order) values ($g$garrity$g$, $g$Garrity statement$g$, $g$You're being ordered to answer questions about something that could also be a crime.$g$, $g$⚖️$g$, $g$> Garrity protects what you're **ordered** to say. It doesn't protect lying, and it may not cover a statement you give voluntarily. Call the union before you answer.

## What Garrity means
- If you're ordered to answer questions or face discipline or firing, those answers can't be used against you in a criminal case. (Garrity v. New Jersey, U.S. Supreme Court, 1967)
- Our contract makes this a written rule. When the matter could lead to criminal charges and the interview is only about your job, the employer must tell you your answers won't be used against you criminally, and that: (CBA §2.5)
  - you have the right to counsel or a FOPLC representative during questioning;
  - having them there won't, by itself, hurt your job;
  - you must answer fully and truthfully or be subject to discharge.

## Before you answer
1. Ask: **"Is this a criminal or an administrative interview?"** and **"Am I being ordered to answer?"**
2. Ask for your Union Rep or an attorney. (CBA §2.5 A)
3. In an administrative interview where criminal charges are possible, make sure you get the Garrity advisement before you answer, ideally in writing. Your rep will help with this.
4. In a **criminal** interview you have the same rights as any citizen: you can decline to answer and ask for an attorney. (KCSO Policy 4.5.5 §IV.H.2.a) Don't waive those rights without talking to an attorney.

## Good to know
- KCSO keeps Garrity statements with the internal investigators. They aren't shared with criminal investigators unless a court orders it. (KCSO 4.5.5 §IV.F.2 and §IV.F.3)
- Under Garrity you still have to answer truthfully. Dishonesty can get you fired and can be charged separately. (CBA §2.5 C and KCSO 1.3.1 §IV.B)
- A report or statement you give **voluntarily**, without being ordered, may not be protected. When criminal exposure is possible, talk to the union before writing or signing anything.
- The Public Safety Statement after a shooting is compelled and limited to immediate safety. See the **Officer-involved shooting** guide.$g$, 3) on conflict (slug) do nothing;
insert into public.guides(slug, title, summary, icon, body, sort_order) values ($g$discipline$g$, $g$Discipline or a grievance$g$, $g$You got a reprimand, suspension or discharge, or you think the contract was violated.$g$, $g$📄$g$, $g$> Deadlines are **days**, not weeks. If the union misses one, the grievance is lost. Call the union the same day. Saturdays, Sundays and holidays don't count toward the deadlines. (CBA §5.9 and §5.10)

## Suspended or fired
1. Call the union immediately.
2. A grievance over a suspension or discharge starts at Step 2. It must be filed within **7 days** of the written notice, and a meeting is held within 5 days after that. (CBA §5.8)
3. If you're discharged, you can talk with your Union Rep before you leave the building. (CBA §15.11 C)
4. You may be offered the chance to give up accrued time off instead of serving an unpaid suspension. Talk to the union before you agree. (CBA §15.11 H)

## Other contract violations: the steps
1. **Step 1:** talk to your lieutenant or immediate supervisor within **5 days**. You can bring a board member. (CBA §5.2)
2. **Step 2:** a board member writes up the grievance and gives it to the Sheriff within **7 days** of when it happened. You and your rep both sign it. The Sheriff answers in writing within 5 days of the meeting. (CBA §5.2)
3. **Step 3:** if that answer isn't satisfactory, the FOPLC can appeal within **15 days**. (CBA §5.2)
4. **Step 4:** the FOPLC can take it to arbitration within **30 days** of the Step 3 answer. (CBA §5.2)

## What to give the union
- Every piece of paper you were given, with dates.
- What happened, who was there, and what you want fixed.

## Good to know
- Discipline must be for just cause and given to you in writing. The union gets a copy of suspensions and discharges. (CBA §15.11 A and D)
- Coaching and counseling memos aren't discipline and can't be grieved. A counseling memo expires after 6 months. (CBA §15.11 G and KCSO Policy 1.4.1 §IV.C)
- If your record is free of discipline for 2 years, older infractions can't be used against you. (CBA §15.11 F)
- You can see your personnel file. (CBA §15.11 E)
- If the employer misses a deadline, the grievance moves to the next step automatically. (CBA §5.9)$g$, 4) on conflict (slug) do nothing;
insert into public.guides(slug, title, summary, icon, body, sort_order) values ($g$injury$g$, $g$Injured on duty$g$, $g$You were hurt at work, including during a use of force, or exposed to blood or body fluids.$g$, $g$🩹$g$, $g$> Report every injury, however small, as soon as you can. A minor injury can turn into a big claim later.

## Right now
1. Get medical care. For an emergency, go to the nearest emergency room. Otherwise go to Med-1, or to the hospital if you prefer. (KCSO Policy 2.1.5)
2. Tell your supervisor as soon as practical. (KCSO 2.1.5)
3. Before the end of your shift, unless you need emergency care, fill out the **OSHA 301** form and help your supervisor with the **FINCOR Supervisor Report**. Sign and date it. (KCSO 2.1.5)
4. **Exposed to blood or body fluids?** Tell your supervisor right away. A request to test the source person has to be made within **72 hours**, and you'll go to Med-1 for a blood draw. (KCSO 2.1.5, Bloodborne Pathogen Exposure)

## After every doctor visit
- Give your supervisor or the Road Patrol administrative assistant all the paperwork right away, including any work restrictions or a full-duty release. Go back to Med-1 for follow-up visits. (KCSO 2.1.5)

## Pay and benefits
- **Workers' comp supplement:** the County tops up your workers' comp to your regular pay for up to **26 weeks**, or **52 weeks** if you were hurt by gunshot or aggravated assault. After that, sick leave and then other accrued time can make up the difference. (CBA §9.11 A)
- **Health insurance** continues for your whole workers' comp leave if you were hurt in an assault, a crash, an arrest, a riot, a rescue, first aid, a search, a firearms injury or authorized training. Otherwise it continues for 12 months after your County-paid leave runs out. (CBA §9.11 B)
- Ask the union about Sickness & Accident and Long-Term Disability benefits. (CBA §12.15 and §12.16)

## Call the union if
- your claim is denied or delayed;
- you're discouraged from reporting an injury;
- light duty or returning to work becomes a problem.

A serious or traumatic injury can also be a critical incident. The Peer Support Team and EAP are there for you. (KCSO 2.1.6)$g$, 5) on conflict (slug) do nothing;


-- ---------------------------------------------------------------------
-- 16. EDIT THE SENIORITY LISTS (board only)
--     The lists live as text in doc_sections (what the board reads and
--     Ask the Contract searches). Removing or adding a person rewrites that
--     list's text with everyone renumbered, and keeps seniority_list (used
--     by the sign-up seniority-date check) in step.
-- ---------------------------------------------------------------------

-- "Smith-Jones (Doe) II, Robert A." -> last names {Smith, Jones, SmithJones, Doe}, first name Robert
create or replace function public.seniority_name_parts(p_raw text, out last_names text[], out first_name text)
language plpgsql immutable as $$
declare v_last text := split_part(coalesce(p_raw, ''), ',', 1);
        v_first text := trim(substring(coalesce(p_raw, '') from position(',' in coalesce(p_raw, '')) + 1));
        v_base text; v_par text[]; w text;
begin
  last_names := '{}';
  select coalesce(array_agg(trim(m[1])), '{}') into v_par from regexp_matches(v_last, '\(([^)]*)\)', 'g') m;
  v_base := trim(regexp_replace(regexp_replace(v_last, '\([^)]*\)', '', 'g'), '\m(jr|sr|ii|iii|iv)\.?\M', '', 'gi'));
  v_base := trim(regexp_replace(v_base, '\s+', ' ', 'g'));
  if v_base ~ '[- ]' then
    foreach w in array regexp_split_to_array(v_base, '[- ]+') loop if w <> '' then last_names := last_names || w; end if; end loop;
    last_names := last_names || regexp_replace(v_base, '[- ]+', '', 'g');
  elsif v_base <> '' then last_names := array[v_base];
  end if;
  foreach w in array v_par loop if w <> '' then last_names := last_names || w; end if; end loop;
  first_name := nullif(regexp_replace(split_part(v_first, ' ', 1), '[^A-Za-z''-]', '', 'g'), '');
end $$;

create or replace function public.seniority_edit(p_title text, p_action text, p_rank int, p_entry jsonb default null)
returns int language plpgsql security definer set search_path = public as $$
declare
  sec record; v_ids int[] := '{}'; v_rows text[] := '{}'; v_head1 text; v_head2 text; v_cite text; v_chunk boolean;
  v_line text; v_n int; v_pos int; v_new text; v_removed text; v_kind text; v_list text;
  i int; k int; e int; v_body text; v_id int; v_name text; v_d jsonb := coalesce(p_entry, '{}'::jsonb);
  np record; v_sd date; v_cd date; v_upd date;
begin
  if not public.is_board() then raise exception 'Only board members can edit the seniority lists.'; end if;
  for sec in select id, citation, body from public.doc_sections where source = 'Seniority' and title = p_title order by id loop
    v_ids := v_ids || sec.id;
    if v_head1 is null then
      v_head1 := split_part(sec.body, E'\n', 1); v_head2 := split_part(sec.body, E'\n', 2);
      v_cite := sec.citation; v_chunk := sec.citation ~ '\(rows ';
      if v_head2 ~ '^#: ' then v_head2 := null; end if;
    end if;
    foreach v_line in array string_to_array(sec.body, E'\n') loop
      if v_line ~ '^#: \d+ \| ' then v_rows := v_rows || regexp_replace(v_line, '^#: \d+ \| ', ''); end if;
    end loop;
  end loop;
  if v_head1 is null then raise exception 'That seniority list was not found.'; end if;
  v_n := coalesce(array_length(v_rows, 1), 0);
  v_kind := case when p_title like 'Road Patrol%' then 'road' when p_title like 'Sergeant%' then 'sgt'
                 when p_title like 'Dispatch hire%' then 'hire' else 'class' end;
  v_list := case v_kind when 'road' then 'Road Patrol' when 'sgt' then 'Sergeant' when 'hire' then 'Dispatch' end;

  if p_action = 'remove' then
    if p_rank is null or p_rank < 1 or p_rank > v_n then raise exception 'That position is not on the list.'; end if;
    v_removed := v_rows[p_rank];
    v_rows := v_rows[1:p_rank - 1] || v_rows[p_rank + 1:v_n];
    v_pos := p_rank;
  elsif p_action = 'add' then
    v_name := trim(regexp_replace(coalesce(v_d->>'name', ''), '[|\r\n]+', ' ', 'g'));
    if v_name !~ ',' or length(v_name) < 3 then raise exception 'Enter the name as Last, First (for example: Smith, Robert).'; end if;
    -- dates arrive as YYYY-MM-DD from the form and are stored as MM/DD/YYYY like the rest of the list
    if v_kind in ('road', 'sgt') and (nullif(v_d->>'union_date', '') is null or nullif(v_d->>'company_date', '') is null) then
      raise exception 'Enter the union date and company date.'; end if;
    if v_kind = 'sgt' and nullif(v_d->>'promotion_date', '') is null then raise exception 'Enter the promotion date.'; end if;
    if v_kind = 'hire' and nullif(v_d->>'hire_date', '') is null then raise exception 'Enter the hire date.'; end if;
    if v_kind = 'class' and nullif(v_d->>'seniority_date', '') is null then raise exception 'Enter the classification seniority date.'; end if;
    v_new := case v_kind
      when 'road' then concat_ws(' | ', 'Name: ' || v_name,
        'Company Date: ' || to_char((v_d->>'company_date')::date, 'MM/DD/YYYY'), 'Union Date: ' || to_char((v_d->>'union_date')::date, 'MM/DD/YYYY'),
        'Job Title: ' || nullif(trim(v_d->>'job_title'), ''), 'Division: ' || nullif(trim(v_d->>'division'), ''),
        'Area: ' || nullif(trim(v_d->>'area'), ''), 'Letter: ' || nullif(trim(v_d->>'letter'), ''))
      when 'sgt' then concat_ws(' | ', 'Name: ' || v_name,
        'Promotion Date: ' || to_char((v_d->>'promotion_date')::date, 'MM/DD/YYYY'),
        'Company Date: ' || to_char((v_d->>'company_date')::date, 'MM/DD/YYYY'), 'Union Date: ' || to_char((v_d->>'union_date')::date, 'MM/DD/YYYY'),
        'Job Title: ' || nullif(trim(v_d->>'job_title'), ''), 'Area: ' || nullif(trim(v_d->>'area'), ''), 'Letter: ' || nullif(trim(v_d->>'letter'), ''))
      when 'hire' then v_name || ' | hire date: ' || to_char((v_d->>'hire_date')::date, 'MM/DD/YYYY')
      else v_name || ' | seniority date: ' || to_char((v_d->>'seniority_date')::date, 'MM/DD/YYYY') end;
    v_new := regexp_replace(v_new, '[\r\n]+', ' ', 'g');
    v_pos := least(greatest(coalesce(p_rank, v_n + 1), 1), v_n + 1);
    v_rows := v_rows[1:v_pos - 1] || v_new || v_rows[v_pos:v_n];
  else
    raise exception 'Unknown action.';
  end if;

  -- Rewrite this list's text, renumbered. Long lists stay in sections of 15.
  delete from public.doc_sections where source = 'Seniority' and title = p_title;
  v_n := coalesce(array_length(v_rows, 1), 0);
  i := 1; k := 0;
  loop
    e := case when v_chunk then least(i + 14, v_n) else v_n end;
    v_body := v_head1 || coalesce(E'\n' || v_head2, '');
    for j in i..e loop v_body := v_body || E'\n#: ' || j || ' | ' || v_rows[j]; end loop;
    k := k + 1;
    v_id := case when k <= array_length(v_ids, 1) then v_ids[k] else (select max(id) + 1 from public.doc_sections) end;
    insert into public.doc_sections(id, source, citation, title, body)
    values (v_id, 'Seniority',
            case when v_chunk then regexp_replace(v_cite, ' \(rows [^)]*\)$', '') || ' (rows ' || i || '-' || greatest(e, i) || ')' else v_cite end,
            p_title, v_body);
    i := e + 1;
    exit when i > v_n;
  end loop;

  -- Keep the sign-up seniority check in step.
  if v_list is not null then
    if p_action = 'remove' then
      delete from public.seniority_list where list_name = v_list and rank = v_pos;
      update public.seniority_list set rank = rank - 1 where list_name = v_list and rank > v_pos;
    else
      select max(list_updated) into v_upd from public.seniority_list where list_name = v_list;
      update public.seniority_list set rank = rank + 1 where list_name = v_list and rank >= v_pos;
      np := public.seniority_name_parts(v_name);
      v_sd := case when v_kind = 'hire' then (v_d->>'hire_date')::date else (v_d->>'union_date')::date end;
      v_cd := case when v_kind = 'hire' then null else (v_d->>'company_date')::date end;
      insert into public.seniority_list(list_name, rank, raw_name, last_names, first_name, seniority_date, company_date, list_updated)
      values (v_list, v_pos, v_name, np.last_names, np.first_name, v_sd, v_cd, v_upd);
    end if;
  end if;

  perform public.log_action(case when p_action = 'remove' then 'seniority.removed' else 'seniority.added' end,
    jsonb_build_object('list', p_title, 'position', v_pos,
      'person', coalesce(v_name, regexp_replace(split_part(v_removed, ' | ', 1), '^Name: ', ''))));
  return v_n;
end $$;
revoke execute on function public.seniority_edit(text, text, int, jsonb) from public, anon;
grant execute on function public.seniority_edit(text, text, int, jsonb) to authenticated;

-- =====================================================================
-- 17. MEMBER RECORD (admins only): vote participation and IA history
-- =====================================================================
-- Vote participation counts only WHETHER a member voted (from the voter
-- list), never how they voted: choices are not stored with names.

-- Does an IA case's member name look like this member? Same last name, and
-- the same first name, a shortened form (Rob / Robert), or their preferred name.
create or replace function public.ia_name_match(p_case text, p_full text, p_pref text) returns boolean
language sql immutable set search_path = public as $$
  with c as (select regexp_split_to_array(lower(regexp_replace(trim(coalesce(p_case,'')), '[^A-Za-z\s-]', '', 'g')), '\s+') t),
       m as (select regexp_split_to_array(lower(regexp_replace(trim(coalesce(p_full,'')), '[^A-Za-z\s-]', '', 'g')), '\s+') t,
                    split_part(lower(trim(coalesce(p_pref,''))), ' ', 1) pf)
  select coalesce(array_length(c.t,1) >= 2 and array_length(m.t,1) >= 2
    and c.t[array_length(c.t,1)] = m.t[array_length(m.t,1)]
    and (c.t[1] = m.t[1]
         or (length(c.t[1]) >= 3 and length(m.t[1]) >= 3 and (c.t[1] like m.t[1] || '%' or m.t[1] like c.t[1] || '%'))
         or (m.pf <> '' and c.t[1] = m.pf)), false)
  from c, m
$$;

create or replace function public.member_record(p_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v_p public.profiles; v_votes jsonb; v_cases jsonb; v_sugg jsonb; v_unl jsonb;
begin
  if not public.is_admin() then raise exception 'Only an administrator can see member records.'; end if;
  select * into v_p from public.profiles where id = p_id;
  if v_p.id is null then raise exception 'Member not found.'; end if;

  -- Every vote that had opened and was still open on or after the day they joined.
  select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'title', x.title,
           'closes_at', coalesce(x.closed_early_at, x.closes_at),
           'open', coalesce(x.closed_early_at, x.closes_at) > now(),
           'voted', exists (select 1 from public.poll_voters v where v.poll_id = x.id and v.user_id = p_id))
         order by coalesce(x.closed_early_at, x.closes_at) desc), '[]'::jsonb)
    into v_votes
    from public.polls x
   where x.opens_at <= now()
     and coalesce(x.closed_early_at, x.closes_at) >= date_trunc('day', v_p.created_at);

  select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'member_name', c.member_name, 'case_date', c.case_date,
           'ia_number', c.ia_number, 'nature', c.nature, 'punishment', c.punishment, 'status', c.status)
         order by c.case_date desc nulls last), '[]'::jsonb)
    into v_cases from public.ia_cases c where c.member_id = p_id and public.can_see_case(c.id);

  select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'member_name', c.member_name, 'case_date', c.case_date,
           'ia_number', c.ia_number, 'nature', c.nature) order by c.case_date desc nulls last), '[]'::jsonb)
    into v_sugg from public.ia_cases c
   where c.member_id is null and public.ia_name_match(c.member_name, v_p.full_name, v_p.preferred_name) and public.can_see_case(c.id);

  select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'member_name', c.member_name, 'case_date', c.case_date,
           'ia_number', c.ia_number) order by c.member_name, c.case_date), '[]'::jsonb)
    into v_unl from public.ia_cases c where c.member_id is null and public.can_see_case(c.id);

  return jsonb_build_object('joined', v_p.created_at, 'votes', v_votes, 'cases', v_cases,
                            'suggestions', v_sugg, 'unlinked', v_unl);
end $$;

-- Link (or unlink, with p_member null) an IA case to a member's account.
create or replace function public.ia_link_member(p_case uuid, p_member uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v_name text;
begin
  if not public.is_admin() then raise exception 'Only an administrator can link IA cases to members.'; end if;
  if p_member is not null and not exists (select 1 from public.profiles where id = p_member) then raise exception 'Member not found.'; end if;
  if not public.can_see_case(p_case) then raise exception 'IA case not found.'; end if;
  update public.ia_cases set member_id = p_member where id = p_case returning member_name into v_name;
  if v_name is null then raise exception 'IA case not found.'; end if;
  perform public.log_action(case when p_member is null then 'ia.unlinked' else 'ia.linked' end,
    jsonb_build_object('case', p_case, 'case_member', v_name,
                       'member', (select full_name from public.profiles where id = p_member)));
end $$;

revoke all on function public.member_record(uuid) from public, anon;
revoke all on function public.ia_link_member(uuid, uuid) from public, anon;
grant execute on function public.member_record(uuid) to authenticated;
grant execute on function public.ia_link_member(uuid, uuid) to authenticated;

-- =====================================================================
-- 18. PROFILE PHOTOS
-- =====================================================================
-- Each member may upload one photo to the private 'people' bucket under
-- members/<their id>/. Signed-in members can see photos; only the owner
-- (or an admin) can add or remove theirs.
alter table public.profiles add column if not exists avatar_path text;

create or replace view public.member_directory as
  select id, full_name, role, title, preferred_name, public.display_name(full_name, preferred_name) as display_name, avatar_path, job
  from public.profiles where active and public.is_member();

create or replace function public.set_my_avatar(p_path text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not public.is_member() then raise exception 'Not allowed.'; end if;
  if p_path is not null and p_path not like 'members/' || auth.uid()::text || '/%' then raise exception 'That photo is not yours.'; end if;
  update public.profiles set avatar_path = p_path where id = auth.uid();
end $$;
revoke all on function public.set_my_avatar(text) from public, anon;
grant execute on function public.set_my_avatar(text) to authenticated;

drop policy if exists "own photo add"    on storage.objects;
drop policy if exists "own photo remove" on storage.objects;
create policy "own photo add" on storage.objects for insert
  with check (bucket_id = 'people' and public.is_member()
              and (storage.foldername(name))[1] = 'members' and (storage.foldername(name))[2] = auth.uid()::text);
create policy "own photo remove" on storage.objects for delete
  using (bucket_id = 'people' and (storage.foldername(name))[1] = 'members'
         and ((storage.foldername(name))[2] = auth.uid()::text or public.is_admin()));

-- =====================================================================
-- 19. BOARD CHAT: topics only board members and admins can see
-- =====================================================================
create table if not exists public.board_topics (
  id                uuid primary key default gen_random_uuid(),
  title             text not null check (length(trim(title)) between 1 and 200),
  created_by        uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at        timestamptz not null default now(),
  last_activity_at  timestamptz not null default now(),
  last_message_by   uuid references public.profiles(id) on delete set null,
  message_count     int not null default 0
);
create table if not exists public.board_posts (
  id         uuid primary key default gen_random_uuid(),
  topic_id   uuid not null references public.board_topics(id) on delete cascade,
  author_id  uuid references public.profiles(id) on delete set null default auth.uid(),
  body       text not null check (length(trim(body)) between 1 and 5000),
  created_at timestamptz not null default now()
);
create index if not exists board_posts_topic on public.board_posts(topic_id, created_at);
create table if not exists public.board_reads (
  user_id  uuid not null references public.profiles(id) on delete cascade default auth.uid(),
  topic_id uuid not null references public.board_topics(id) on delete cascade,
  read_at  timestamptz not null default now(),
  muted    boolean not null default false,
  primary key (user_id, topic_id)
);
-- Executive board topics: only the President, Vice President, Secretary and Treasurer see them.
alter table public.board_topics add column if not exists audience text not null default 'board';
alter table public.board_topics drop constraint if exists board_topics_audience_check;
alter table public.board_topics add constraint board_topics_audience_check check (audience in ('board', 'exec'));
alter table public.board_topics enable row level security;
alter table public.board_posts  enable row level security;
alter table public.board_reads  enable row level security;

drop policy if exists "bt read" on public.board_topics;   drop policy if exists "bt add" on public.board_topics;
drop policy if exists "bt edit" on public.board_topics;   drop policy if exists "bt remove" on public.board_topics;
drop policy if exists "bp read" on public.board_posts;    drop policy if exists "bp add" on public.board_posts;
drop policy if exists "bp remove" on public.board_posts;
drop policy if exists "br own" on public.board_reads;
create policy "bt read"   on public.board_topics for select using (public.is_board() and (audience = 'board' or public.is_exec()));
create policy "bt add"    on public.board_topics for insert with check (public.is_board() and created_by = auth.uid() and (audience = 'board' or public.is_exec()));
create policy "bt edit"   on public.board_topics for update using (public.is_board() and (audience = 'board' or public.is_exec()) and (created_by = auth.uid() or public.is_admin())) with check (public.is_board() and (audience = 'board' or public.is_exec()));
create policy "bt remove" on public.board_topics for delete using ((audience = 'board' or public.is_exec()) and (public.is_admin() or (public.is_board() and created_by = auth.uid())));
-- Posts follow their topic: if you can't see the topic, you can't read or add to it.
create policy "bp read"   on public.board_posts for select using (public.is_board() and exists (select 1 from public.board_topics t where t.id = topic_id));
create policy "bp add"    on public.board_posts for insert with check (public.is_board() and author_id = auth.uid() and exists (select 1 from public.board_topics t where t.id = topic_id));
create policy "bp remove" on public.board_posts for delete using (exists (select 1 from public.board_topics t where t.id = topic_id) and (public.is_admin() or (public.is_board() and author_id = auth.uid())));
create policy "br own"    on public.board_reads for all using (user_id = auth.uid() and public.is_board()) with check (user_id = auth.uid() and public.is_board());

-- Keep each topic's "last activity" current; mark it read for the person who posted.
create or replace function public.board_post_after() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    update public.board_topics set last_activity_at = new.created_at, last_message_by = new.author_id, message_count = message_count + 1 where id = new.topic_id;
    insert into public.board_reads(user_id, topic_id, read_at) values (new.author_id, new.topic_id, new.created_at)
      on conflict (user_id, topic_id) do update set read_at = excluded.read_at;
  else
    update public.board_topics set message_count = greatest(message_count - 1, 0) where id = old.topic_id;
  end if;
  return null;
end $$;
drop trigger if exists board_post_after on public.board_posts;
create trigger board_post_after after insert or delete on public.board_posts for each row execute function public.board_post_after();

-- Topics with messages from someone else since I last opened them.
create or replace function public.board_chat_unread() returns int
language sql stable security definer set search_path = public as $$
  select case when not public.is_board() then 0 else (
    select count(*)::int from public.board_topics t
      left join public.board_reads r on r.topic_id = t.id and r.user_id = auth.uid()
     where t.message_count > 0 and t.last_message_by is distinct from auth.uid() and (t.audience = 'board' or public.is_exec())
       and t.last_activity_at > coalesce(r.read_at, '-infinity'::timestamptz)) end
$$;
revoke all on function public.board_chat_unread() from public, anon;
grant execute on function public.board_chat_unread() to authenticated;
grant select, insert, update, delete on public.board_topics, public.board_posts, public.board_reads to authenticated;

-- Board chat polls: a post can carry a poll (2-6 choices). Names are shown, like a show of hands.
alter table public.board_posts add column if not exists poll_options   text[];
alter table public.board_posts add column if not exists poll_multi     boolean not null default false;
alter table public.board_posts add column if not exists poll_closes_at timestamptz;
alter table public.board_posts add column if not exists poll_closed_at timestamptz;
alter table public.board_posts drop constraint if exists board_posts_poll_check;
alter table public.board_posts add constraint board_posts_poll_check check (poll_options is null or array_length(poll_options, 1) between 2 and 6);
create table if not exists public.board_poll_votes (
  post_id  uuid not null references public.board_posts(id) on delete cascade,
  user_id  uuid not null references public.profiles(id) on delete cascade default auth.uid(),
  choice   int  not null check (choice between 0 and 5),
  voted_at timestamptz not null default now(),
  primary key (post_id, user_id, choice)
);
alter table public.board_poll_votes enable row level security;
drop policy if exists "bpv read" on public.board_poll_votes;
create policy "bpv read" on public.board_poll_votes for select using (public.is_board() and exists (select 1 from public.board_posts p where p.id = post_id));
grant select on public.board_poll_votes to authenticated;

-- New polls can't start out closed.
create or replace function public.board_post_poll_guard() returns trigger
language plpgsql as $$
begin
  if current_user = 'authenticated' then new.poll_closed_at := null; end if;
  if new.poll_options is not null then
    new.poll_options := array(select trim(o) from unnest(new.poll_options) o);
    if exists (select 1 from unnest(new.poll_options) o where length(o) not between 1 and 200) then raise exception 'Each choice needs 1 to 200 characters.'; end if;
  end if;
  if new.poll_options is null then new.poll_multi := false; new.poll_closes_at := null; end if;
  return new;
end $$;
drop trigger if exists board_post_poll_guard on public.board_posts;
create trigger board_post_poll_guard before insert on public.board_posts for each row execute function public.board_post_poll_guard();

-- Vote (or change your vote). An empty list clears your answer.
create or replace function public.board_poll_vote(p_post uuid, p_choices int[]) returns void
language plpgsql security definer set search_path = public as $$
declare p record; n int;
begin
  if not public.is_board() then raise exception 'Board members only.'; end if;
  select bp.* into p from public.board_posts bp join public.board_topics t on t.id = bp.topic_id
   where bp.id = p_post and (t.audience = 'board' or public.is_exec());
  if not found or p.poll_options is null then raise exception 'This poll was not found.'; end if;
  if p.poll_closed_at is not null or (p.poll_closes_at is not null and p.poll_closes_at <= now()) then raise exception 'This poll is closed.'; end if;
  p_choices := coalesce(array(select distinct x from unnest(p_choices) x order by x), '{}');
  n := coalesce(array_length(p_choices, 1), 0);
  if n > 1 and not p.poll_multi then raise exception 'Pick one choice.'; end if;
  if exists (select 1 from unnest(p_choices) x where x < 0 or x >= array_length(p.poll_options, 1)) then raise exception 'That choice is not on this poll.'; end if;
  delete from public.board_poll_votes where post_id = p_post and user_id = auth.uid();
  insert into public.board_poll_votes(post_id, user_id, choice) select p_post, auth.uid(), x from unnest(p_choices) x;
end $$;

-- The person who made the poll (or an admin) closes it.
create or replace function public.board_poll_close(p_post uuid) returns void
language plpgsql security definer set search_path = public as $$
declare p record;
begin
  select bp.* into p from public.board_posts bp join public.board_topics t on t.id = bp.topic_id
   where bp.id = p_post and public.is_board() and (t.audience = 'board' or public.is_exec());
  if not found or p.poll_options is null then raise exception 'This poll was not found.'; end if;
  if p.author_id is distinct from auth.uid() and not public.is_admin() then raise exception 'Only the person who made the poll can close it.'; end if;
  update public.board_posts set poll_closed_at = coalesce(poll_closed_at, now()) where id = p_post;
end $$;
revoke all on function public.board_poll_vote(uuid, int[]) from public, anon;
revoke all on function public.board_poll_close(uuid) from public, anon;
grant execute on function public.board_poll_vote(uuid, int[]) to authenticated;
grant execute on function public.board_poll_close(uuid) to authenticated;

-- =====================================================================
-- 21. SURVEYS (e.g. bargaining survey): anonymous, one response per member
-- =====================================================================
create table if not exists public.surveys (
  id          uuid primary key default gen_random_uuid(),
  title       text not null check (length(trim(title)) between 1 and 200),
  intro       text check (intro is null or length(intro) <= 4000),
  questions   jsonb not null default '[]'::jsonb,
  status      text not null default 'draft' check (status in ('draft', 'open', 'closed')),
  opened_at   timestamptz,
  closes_at   timestamptz,
  closed_at   timestamptz,
  created_by  uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now()
);
-- Who has answered (so each member answers once). Kept apart from the answers.
create table if not exists public.survey_takers (
  survey_id uuid not null references public.surveys(id) on delete cascade,
  user_id   uuid not null references public.profiles(id) on delete cascade,
  primary key (survey_id, user_id)
);
-- The answers. No member id and no time stamp, so they can't be matched to a person.
create table if not exists public.survey_responses (
  id        uuid primary key default gen_random_uuid(),
  survey_id uuid not null references public.surveys(id) on delete cascade,
  answers   jsonb not null
);
create index if not exists survey_responses_survey on public.survey_responses(survey_id);
alter table public.surveys          enable row level security;
alter table public.survey_takers    enable row level security;
alter table public.survey_responses enable row level security;
drop policy if exists "survey read"   on public.surveys;
drop policy if exists "survey add"    on public.surveys;
drop policy if exists "survey edit"   on public.surveys;
drop policy if exists "survey remove" on public.surveys;
drop policy if exists "survey taker own" on public.survey_takers;
drop policy if exists "survey answers board" on public.survey_responses;
create policy "survey read"   on public.surveys for select using (public.is_board() or (public.is_member() and status <> 'draft'));
create policy "survey add"    on public.surveys for insert with check (public.is_board() and created_by = auth.uid() and status = 'draft');
create policy "survey edit"   on public.surveys for update using (public.is_board()) with check (public.is_board());
create policy "survey remove" on public.surveys for delete using (public.is_admin() or (public.is_board() and status = 'draft' and created_by = auth.uid()));
create policy "survey taker own" on public.survey_takers for select using (user_id = auth.uid());
create policy "survey answers board" on public.survey_responses for select using (public.is_board());
grant select, insert, update, delete on public.surveys to authenticated;
grant select on public.survey_takers, public.survey_responses to authenticated;

-- Questions can only change while the survey is a draft; opening/closing stamps the times.
create or replace function public.survey_guard() returns trigger
language plpgsql as $$
declare q jsonb; t text;
begin
  if tg_op = 'UPDATE' and old.status <> 'draft' and new.questions is distinct from old.questions then
    raise exception 'Questions can''t be changed after the survey opens.';
  end if;
  if tg_op = 'UPDATE' and old.status = 'closed' and new.status <> 'closed' then raise exception 'A closed survey can''t be reopened.'; end if;
  if tg_op = 'UPDATE' and old.status = 'open' and new.status = 'draft' then raise exception 'An open survey can''t go back to draft.'; end if;
  if jsonb_typeof(new.questions) <> 'array' or jsonb_array_length(new.questions) > 40 then raise exception 'A survey can have up to 40 questions.'; end if;
  for q in select * from jsonb_array_elements(new.questions) loop
    t := q->>'type';
    if t not in ('rank', 'single', 'multi', 'scale', 'text') or coalesce(length(trim(q->>'id')), 0) = 0 or coalesce(length(trim(q->>'text')), 0) not between 1 and 500 then
      raise exception 'Each question needs a type and wording.'; end if;
    if t in ('rank', 'single', 'multi') and (jsonb_typeof(q->'options') <> 'array' or jsonb_array_length(q->'options') not between 2 and 12) then
      raise exception 'Choice and ranking questions need 2 to 12 options.'; end if;
  end loop;
  if new.status = 'open' then
    if jsonb_array_length(new.questions) = 0 then raise exception 'Add at least one question before opening.'; end if;
    if tg_op = 'INSERT' or old.status <> 'open' then new.opened_at := now(); end if;
  end if;
  if new.status = 'closed' and (tg_op = 'INSERT' or old.status <> 'closed') then new.closed_at := now(); end if;
  return new;
end $$;
drop trigger if exists survey_guard on public.surveys;
create trigger survey_guard before insert or update on public.surveys for each row execute function public.survey_guard();

-- Is this survey taking answers right now?
create or replace function public.survey_is_open(s public.surveys) returns boolean
language sql stable as $$ select s.status = 'open' and (s.closes_at is null or s.closes_at > now()) $$;

-- Submit answers once. Checks every answer against its question.
create or replace function public.survey_submit(p_survey uuid, p_answers jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare s public.surveys; q jsonb; a jsonb; t text; opts jsonb; clean jsonb := '{}'::jsonb; n int;
begin
  if not public.is_member() then raise exception 'Members only.'; end if;
  select * into s from public.surveys where id = p_survey;
  if not found or not public.survey_is_open(s) then raise exception 'This survey isn''t open.'; end if;
  if exists (select 1 from public.survey_takers where survey_id = p_survey and user_id = auth.uid()) then raise exception 'You already answered this survey.'; end if;
  if jsonb_typeof(coalesce(p_answers, 'null'::jsonb)) <> 'object' then raise exception 'Answers are missing.'; end if;
  for q in select * from jsonb_array_elements(s.questions) loop
    t := q->>'type'; a := p_answers->(q->>'id'); opts := q->'options';
    if a is null or a = 'null'::jsonb or a = '""'::jsonb or a = '[]'::jsonb then
      if coalesce((q->>'required')::boolean, false) then raise exception 'Please answer: %', q->>'text'; end if;
      continue;
    end if;
    if t = 'single' then
      if jsonb_typeof(a) <> 'string' or not (opts ? (a #>> '{}')) then raise exception 'Invalid answer: %', q->>'text'; end if;
    elsif t = 'multi' then
      if jsonb_typeof(a) <> 'array' or exists (select 1 from jsonb_array_elements(a) x where jsonb_typeof(x) <> 'string' or not (opts ? (x #>> '{}'))) then raise exception 'Invalid answer: %', q->>'text'; end if;
      a := (select jsonb_agg(distinct x) from jsonb_array_elements(a) x);
    elsif t = 'rank' then
      select count(distinct x) into n from jsonb_array_elements(a) x where jsonb_typeof(a) = 'array' and opts ? (x #>> '{}');
      if jsonb_typeof(a) <> 'array' or n <> jsonb_array_length(opts) or jsonb_array_length(a) <> n then raise exception 'Please rank every item: %', q->>'text'; end if;
    elsif t = 'scale' then
      if jsonb_typeof(a) <> 'number' or (a #>> '{}')::numeric not in (1, 2, 3, 4, 5) then raise exception 'Invalid answer: %', q->>'text'; end if;
    elsif t = 'text' then
      if jsonb_typeof(a) <> 'string' then raise exception 'Invalid answer: %', q->>'text'; end if;
      a := to_jsonb(left(trim(a #>> '{}'), 2000));
    end if;
    clean := clean || jsonb_build_object(q->>'id', a);
  end loop;
  insert into public.survey_takers(survey_id, user_id) values (p_survey, auth.uid());
  insert into public.survey_responses(survey_id, answers) values (p_survey, clean);
end $$;
revoke all on function public.survey_submit(uuid, jsonb) from public, anon;
grant execute on function public.survey_submit(uuid, jsonb) to authenticated;

-- How many have answered, out of how many active members (anyone signed in).
create or replace function public.survey_counts(p_survey uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not public.is_member() then null else jsonb_build_object(
    'answered', (select count(*) from public.survey_takers where survey_id = p_survey),
    'eligible', (select count(*) from public.profiles where active)) end
$$;
revoke all on function public.survey_counts(uuid) from public, anon;
grant execute on function public.survey_counts(uuid) to authenticated;

-- =====================================================================
-- 22. BARGAINING PRIORITIES: member suggestions, board approves, "I agree"
--     Members never see who wrote a suggestion; the board does.
-- =====================================================================
create table if not exists public.bargain_suggestions (
  id uuid primary key default gen_random_uuid(),
  cycle text not null default '2027',
  author_id uuid references public.profiles(id) on delete set null default auth.uid(),
  topic text,
  body text not null check (char_length(btrim(body)) between 5 and 1000),
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  review_note text,
  reviewed_by uuid references public.profiles(id) on delete set null,
  reviewed_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists bargain_suggestions_status on public.bargain_suggestions(cycle, status);
-- Topics were removed; suggestions are free text only.
alter table public.bargain_suggestions drop constraint if exists bargain_suggestions_topic_check;
alter table public.bargain_suggestions alter column topic drop not null;
-- A member can clear their reviewed suggestions from "My suggestions" (posted ones stay posted).
alter table public.bargain_suggestions add column if not exists author_hidden boolean not null default false;
create table if not exists public.bargain_agrees (
  suggestion_id uuid not null references public.bargain_suggestions(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (suggestion_id, user_id)
);
alter table public.bargain_suggestions enable row level security;
alter table public.bargain_agrees enable row level security;

drop policy if exists "bargain read" on public.bargain_suggestions;
create policy "bargain read" on public.bargain_suggestions for select to authenticated
  using (public.is_board() or author_id = auth.uid());
drop policy if exists "bargain add" on public.bargain_suggestions;
create policy "bargain add" on public.bargain_suggestions for insert to authenticated
  with check (public.is_member() and author_id = auth.uid() and status = 'pending');
drop policy if exists "bargain review" on public.bargain_suggestions;
create policy "bargain review" on public.bargain_suggestions for update to authenticated
  using (public.is_board()) with check (public.is_board());
drop policy if exists "bargain remove" on public.bargain_suggestions;
create policy "bargain remove" on public.bargain_suggestions for delete to authenticated
  using (public.is_board() or (author_id = auth.uid() and status = 'pending'));
drop policy if exists "bargain agrees own" on public.bargain_agrees;
create policy "bargain agrees own" on public.bargain_agrees for select to authenticated using (user_id = auth.uid());
revoke all on public.bargain_suggestions, public.bargain_agrees from anon;
grant select, insert, update, delete on public.bargain_suggestions to authenticated;
grant select on public.bargain_agrees to authenticated;

create or replace function public.bargain_guard() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    new.status := 'pending'; new.reviewed_by := null; new.reviewed_at := null; new.review_note := null;
    new.author_id := auth.uid(); new.body := btrim(new.body); new.created_at := now();
    return new;
  end if;
  if new.author_id is distinct from old.author_id or new.created_at <> old.created_at or new.cycle <> old.cycle then
    raise exception 'That can''t be changed.';
  end if;
  if new.status is distinct from old.status then
    new.reviewed_by := auth.uid(); new.reviewed_at := now();
    perform public.log_action('bargain_' || new.status, jsonb_build_object('suggestion', new.id));
  end if;
  new.body := btrim(new.body);
  return new;
end $$;
drop trigger if exists bargain_guard on public.bargain_suggestions;
create trigger bargain_guard before insert or update on public.bargain_suggestions for each row execute function public.bargain_guard();
create or replace function public.bargain_deleted() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is distinct from old.author_id or old.status <> 'pending' then
    perform public.log_action('bargain_deleted', jsonb_build_object('suggestion', old.id, 'status', old.status, 'text', left(old.body, 200)));
  end if;
  return old;
end $$;
drop trigger if exists bargain_deleted on public.bargain_suggestions;
create trigger bargain_deleted after delete on public.bargain_suggestions for each row execute function public.bargain_deleted();

-- Approved suggestions for members: no author, with agree counts.
create or replace function public.bargain_list(p_cycle text default '2027')
returns table(id uuid, topic text, body text, created_at timestamptz, agrees bigint, i_agree boolean, mine boolean)
language sql stable security definer set search_path = public as $$
  select s.id, s.topic, s.body, s.created_at,
    (select count(*) from public.bargain_agrees a where a.suggestion_id = s.id),
    exists(select 1 from public.bargain_agrees a where a.suggestion_id = s.id and a.user_id = auth.uid()),
    s.author_id = auth.uid()
  from public.bargain_suggestions s
  where public.is_member() and s.cycle = p_cycle and s.status = 'approved'
  order by s.created_at desc
$$;
revoke all on function public.bargain_list(text) from public, anon;
grant execute on function public.bargain_list(text) to authenticated;

create or replace function public.bargain_agree(p_id uuid, p_on boolean)
returns bigint language plpgsql security definer set search_path = public as $$
begin
  if not public.is_member() then raise exception 'Members only.'; end if;
  if not exists (select 1 from public.bargain_suggestions where id = p_id and status = 'approved') then raise exception 'Suggestion not found.'; end if;
  if p_on then insert into public.bargain_agrees(suggestion_id, user_id) values (p_id, auth.uid()) on conflict do nothing;
  else delete from public.bargain_agrees where suggestion_id = p_id and user_id = auth.uid(); end if;
  return (select count(*) from public.bargain_agrees where suggestion_id = p_id);
end $$;
revoke all on function public.bargain_agree(uuid, boolean) from public, anon;
grant execute on function public.bargain_agree(uuid, boolean) to authenticated;

-- Board: agree counts for every suggestion (pending ones have none).
create or replace function public.bargain_agree_counts(p_cycle text default '2027')
returns table(id uuid, agrees bigint) language sql stable security definer set search_path = public as $$
  select s.id, (select count(*) from public.bargain_agrees a where a.suggestion_id = s.id)
  from public.bargain_suggestions s where public.is_board() and s.cycle = p_cycle
$$;
create or replace function public.bargain_clear_mine(p_id uuid default null) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  update public.bargain_suggestions set author_hidden = true
   where author_id = auth.uid() and status <> 'pending' and not author_hidden and (p_id is null or id = p_id);
  get diagnostics n = row_count; return n;
end $$;
revoke all on function public.bargain_clear_mine(uuid) from public, anon;
grant execute on function public.bargain_clear_mine(uuid) to authenticated;
-- Totals for the participation meter (no names).
create or replace function public.bargain_stats(p_cycle text default '2027') returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not public.is_member() then null else jsonb_build_object(
    'posted', (select count(*) from public.bargain_suggestions where cycle = p_cycle and status = 'approved'),
    'sent', (select count(*) from public.bargain_suggestions where cycle = p_cycle),
    'agrees', (select count(*) from public.bargain_agrees a join public.bargain_suggestions s on s.id = a.suggestion_id where s.cycle = p_cycle and s.status = 'approved'),
    'participants', (select count(distinct u) from (
        select author_id u from public.bargain_suggestions where cycle = p_cycle and author_id is not null
        union select a.user_id from public.bargain_agrees a join public.bargain_suggestions s on s.id = a.suggestion_id where s.cycle = p_cycle) x
        join public.profiles p on p.id = x.u and p.active),
    'members', (select count(*) from public.profiles where active)) end
$$;
revoke all on function public.bargain_stats(text) from public, anon;
grant execute on function public.bargain_stats(text) to authenticated;
revoke all on function public.bargain_agree_counts(text) from public, anon;
grant execute on function public.bargain_agree_counts(text) to authenticated;

-- =====================================================================
-- 20. READER-FRIENDLY DOCUMENT EXTRAS
-- =====================================================================
-- Cleaned-up versions of hard-to-read parts of the documents (e.g. the
-- health plan chart in Appendix B). Members can read; only admins change.
-- The content itself is loaded separately and is not part of this file.
create table if not exists public.doc_extras (
  key text primary key,
  data jsonb not null,
  updated_at timestamptz not null default now()
);
alter table public.doc_extras enable row level security;
drop policy if exists "dx read" on public.doc_extras;
drop policy if exists "dx admin" on public.doc_extras;
create policy "dx read"  on public.doc_extras for select using (public.is_member());
create policy "dx admin" on public.doc_extras for all using (public.is_admin()) with check (public.is_admin());
revoke all on public.doc_extras from anon;
grant select, insert, update, delete on public.doc_extras to authenticated;

-- ---------------------------------------------------------------------
-- 23. DATE OF BIRTH & BIRTHDAYS
--   Kept in its own table: only the member and administrators can read it.
--   The board sees only the NAMES of members whose birthday is today.
-- ---------------------------------------------------------------------
create table if not exists public.member_private (
  user_id      uuid primary key references public.profiles(id) on delete cascade default auth.uid(),
  birth_date   date,
  bday_sent_on date,
  updated_at   timestamptz not null default now()
);
alter table public.member_private enable row level security;
drop policy if exists "private read" on public.member_private;
create policy "private read" on public.member_private for select using (user_id = auth.uid() or public.is_admin());
drop policy if exists "private add" on public.member_private;
create policy "private add" on public.member_private for insert with check (user_id = auth.uid() or public.is_admin());
drop policy if exists "private edit" on public.member_private;
create policy "private edit" on public.member_private for update using (user_id = auth.uid() or public.is_admin()) with check (user_id = auth.uid() or public.is_admin());

create or replace function public.member_private_guard() returns trigger
language plpgsql set search_path = public as $$
begin
  if new.birth_date is not null and (new.birth_date > (now() at time zone 'America/Detroit')::date - interval '16 years'
                                     or new.birth_date < date '1920-01-01') then
    raise exception 'Please enter a valid date of birth.';
  end if;
  -- Members can't fake the "birthday message sent" marker; only the server sets it.
  if current_user not in ('service_role', 'postgres', 'supabase_admin') then
    new.bday_sent_on := case when tg_op = 'UPDATE' then old.bday_sent_on else null end;
  end if;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists member_private_guard on public.member_private;
create trigger member_private_guard before insert or update on public.member_private
  for each row execute function public.member_private_guard();

-- Save my date of birth (insert or update my own row).
create or replace function public.set_birth_date(p_date date) returns void
language plpgsql security invoker set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Please sign in.'; end if;
  insert into public.member_private(user_id, birth_date) values (auth.uid(), p_date)
  on conflict (user_id) do update set birth_date = excluded.birth_date;
end $$;
revoke all on function public.set_birth_date(date) from public, anon;
grant execute on function public.set_birth_date(date) to authenticated;

-- Is it this birth date's birthday today (Michigan time)? Feb 29 birthdays count on Feb 28 in other years.
create or replace function public.is_birthday(p_birth date, p_today date) returns boolean
language sql immutable as $$
  select p_birth is not null and (
    (extract(month from p_birth), extract(day from p_birth)) = (extract(month from p_today), extract(day from p_today))
    or (extract(month from p_birth) = 2 and extract(day from p_birth) = 29 and extract(month from p_today) = 2
        and extract(day from p_today) = 28 and extract(day from (date_trunc('year', p_today) + interval '1 month 28 days')::date) <> 29))
$$;

-- Board only: names of active members whose birthday is today. No dates or ages.
create or replace function public.birthdays_today() returns table(id uuid, name text)
language sql stable security definer set search_path = public as $$
  select p.id, public.display_name(p.full_name, p.preferred_name)
    from public.member_private m join public.profiles p on p.id = m.user_id
   where public.is_board() and p.active
     and public.is_birthday(m.birth_date, (now() at time zone 'America/Detroit')::date)
   order by 2
$$;
revoke all on function public.birthdays_today() from public, anon;
grant execute on function public.birthdays_today() to authenticated;

-- New sign-ups: the date of birth typed on the join form is stored privately.
create or replace function public.store_signup_birth_date() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_auth jsonb;
begin
  select raw_user_meta_data into v_auth from auth.users where id = new.id;
  begin
    if nullif(v_auth->>'birth_date', '') is not null then
      insert into public.member_private(user_id, birth_date) values (new.id, (v_auth->>'birth_date')::date)
      on conflict (user_id) do update set birth_date = excluded.birth_date;
    end if;
  exception when others then null;  -- a bad date never blocks joining; the app asks again
  end;
  return new;
end $$;
drop trigger if exists store_signup_birth_date on public.profiles;
create trigger store_signup_birth_date after insert on public.profiles
  for each row execute function public.store_signup_birth_date();

-- ---------------------------------------------------------------------
-- 24. NOT GETTING ALERTS (administrators only)
--   For each active member: is the app on their home screen, are notifications
--   on, and when did they last open it. Yes/no and a date only: no IP
--   addresses, devices or sign-in history (that stays in the Security monitor).
-- ---------------------------------------------------------------------
create or replace function public.alert_status() returns table(
  id uuid, name text, phone text, role text, title text,
  notifications boolean, installed boolean, last_open timestamptz)
language sql stable security definer set search_path = public as $$
  select p.id, public.display_name(p.full_name, p.preferred_name), p.phone, p.role, p.title,
         exists (select 1 from public.push_subscriptions s where s.user_id = p.id),
         coalesce((select (e.detail->>'app')::boolean from public.security_events e
                    where e.user_id = p.id and e.kind = 'app_open' order by e.at desc limit 1), false),
         (select max(e.at) from public.security_events e where e.user_id = p.id and e.kind = 'app_open')
    from public.profiles p
   where public.is_admin() and p.active
   order by 2
$$;
revoke all on function public.alert_status() from public, anon;
grant execute on function public.alert_status() to authenticated;

-- ---------------------------------------------------------------------
-- 25. BOARD VOTES (votes of the board between meetings)
--   Any board member puts a question to the whole board, or the executive
--   board only. Recorded votes: the board sees who voted how. A vote closes
--   as soon as one choice has more than half of the eligible board, when
--   everyone has voted, at its deadline, or when its creator closes it.
--   Closed votes stay as the board's record; the board can share a result
--   with members (totals only, never who voted how).
-- ---------------------------------------------------------------------
create table if not exists public.board_votes (
  id           uuid primary key default gen_random_uuid(),
  title        text not null check (length(trim(title)) between 3 and 200),
  description  text not null default '' check (length(description) <= 4000),
  options      text[] not null check (cardinality(options) between 2 and 6),
  audience     text not null default 'board' check (audience in ('board', 'exec')),
  created_by   uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at   timestamptz not null default now(),
  closes_at    timestamptz not null,
  status       text not null default 'open' check (status in ('open', 'closed')),
  closed_at    timestamptz,
  close_reason text,
  result       text,
  eligible     int,
  shared_at    timestamptz,
  shared_by    uuid references public.profiles(id) on delete set null
);
create index if not exists board_votes_created_idx on public.board_votes (created_at desc);
create table if not exists public.board_vote_ballots (
  vote_id  uuid not null references public.board_votes(id) on delete cascade,
  user_id  uuid not null references public.profiles(id) on delete cascade default auth.uid(),
  choice   int not null,
  cast_at  timestamptz not null default now(),
  primary key (vote_id, user_id)
);
alter table public.board_votes enable row level security;
alter table public.board_vote_ballots enable row level security;

-- Who may see / vote on a board vote of this audience.
create or replace function public.board_vote_visible(p_audience text) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_board() and (p_audience = 'board' or public.is_exec()
    or not exists (select 1 from public.profiles p where p.active and p.role in ('board','admin') and public.exec_title(p.title)))
$$;
-- Everyone who gets a vote: active board members (executive titles only for executive votes).
create or replace function public.board_vote_voters(p_audience text) returns setof uuid
language sql stable security definer set search_path = public as $$
  select p.id from public.profiles p
   where p.active and p.role in ('board','admin')
     and (p_audience = 'board' or public.exec_title(p.title)
          or not exists (select 1 from public.profiles q where q.active and q.role in ('board','admin') and public.exec_title(q.title)))
$$;
revoke all on function public.board_vote_voters(text) from public, anon, authenticated;

drop policy if exists "board votes read" on public.board_votes;
create policy "board votes read" on public.board_votes for select using (public.board_vote_visible(audience));
drop policy if exists "board ballots read" on public.board_vote_ballots;
create policy "board ballots read" on public.board_vote_ballots for select
  using (exists (select 1 from public.board_votes v where v.id = vote_id and public.board_vote_visible(v.audience)));
-- No direct writes: everything goes through the functions below.

-- Close a vote if it is decided. p_force: the creator or an admin closes it now.
create or replace function public.board_vote_settle(p_id uuid, p_force boolean default false) returns boolean
language plpgsql security definer set search_path = public as $$
declare v public.board_votes; n int; cast_n int; top_i int; top_c int; second_c int; maj_i int; res text; reason text;
begin
  select * into v from public.board_votes where id = p_id for update;
  if v.id is null or v.status <> 'open' then return false; end if;
  select count(*) into n from public.board_vote_voters(v.audience);
  select count(*) into cast_n from public.board_vote_ballots b where b.vote_id = p_id and b.user_id in (select public.board_vote_voters(v.audience));
  -- A choice (other than Abstain) with more than half of the eligible board decides it.
  select i into maj_i from (
    select b.choice i, count(*) c from public.board_vote_ballots b
     where b.vote_id = p_id and b.user_id in (select public.board_vote_voters(v.audience))
     group by b.choice) t
   where c * 2 > n and lower(coalesce(v.options[i + 1], '')) <> 'abstain'
   limit 1;
  if maj_i is not null then res := v.options[maj_i + 1]; reason := 'majority';
  elsif cast_n >= n or now() >= v.closes_at or p_force then
    reason := case when cast_n >= n then 'everyone voted' when p_force then 'closed early' else 'deadline' end;
    -- Otherwise the choice with the most votes wins (Abstain doesn't count); a tie decides nothing.
    select i, c into top_i, top_c from (
      select b.choice i, count(*) c from public.board_vote_ballots b
       where b.vote_id = p_id and b.user_id in (select public.board_vote_voters(v.audience))
         and lower(coalesce(v.options[b.choice + 1], '')) <> 'abstain'
       group by b.choice) t order by c desc limit 1;
    select coalesce(max(c), 0) into second_c from (
      select b.choice i, count(*) c from public.board_vote_ballots b
       where b.vote_id = p_id and b.user_id in (select public.board_vote_voters(v.audience))
         and lower(coalesce(v.options[b.choice + 1], '')) <> 'abstain' and b.choice <> top_i
       group by b.choice) t;
    res := case when top_i is null then 'No decision (no votes)' when top_c = second_c then 'No decision (tie)' else v.options[top_i + 1] end;
  else
    return false;
  end if;
  update public.board_votes set status = 'closed', closed_at = now(), close_reason = reason, result = res, eligible = n where id = p_id;
  insert into public.audit_log(actor_id, action, details)
  values (auth.uid(), 'board_vote.closed', jsonb_build_object('title', v.title, 'result', res, 'reason', reason));
  return true;
end $$;
revoke all on function public.board_vote_settle(uuid, boolean) from public, anon, authenticated;

create or replace function public.board_vote_create(p_title text, p_description text, p_options text[], p_audience text, p_closes_at timestamptz)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_opts text[];
begin
  if not public.is_board() then raise exception 'Only board members can start a board vote.'; end if;
  if p_audience not in ('board','exec') then raise exception 'Choose who votes.'; end if;
  if p_audience = 'exec' and not public.is_exec() then raise exception 'Only the executive board can start an executive board vote.'; end if;
  select array_agg(left(trim(o), 120)) into v_opts from unnest(p_options) o where trim(o) <> '';
  if cardinality(v_opts) < 2 or cardinality(v_opts) > 6 then raise exception 'Give 2 to 6 choices.'; end if;
  if (select count(distinct lower(o)) from unnest(v_opts) o) <> cardinality(v_opts) then raise exception 'Each choice must be different.'; end if;
  if p_closes_at < now() + interval '1 hour' or p_closes_at > now() + interval '30 days' then
    raise exception 'The deadline must be between 1 hour and 30 days from now.';
  end if;
  insert into public.board_votes(title, description, options, audience, closes_at)
  values (trim(p_title), coalesce(trim(p_description), ''), v_opts, p_audience, p_closes_at) returning id into v_id;
  insert into public.audit_log(actor_id, action, details)
  values (auth.uid(), 'board_vote.created', jsonb_build_object('title', trim(p_title), 'audience', p_audience));
  return v_id;
end $$;

-- Cast or change my vote. Returns whether the vote just closed.
create or replace function public.board_vote_cast(p_id uuid, p_choice int) returns boolean
language plpgsql security definer set search_path = public as $$
declare v public.board_votes;
begin
  select * into v from public.board_votes where id = p_id;
  if v.id is null or not public.board_vote_visible(v.audience) then raise exception 'Vote not found.'; end if;
  if not exists (select 1 from public.board_vote_voters(v.audience) x where x = auth.uid()) then raise exception 'You are not a voter on this question.'; end if;
  if v.status <> 'open' then raise exception 'This vote is closed.'; end if;
  -- Same switch as member votes: when on, vote after opening the emailed voting link for this vote.
  if coalesce((select value from public.app_settings where key = 'vote_email_link'), 'false'::jsonb) = 'true'::jsonb
     and not public.vote_is_verified('bvote', p_id) then
    raise exception 'EMAIL_LINK_REQUIRED: For security, open the voting link we email you, then vote.';
  end if;
  if now() >= v.closes_at then perform public.board_vote_settle(p_id); raise exception 'This vote is closed.'; end if;
  if p_choice < 0 or p_choice >= cardinality(v.options) then raise exception 'Pick one of the choices.'; end if;
  insert into public.board_vote_ballots(vote_id, user_id, choice) values (p_id, auth.uid(), p_choice)
  on conflict (vote_id, user_id) do update set choice = excluded.choice, cast_at = now();
  return public.board_vote_settle(p_id);
end $$;

create or replace function public.board_vote_close(p_id uuid) returns boolean
language plpgsql security definer set search_path = public as $$
declare v public.board_votes;
begin
  select * into v from public.board_votes where id = p_id;
  if v.id is null or not public.board_vote_visible(v.audience) then raise exception 'Vote not found.'; end if;
  if v.created_by is distinct from auth.uid() and not public.is_admin() then raise exception 'Only the person who started this vote or an administrator can close it.'; end if;
  return public.board_vote_settle(p_id, true);
end $$;

-- Share a closed result with members (totals only).
create or replace function public.board_vote_share(p_id uuid, p_share boolean default true) returns void
language plpgsql security definer set search_path = public as $$
declare v public.board_votes;
begin
  select * into v from public.board_votes where id = p_id;
  if v.id is null or not public.board_vote_visible(v.audience) then raise exception 'Vote not found.'; end if;
  if v.status <> 'closed' then raise exception 'Share a vote after it closes.'; end if;
  update public.board_votes set shared_at = case when p_share then coalesce(shared_at, now()) end,
         shared_by = case when p_share then coalesce(shared_by, auth.uid()) end where id = p_id;
  insert into public.audit_log(actor_id, action, details)
  values (auth.uid(), case when p_share then 'board_vote.shared' else 'board_vote.unshared' end, jsonb_build_object('title', v.title));
end $$;

-- Board list: closes any vote past its deadline first.
create or replace function public.board_votes_list() returns setof public.board_votes
language plpgsql volatile security definer set search_path = public as $$
declare r record;
begin
  if not public.is_board() then return; end if;
  for r in select id from public.board_votes where status = 'open' and closes_at <= now() loop perform public.board_vote_settle(r.id); end loop;
  return query select * from public.board_votes v where public.board_vote_visible(v.audience) order by (v.status = 'open') desc, v.created_at desc;
end $$;

-- Members: board decisions the board chose to share. Totals per choice, no names.
create or replace function public.board_decisions() returns table(id uuid, title text, description text, result text, closed_at timestamptz, options text[], counts int[], audience text)
language sql stable security definer set search_path = public as $$
  select v.id, v.title, v.description, v.result, v.closed_at, v.options,
         array(select (select count(*)::int from public.board_vote_ballots b where b.vote_id = v.id and b.choice = g.i) from generate_series(0, cardinality(v.options) - 1) g(i)),
         v.audience
    from public.board_votes v
   where public.is_member() and v.status = 'closed' and v.shared_at is not null
   order by v.closed_at desc
$$;

-- For the hourly server job: close votes whose deadline passed; returns the ones it closed.
create or replace function public.board_votes_close_expired() returns setof uuid
language plpgsql security definer set search_path = public as $$
declare r record;
begin
  for r in select id from public.board_votes where status = 'open' and closes_at <= now() loop
    if public.board_vote_settle(r.id) then return next r.id; end if;
  end loop;
end $$;
revoke all on function public.board_votes_close_expired() from public, anon, authenticated;
grant execute on function public.board_votes_close_expired() to service_role;

do $$ declare f text; begin
  foreach f in array array['board_vote_create(text,text,text[],text,timestamptz)','board_vote_cast(uuid,int)','board_vote_close(uuid)','board_vote_share(uuid,boolean)','board_votes_list()','board_decisions()'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- ============================================================================
-- 26. ADMIN: EDIT WHAT A MEMBER LIKES TO BE CALLED
-- ============================================================================
create or replace function public.admin_set_preferred_name(p_id uuid, p_name text)
returns void language plpgsql security definer set search_path = public as $$
declare v_old text; v_full text; v_new text := nullif(trim(coalesce(p_name, '')), '');
begin
  if not public.is_admin() then raise exception 'Only an administrator can change this.'; end if;
  if v_new is not null and length(v_new) > 60 then raise exception 'Keep it to 60 characters or fewer.'; end if;
  select preferred_name, full_name into v_old, v_full from public.profiles where id = p_id;
  if not found then raise exception 'Member not found.'; end if;
  if v_old is not distinct from v_new then return; end if;
  update public.profiles set preferred_name = v_new where id = p_id;
  perform public.log_action('member.preferred_name', jsonb_build_object(
    'member', v_full, 'preferred_name', coalesce(v_old, 'none') || ' → ' || coalesce(v_new, 'none')));
end $$;
revoke all on function public.admin_set_preferred_name(uuid, text) from public, anon;
grant execute on function public.admin_set_preferred_name(uuid, text) to authenticated;


-- =====================================================================
-- 28. BOARD → MEMBER MESSAGES
-- A board member writes to one member or a group. Private: each member gets
-- their own conversation with the sender. Group: one shared conversation.
-- Only the people in a conversation can see it; replies go only to them.
-- =====================================================================
create table if not exists public.dm_threads (
  id               uuid primary key default gen_random_uuid(),
  subject          text not null check (length(trim(subject)) between 1 and 200),
  sender_id        uuid references public.profiles(id) on delete set null,
  mode             text not null default 'private' check (mode in ('private', 'group')),
  batch_id         uuid not null default gen_random_uuid(),
  created_at       timestamptz not null default now(),
  last_activity_at timestamptz not null default now(),
  last_message_by  uuid references public.profiles(id) on delete set null,
  message_count    int not null default 0
);
create index if not exists dm_threads_batch on public.dm_threads(batch_id);
create table if not exists public.dm_members (
  thread_id uuid not null references public.dm_threads(id) on delete cascade,
  user_id   uuid not null references public.profiles(id) on delete cascade,
  read_at   timestamptz,
  primary key (thread_id, user_id)
);
create index if not exists dm_members_user on public.dm_members(user_id);
create table if not exists public.dm_messages (
  id         uuid primary key default gen_random_uuid(),
  thread_id  uuid not null references public.dm_threads(id) on delete cascade,
  author_id  uuid references public.profiles(id) on delete set null,
  body       text not null check (length(trim(body)) between 1 and 5000),
  created_at timestamptz not null default now()
);
create index if not exists dm_messages_thread on public.dm_messages(thread_id, created_at);
alter table public.dm_threads  enable row level security;
alter table public.dm_members  enable row level security;
alter table public.dm_messages enable row level security;

create or replace function public.dm_in(p_thread uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_member() and exists (select 1 from public.dm_members where thread_id = p_thread and user_id = auth.uid())
$$;

drop policy if exists "dm threads read" on public.dm_threads;
drop policy if exists "dm members read" on public.dm_members;
drop policy if exists "dm messages read" on public.dm_messages;
create policy "dm threads read"  on public.dm_threads  for select using (public.dm_in(id));
create policy "dm members read"  on public.dm_members  for select using (public.dm_in(thread_id));
create policy "dm messages read" on public.dm_messages for select using (public.dm_in(thread_id));
-- All writes go through the functions below.

-- Members a board member can pick, with their unit from the seniority list.
create or replace function public.dm_recipients() returns table (id uuid, name text, full_name text, unit text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_board() then raise exception 'Board members only.'; end if;
  return query
    select p.id, coalesce(nullif(trim(p.preferred_name), '') || ' ' || split_part(p.full_name, ' ', array_length(regexp_split_to_array(trim(p.full_name), '\s+'), 1)), p.full_name),
           p.full_name,
           case when p.seniority_date is null then null else public.seniority_lookup(p.full_name, p.seniority_date)->>'list' end
      from public.profiles p
     where p.active and p.id <> auth.uid()
     order by p.full_name;
end $$;
revoke all on function public.dm_recipients() from public, anon;
grant execute on function public.dm_recipients() to authenticated;

create or replace function public.dm_send(p_subject text, p_body text, p_ids uuid[], p_mode text) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_batch uuid := gen_random_uuid(); v_ids uuid[]; v_t uuid; r uuid;
begin
  if not public.is_board() then raise exception 'Board members only.'; end if;
  if coalesce(length(trim(p_subject)), 0) = 0 then raise exception 'Add a subject.'; end if;
  if coalesce(length(trim(p_body)), 0) = 0 then raise exception 'Write a message.'; end if;
  if p_mode not in ('private', 'group') then raise exception 'Unknown delivery.'; end if;
  select array_agg(distinct p.id) into v_ids from public.profiles p where p.id = any(p_ids) and p.active and p.id <> auth.uid();
  if coalesce(array_length(v_ids, 1), 0) = 0 then raise exception 'Pick at least one member.'; end if;
  if array_length(v_ids, 1) > 500 then raise exception 'Too many people at once.'; end if;
  if array_length(v_ids, 1) = 1 then p_mode := 'private'; end if;
  if p_mode = 'group' then
    insert into public.dm_threads (subject, sender_id, mode, batch_id, last_message_by, message_count)
      values (trim(p_subject), auth.uid(), 'group', v_batch, auth.uid(), 1) returning id into v_t;
    insert into public.dm_members (thread_id, user_id, read_at) values (v_t, auth.uid(), now());
    insert into public.dm_members (thread_id, user_id) select v_t, unnest(v_ids);
    insert into public.dm_messages (thread_id, author_id, body) values (v_t, auth.uid(), trim(p_body));
  else
    foreach r in array v_ids loop
      insert into public.dm_threads (subject, sender_id, mode, batch_id, last_message_by, message_count)
        values (trim(p_subject), auth.uid(), 'private', v_batch, auth.uid(), 1) returning id into v_t;
      insert into public.dm_members (thread_id, user_id, read_at) values (v_t, auth.uid(), now()), (v_t, r, null);
      insert into public.dm_messages (thread_id, author_id, body) values (v_t, auth.uid(), trim(p_body));
    end loop;
  end if;
  insert into public.audit_log(actor_id, action, details) values (auth.uid(), 'dm.sent',
    jsonb_build_object('batch', v_batch, 'subject', trim(p_subject), 'mode', p_mode, 'recipients', array_length(v_ids, 1)));
  return v_batch;
end $$;
revoke all on function public.dm_send(text, text, uuid[], text) from public, anon;
grant execute on function public.dm_send(text, text, uuid[], text) to authenticated;

create or replace function public.dm_reply(p_thread uuid, p_body text) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  if not public.dm_in(p_thread) then raise exception 'Conversation not found.'; end if;
  if coalesce(length(trim(p_body)), 0) = 0 then raise exception 'Write a message.'; end if;
  insert into public.dm_messages (thread_id, author_id, body) values (p_thread, auth.uid(), trim(p_body)) returning id into v_id;
  update public.dm_threads set last_activity_at = now(), last_message_by = auth.uid(), message_count = message_count + 1 where id = p_thread;
  update public.dm_members set read_at = now() where thread_id = p_thread and user_id = auth.uid();
  return v_id;
end $$;
revoke all on function public.dm_reply(uuid, text) from public, anon;
grant execute on function public.dm_reply(uuid, text) to authenticated;

create or replace function public.dm_mark_read(p_thread uuid) returns void
language sql security definer set search_path = public as $$
  update public.dm_members set read_at = now() where thread_id = p_thread and user_id = auth.uid()
$$;
revoke all on function public.dm_mark_read(uuid) from public, anon;
grant execute on function public.dm_mark_read(uuid) to authenticated;

-- My conversations, newest first, with unread flag and who else is in them.
create or replace function public.dm_list() returns table (id uuid, subject text, mode text, sender_id uuid, last_activity_at timestamptz,
  last_message_by uuid, message_count int, unread boolean, people uuid[])
language sql stable security definer set search_path = public as $$
  select t.id, t.subject, t.mode, t.sender_id, t.last_activity_at, t.last_message_by, t.message_count,
         (t.last_message_by is distinct from auth.uid() and (m.read_at is null or t.last_activity_at > m.read_at)),
         (select array_agg(x.user_id) from public.dm_members x where x.thread_id = t.id and x.user_id <> auth.uid())
    from public.dm_threads t join public.dm_members m on m.thread_id = t.id and m.user_id = auth.uid()
   where public.is_member()
   order by t.last_activity_at desc
   limit 200
$$;
revoke all on function public.dm_list() from public, anon;
grant execute on function public.dm_list() to authenticated;



-- =====================================================================
-- 29. MEMBER ROSTER (administrators only)
-- The union's member list with contact emails. Used to see who hasn't
-- joined the app yet and to send them a personal invite. An invite code
-- is only made when an admin taps Invite.
-- =====================================================================
create table if not exists public.member_roster (
  id           bigint generated always as identity primary key,
  full_name    text not null check (length(trim(full_name)) between 1 and 120),
  email        text,
  phone        text,
  unit         text,
  invite_code  text,
  invited_at   timestamptz,
  created_at   timestamptz not null default now()
);
create unique index if not exists member_roster_email on public.member_roster(lower(email)) where email is not null;
alter table public.member_roster enable row level security;
drop policy if exists "roster admin" on public.member_roster;
create policy "roster admin" on public.member_roster for all using (public.is_admin()) with check (public.is_admin());

-- Roster with who has joined (by their invite, or by the same email or name on a member account).
-- Roster with who has joined, and their dues status (section 35).
drop function if exists public.roster_list();
create or replace function public.roster_list() returns table (id bigint, full_name text, email text, phone text, unit text,
  invite_code text, invited_at timestamptz, joined_id uuid, joined_at timestamptz, dues_status text, review text, job text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Administrators only.'; end if;
  return query
    select r.id, r.full_name, r.email, r.phone, r.unit, r.invite_code, r.invited_at, j.id, j.created_at, r.dues_status,
           public.dues_exception_for(r.full_name), r.job
      from public.member_roster r
      left join lateral (
        select p.id, p.created_at from public.profiles p
         where p.id = (select ic.used_by from public.invite_codes ic where ic.code = r.invite_code)
            or (r.email is not null and lower(p.email) = lower(r.email))
            or public.norm_name(p.full_name) = public.norm_name(r.full_name)
            or (r.employee_id is not null and p.dues_employee_id = r.employee_id)
         order by p.created_at limit 1) j on true
     order by r.full_name;
end $$;
revoke all on function public.roster_list() from public, anon;
grant execute on function public.roster_list() to authenticated;


-- Make (or reuse) a personal member invite for one person on the roster.
create or replace function public.roster_invite(p_id bigint) returns text
language plpgsql security definer set search_path = public as $$
declare r record; v_code text;
begin
  if not public.is_admin() then raise exception 'Administrators only.'; end if;
  select * into r from public.member_roster where id = p_id for update;
  if not found then raise exception 'Not on the roster.'; end if;
  if r.invite_code is not null and exists (select 1 from public.invite_codes where code = r.invite_code and used_by is null and not revoked) then
    update public.member_roster set invited_at = now() where id = p_id;
    return r.invite_code;
  end if;
  v_code := public.random_code();
  insert into public.invite_codes(code, full_name, role, created_by, email) values (v_code, r.full_name, 'member', auth.uid(), r.email);
  update public.member_roster set invite_code = v_code, invited_at = now() where id = p_id;
  perform public.log_action('roster.invited', jsonb_build_object('name', r.full_name));
  return v_code;
end $$;
revoke all on function public.roster_invite(bigint) from public, anon;
grant execute on function public.roster_invite(bigint) to authenticated;

-- Administrators add or fix the email and phone of someone on the roster who hasn't joined yet.
-- Dues loading never changes these. An unused invite follows the new email.
create or replace function public.roster_set_contact(p_id bigint, p_email text, p_phone text) returns void
language plpgsql security definer set search_path = public as $$
declare r record;
  v_email text := nullif(trim(coalesce(p_email, '')), '');
  v_phone text := nullif(left(trim(coalesce(p_phone, '')), 30), '');
begin
  if not public.is_admin() then raise exception 'Administrators only.'; end if;
  if v_email is not null and (length(v_email) > 254 or v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$') then
    raise exception 'That email address doesn''t look right.';
  end if;
  select * into r from public.member_roster where id = p_id for update;
  if not found then raise exception 'Not on the roster.'; end if;
  if v_email is not null and exists (select 1 from public.member_roster o where o.id <> p_id and lower(o.email) = lower(v_email)) then
    raise exception 'Someone else on the list already has that email.';
  end if;
  update public.member_roster set email = v_email, phone = v_phone where id = p_id;
  if r.invite_code is not null then
    update public.invite_codes set email = v_email where code = r.invite_code and used_by is null;
  end if;
  perform public.log_action('roster.contact_changed', jsonb_build_object('name', r.full_name,
    'email', case when r.email is not distinct from v_email then 'unchanged' when v_email is null then 'removed' else 'set' end,
    'phone', case when r.phone is not distinct from v_phone then 'unchanged' when v_phone is null then 'removed' else 'set' end));
end $$;
revoke all on function public.roster_set_contact(bigint, text, text) from public, anon;
grant execute on function public.roster_set_contact(bigint, text, text) to authenticated;

-- ============================================================================
-- 27. MONTHLY BACKUP TO GOOGLE DRIVE
-- A Google Apps Script in the security officer's Google Drive calls backup_export()
-- once a month with a private backup key. Only a hash of the key is stored here.
-- ============================================================================
create table if not exists public.backup_keys (
  id          int primary key default 1 check (id = 1),
  key_hash    text not null,
  created_by  uuid references public.profiles(id) on delete set null,
  created_at  timestamptz not null default now(),
  last_used_at timestamptz,
  last_rows   int
);
alter table public.backup_keys enable row level security;   -- no policies: never readable through the API
revoke all on public.backup_keys from anon, authenticated;

-- Make a new backup key (replaces any old one). Returned once; only its hash is kept.
create or replace function public.backup_new_key() returns text
language plpgsql security definer set search_path = public as $$
declare v_key text := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
begin
  if not public.is_security_officer() then raise exception 'Only the security officer can set up backups.'; end if;
  insert into public.backup_keys(id, key_hash, created_by, created_at, last_used_at, last_rows)
    values (1, encode(sha256(convert_to(v_key, 'UTF8')), 'hex'), auth.uid(), now(), null, null)
    on conflict (id) do update set key_hash = excluded.key_hash, created_by = excluded.created_by,
      created_at = now(), last_used_at = null, last_rows = null;
  perform public.log_action('backup.key_created', '{}'::jsonb);
  return v_key;
end $$;

create or replace function public.backup_turn_off() returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_security_officer() then raise exception 'Only the security officer can change backups.'; end if;
  delete from public.backup_keys where id = 1;
  perform public.log_action('backup.turned_off', '{}'::jsonb);
end $$;

create or replace function public.backup_status() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when public.is_security_officer() then
    coalesce((select jsonb_build_object('on', true, 'created_at', created_at, 'last_used_at', last_used_at, 'last_rows', last_rows) from public.backup_keys where id = 1),
             jsonb_build_object('on', false))
  end
$$;

-- Called by the Google Apps Script. Returns every sheet of the backup.
create or replace function public.backup_export(p_key text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_out jsonb; v_rows int;
begin
  if p_key is null or length(p_key) < 40 or not exists (
       select 1 from public.backup_keys where id = 1 and key_hash = encode(sha256(convert_to(p_key, 'UTF8')), 'hex')) then
    perform pg_sleep(1);
    raise exception 'Backup key not recognized.';
  end if;
  v_out := jsonb_build_object(
    'made_at', now(),
    'Members', coalesce((select jsonb_agg(jsonb_build_object(
        'Name', p.full_name, 'Goes by', p.preferred_name, 'Email', p.email, 'Phone', p.phone, 'Badge', p.badge_number,
        'Seniority date', p.seniority_date, 'Account type', case when p.role = 'board' and lower(coalesce(p.title,'')) in ('president','vice president','secretary','treasurer') then 'Executive board' else initcap(p.role) end,
        'Title', p.title, 'Active', p.active, 'Joined', p.created_at) order by p.full_name) from public.profiles p), '[]'),
    'IA cases', coalesce((select jsonb_agg(jsonb_build_object(
        'Member', c.member_name, 'Date', c.case_date, 'IA number', c.ia_number, 'IA administrator', c.ia_administrator,
        'Union Rep', coalesce(c.rep_name, (select full_name from public.profiles where id = c.rep_id)), 'Nature', c.nature,
        'Disposition', c.disposition, 'Punishment', c.punishment, 'Status', c.status, 'Executive board only', c.exec_only,
        'Interview', c.interview_at, 'Interview location', c.interview_location,
        'Grievance filed', c.grievance_filed, 'Grievance number', c.grievance_number, 'Grievance outcome', c.grievance_outcome,
        'Narrative', c.narrative, 'Files', (select string_agg(f.name, '; ' order by f.created_at) from public.ia_files f where f.case_id = c.id),
        'Created', c.created_at, 'Last changed', c.updated_at, 'Case id', c.id) order by c.case_date desc nulls last) from public.ia_cases c), '[]'),
    'IA notes', coalesce((select jsonb_agg(jsonb_build_object(
        'Member', c.member_name, 'IA number', c.ia_number, 'Written', n.at, 'By', p.full_name, 'Note', n.body, 'Case id', c.id)
        order by c.case_date desc nulls last, n.at) from (
          select case_id, author_id, created_at as at, body from public.ia_notes
          union all select case_id, author_id, created_at, 'REP REPORT (' || status || '): ' || data::text from public.ia_reports) n
        join public.ia_cases c on c.id = n.case_id left join public.profiles p on p.id = n.author_id), '[]'),
    'IA history', coalesce((select jsonb_agg(jsonb_build_object(
        'Member', c.member_name, 'IA number', c.ia_number, 'When', h.at, 'By', p.full_name, 'Action', h.action, 'Changes', h.changes::text, 'Case id', c.id)
        order by h.at) from public.ia_history h join public.ia_cases c on c.id = h.case_id left join public.profiles p on p.id = h.actor_id), '[]'),
    'Board votes', coalesce((select jsonb_agg(jsonb_build_object(
        'Question', v.title, 'Description', v.description, 'Who votes', case when v.audience = 'exec' then 'Executive board' else 'Whole board' end,
        'Started by', p.full_name, 'Started', v.created_at, 'Status', v.status, 'Closed', v.closed_at, 'Result', v.result,
        'Tally', (select string_agg(o.opt || ': ' || (select count(*) from public.board_vote_ballots b where b.vote_id = v.id and b.choice = o.i - 1), ' · ' order by o.i)
                  from unnest(v.options) with ordinality o(opt, i)),
        'On the board', v.eligible, 'Shared with members', v.shared_at is not null) order by v.created_at desc)
        from public.board_votes v left join public.profiles p on p.id = v.created_by), '[]'),
    'Board ballots', coalesce((select jsonb_agg(jsonb_build_object(
        'Question', v.title, 'Board member', p.full_name, 'Choice', v.options[b.choice + 1], 'Cast', b.cast_at) order by v.created_at desc, p.full_name)
        from public.board_vote_ballots b join public.board_votes v on v.id = b.vote_id left join public.profiles p on p.id = b.user_id), '[]'),
    'Member votes', coalesce((select jsonb_agg(jsonb_build_object(
        'Question', pl.title, 'Opened', pl.opens_at, 'Closed', coalesce(pl.closed_early_at, pl.closes_at),
        'Results (secret ballot, totals only)', (select string_agg(o.opt || ': ' || coalesce((select t.votes from public.poll_tallies t where t.poll_id = pl.id and t.option_index = o.i - 1), 0), ' · ' order by o.i)
                  from unnest(pl.options) with ordinality o(opt, i)),
        'Ballots cast', (select count(*) from public.poll_voters pv where pv.poll_id = pl.id)) order by pl.opens_at desc) from public.polls pl), '[]'));
  v_rows := (select sum(jsonb_array_length(value)) from jsonb_each(v_out) where jsonb_typeof(value) = 'array');
  update public.backup_keys set last_used_at = now(), last_rows = v_rows where id = 1;
  insert into public.audit_log(action, details) values ('backup.exported', jsonb_build_object('rows', v_rows));
  return v_out;
end $$;
revoke all on function public.backup_export(text) from public;
grant execute on function public.backup_export(text) to anon, authenticated;
revoke all on function public.backup_new_key() from public, anon;
revoke all on function public.backup_turn_off() from public, anon;
revoke all on function public.backup_status() from public, anon;
grant execute on function public.backup_new_key() to authenticated;
grant execute on function public.backup_turn_off() to authenticated;
grant execute on function public.backup_status() to authenticated;

-- Board quick start guide (board only). Added once; the board can edit it in the app.
insert into public.guides(slug, title, summary, icon, body, sort_order, audience, updated_by)
values ('board-quick-start', 'Board quick start', 'How to use the board tools in this app.', '🧭', $bq$> Only board members and admins can see this guide. Everything below happens inside the app; nothing needs a computer.

## 1. Start on Home
Your **Board only** section sits under the member news on Home. Check it every time you open the app.
- **Board chat** shows the newest board topics. Tap one to read and reply, or **+ New topic** to start one.
- The **number strip** shows what needs a response, open IA cases, your next IA interview and open board votes. Tap any number to jump there.
- **Needs a response** lists member messages waiting on the board, invite requests, IA interviews that need a Union Rep, bargaining suggestions to review and board votes you haven't voted on.

## 2. Answer member messages
1. Tap **Messages** on Home.
2. Open a message marked **Needs reply**, type your answer and tap **Send**. The member gets a notification.

## 3. Talk with the board
- **Board chat** is for the board only. Start a topic per subject (meeting agenda, an event, a grievance).
- Tap **Poll** instead of **Message** for a quick show of hands, such as picking a meeting date.

## 4. Board votes (decisions between meetings)
1. **Board votes → + New vote**. Write the question, a short description, the choices (Yes / No / Abstain to start) and a deadline.
2. Everyone on the board gets a notification and votes in the app. Votes are recorded by name.
3. The vote closes as soon as one choice has more than half the board, when everyone has voted, or at the deadline.
4. The **Record** tab keeps every result for the minutes, with a spreadsheet download. **Share with members** posts the result under **More → Board decisions** (totals only).

## 5. IA cases and Union Rep coverage
1. **Discipline → + New IA case**. Enter the member, IA number, date and time of the interview and the nature.
2. **Union Rep** starts as you. To get someone else to cover, use **Ask board members to cover** and pick specific board members or the whole board. The first one to tap **I can cover** becomes the Union Rep.
3. After the interview, open the case and add notes, the outcome and any files. Any board member who can see the case can add notes and files; only the Union Rep or an admin changes the case itself. Every change is kept in the case history.

## 6. Invite new members
1. **Invites & Requests → 💬 Send invite link**. Enter their name, then tap **Create & send link**.
2. Tap **💬 Text the invite**, **✉️ Email the invite** or **Show QR code**. Scanning the code opens **Join the FOPLC** on their phone; they tap **Confirm** and fill in their details. No code to type.
3. **Invite requests** from coworkers who asked to join show up at the top of the same page. Each one shows whether the name is on the union's dues list. Approve or decline each one.

## 7. Post news and events
- **Announcements:** Home → **Announcements → + New**. Leave **Send a push notification** checked to alert everyone's phone.
- **Events:** **Events → + Add an event**, then choose **Entire membership** or **Board only**. Members get a reminder the day before.

## 8. Other board tools
- **2027 Bargaining Priorities → Review suggestions:** approve or decline what members send in before it's posted.
- **Peer Support:** add or update team members and their bios.
- **What do I do now?:** any board member can edit a guide with **Edit this guide**.
- **Board directory:** keep your own phone, email and note current in **My profile**.

## Keep it confidential
- Don't screenshot or forward IA cases, member messages or board chat.
- If your phone is lost, tell an admin. They can sign you out of every device from **Members & roles**.
- Questions about the app: message the Vice President.$bq$, 1, 'board', null)
on conflict (slug) do nothing;
-- Executive board guide (President, Vice President, Secretary, Treasurer only).
insert into public.guides(slug, title, summary, icon, body, sort_order, audience, updated_by)
values ('exec-board-guide', 'Executive board only', 'Private tools for the four officers.', '🔐', $bq$> Only the President, Vice President, Secretary and Treasurer can see this guide. Executive board items show in purple, and the rest of the board doesn't see them.

## Messages from members
Members can send a message to the **Executive board** instead of the whole board. Those messages appear only for the four officers, in purple.

## Board chat
When you start a topic, pick **Executive board only** for anything the rest of the board doesn't need to know. These topics show in purple.

## IA cases
Check **Executive board only** on a case the rest of the board shouldn't see. A trustee still sees it only if they are its Union Rep, created it, or were asked to cover the interview.

## Board votes
When you start a board vote, you can pick **Executive board only** so only the four officers vote and see it.

## Keep it private
Don't discuss executive board items with the rest of the board, and don't screenshot or forward them.$bq$, 1, 'exec', null)
on conflict (slug) do nothing;

-- Bring guides saved earlier up to date (only this wording; the board's own edits stay).
update public.guides set body = replace(body, '1. Tap **Member messages** on Home.', '1. Tap **Messages** on Home.')
 where slug = 'board-quick-start' and body like '%1. Tap **Member messages** on Home.%';
update public.guides set body = replace(body, 'show up at the top of the same page. Approve or decline each one.', 'show up at the top of the same page. Each one shows whether the name is on the union''s dues list. Approve or decline each one.')
 where slug = 'board-quick-start' and body like '%show up at the top of the same page. Approve or decline each one.%';
update public.guides set body = replace(body, 'add notes, the outcome and any files. Every change', 'add notes, the outcome and any files. Any board member who can see the case can add notes and files; only the Union Rep or an admin changes the case itself. Every change')
 where slug = 'board-quick-start' and body like '%add notes, the outcome and any files. Every change%';
update public.guides set body = replace(body, E'## Member messages\nMembers can send', E'## Messages from members\nMembers can send')
 where slug = 'exec-board-guide' and body like E'%## Member messages\nMembers can send%';

-- ---------------------------------------------------------------------
-- 44. CHECKING A JOIN REQUEST AGAINST THE DUES LIST
--     Board members can't open the dues or contact lists. For each request
--     that's waiting they only see whether the name is on the dues list,
--     already has an account, or was marked Quit or Retired, and whether the
--     email is the one on file. Never the employee number or that email.
-- ---------------------------------------------------------------------
create or replace function public.invite_request_checks()
returns table (id uuid, status text, email_matches boolean)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_board() then raise exception 'Board members only.'; end if;
  return query
  select r.id,
         case when lower(trim(r.email)) in (select lower(p.email) from public.profiles p) or e.has_account then 'has_account'
              when e.emp is not null then 'on_list'
              when x.st in ('keep', 'quit', 'retired') then x.st
              when not exists (select 1 from public.dues_list) then 'no_list'
              else 'not_found' end,
         case when e.emp is null or m.email is null then null else lower(trim(m.email)) = lower(trim(r.email)) end
    from public.invite_requests r
    cross join lateral (select public.dues_match(r.full_name) v) d
    cross join lateral (select d.v emp, exists (select 1 from public.profiles p where p.dues_employee_id = d.v) has_account) e
    left join lateral (select t.email from public.member_roster t where t.employee_id = e.emp and coalesce(trim(t.email), '') <> '' order by t.id limit 1) m on true
    cross join lateral (select public.dues_exception_for(r.full_name) st) x
   where r.status = 'pending';
end $$;
revoke all on function public.invite_request_checks() from public, anon;
grant execute on function public.invite_request_checks() to authenticated;

-- ---------------------------------------------------------------------
-- 45. ADDING A MEMBER BY HAND
--     A board member fills in the person's details (Admin → Add a member).
--     This checks who is asking and the details, then hands the notify
--     function a short-lived, one-time code to create the account with.
--     The person sets their own password from an emailed link; nobody on
--     the board ever sees it. Always joins as a regular member.
--     Returns {code} when ready, or {ask: [...]} for things to confirm first.
-- ---------------------------------------------------------------------
create or replace function public.manual_add_start(p_name text, p_email text, p_phone text, p_badge text default null, p_confirm boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_name text := regexp_replace(trim(coalesce(p_name, '')), '\s+', ' ', 'g'); v_email text := lower(trim(coalesce(p_email, '')));
        v_emp text; v_file text; v_st text; v_ask text[] := '{}'; v_code text;
begin
  if not public.is_board() then raise exception 'Only board members can add members.'; end if;
  if v_name !~ '\S\s+\S' or length(v_name) > 120 then raise exception 'Enter their first and last name.'; end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or length(v_email) > 254 then raise exception 'Enter a valid email address.'; end if;
  if length(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g')) < 10 then raise exception 'Enter their mobile number, with the area code.'; end if;
  if exists (select 1 from public.profiles where lower(email) = v_email) or exists (select 1 from auth.users where lower(email) = v_email) then
    raise exception 'Someone already has an account with that email.';
  end if;
  v_emp := public.dues_match(v_name);
  if exists (select 1 from public.profiles p where lower(p.full_name) = lower(v_name) or (v_emp is not null and p.dues_employee_id = v_emp)) then v_ask := v_ask || 'has_account'::text; end if;
  select r.email into v_file from public.member_roster r where r.employee_id = v_emp and coalesce(trim(r.email), '') <> '' order by r.id limit 1;
  if v_file is not null and lower(trim(v_file)) <> v_email then v_ask := v_ask || 'email_differs'::text; end if;
  v_st := public.dues_exception_for(v_name);
  if v_st in ('quit', 'retired') then v_ask := v_ask || v_st; end if;
  if cardinality(v_ask) > 0 and not coalesce(p_confirm, false) then return jsonb_build_object('ask', to_jsonb(v_ask)); end if;
  insert into public.invite_codes(code, full_name, badge_number, role, created_by, expires_at)
  values (public.random_code(), v_name, left(nullif(trim(p_badge), ''), 20), 'member', auth.uid(), now() + interval '10 minutes') returning code into v_code;
  perform public.log_action('member.added', jsonb_build_object('member', v_name, 'email', v_email));
  return jsonb_build_object('code', v_code);
end $$;
revoke all on function public.manual_add_start(text, text, text, text, boolean) from public, anon;
grant execute on function public.manual_add_start(text, text, text, text, boolean) to authenticated;

-- Give every current board member/admin a directory listing they can edit.
do $$ begin perform public.ensure_board_listing(id) from public.profiles where active and role in ('board','admin'); end $$;

-- ---------------------------------------------------------------------
-- TABLE PERMISSIONS
--   Newer Supabase projects don't give the app's users access to new tables
--   automatically. Signed-in users and the server get table access here;
--   the row-level security rules above still decide which rows each person
--   can see or change. Visitors who aren't signed in get no table access.
-- ---------------------------------------------------------------------
grant usage on schema public to anon, authenticated, service_role;
grant select, insert, update, delete on all tables in schema public to authenticated, service_role;
grant usage, select on all sequences in schema public to authenticated, service_role;
revoke all on all tables in schema public from anon;

-- ---------------------------------------------------------------------
-- 9. YOUR FIRST ADMIN INVITE CODE
--    The result box below the editor will show it. Use it to create
--    your own account in the app — you will be the administrator.
-- ---------------------------------------------------------------------
insert into public.invite_codes(code, role, full_name)
select public.random_code(), 'admin', null
where not exists (select 1 from public.profiles where role = 'admin')
  and not exists (select 1 from public.invite_codes where role = 'admin' and used_by is null and not revoked);

select code as "YOUR ADMIN INVITE CODE — copy this" from public.invite_codes
where role = 'admin' and used_by is null and not revoked
order by created_at desc limit 1;

-- =====================================================================
-- 30. MEMBER ASKS FOR A UNION REP FOR AN IA
-- A member who was notified of an IA fills in a short form. It becomes an
-- executive-only IA case and asks the four officers who can cover. The first
-- to accept becomes the Union Rep, and the member is told who is coming.
-- =====================================================================
alter table public.ia_cases add column if not exists member_requested boolean not null default false;
alter table public.ia_cases add column if not exists member_phone text;

create or replace function public.ia_member_request(p_when timestamptz, p_nature text default null, p_phone text default null,
  p_ia_number text default null, p_admin text default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare me record; cid uuid; n int;
begin
  select * into me from public.profiles where id = auth.uid() and active;
  if not found then raise exception 'Please sign in first.'; end if;
  if p_when is null then raise exception 'Enter the date and time of the IA interview.'; end if;
  if p_when < now() - interval '1 day' then raise exception 'That date has already passed. Check the date and time.'; end if;
  if p_when > now() + interval '1 year' then raise exception 'Check the date: it is more than a year away.'; end if;
  if nullif(trim(coalesce(p_phone, '')), '') is null then raise exception 'Enter a phone number so the Union Rep can reach you.'; end if;
  if (select count(*) from public.ia_cases where member_id = me.id and member_requested and created_at > now() - interval '1 day') >= 3 then
    raise exception 'You have already sent several requests today. Call a board member directly.';
  end if;
  insert into public.ia_cases(member_name, member_id, case_date, ia_number, ia_administrator, nature, status, exec_only,
                              interview_at, member_requested, member_phone)
  values (me.full_name, me.id, (now() at time zone 'America/Detroit')::date, nullif(left(trim(coalesce(p_ia_number, '')), 60), ''),
          nullif(left(trim(coalesce(p_admin, '')), 120), ''), nullif(left(trim(coalesce(p_nature, '')), 300), ''), 'open', true,
          p_when, true, left(trim(p_phone), 40))
  returning id into cid;
  insert into public.ia_rep_requests(case_id, user_id)
  select cid, p.id from public.profiles p
   where p.active and p.role in ('board', 'admin') and public.exec_title(p.title) and p.id <> me.id
  on conflict (case_id, user_id) do nothing;
  get diagnostics n = row_count;
  if n = 0 then  -- no officers set up yet: ask the administrators
    insert into public.ia_rep_requests(case_id, user_id)
    select cid, p.id from public.profiles p where p.active and p.role = 'admin' and p.id <> me.id
    on conflict (case_id, user_id) do nothing;
    get diagnostics n = row_count;
  end if;
  update public.ia_cases set coverage = 'requested', coverage_requested_at = now() where id = cid;
  insert into public.ia_history(case_id, actor_id, action, changes)
  values (cid, me.id, 'member_request', jsonb_build_object('asked', n));
  perform public.log_action('ia.member_request', jsonb_build_object('case_id', cid));
  return cid;
end $$;
revoke all on function public.ia_member_request(timestamptz, text, text, text, text) from public, anon;
grant execute on function public.ia_member_request(timestamptz, text, text, text, text) to authenticated;

-- The member's own requests (last 60 days), with their Union Rep's name and phone once covered.
create or replace function public.ia_my_requests()
returns table(id uuid, created_at timestamptz, interview_at timestamptz, nature text, status text, rep_name text, rep_phone text)
language sql stable security definer set search_path = public as $$
  select c.id, c.created_at, c.interview_at, c.nature, c.status, c.rep_name,
         coalesce(nullif(d.phone, ''), nullif(rp.phone, ''))
    from public.ia_cases c
    left join public.board_directory d on d.profile_id = c.rep_id
    left join public.profiles rp on rp.id = c.rep_id
   where c.member_id = auth.uid() and c.member_requested and c.created_at > now() - interval '60 days'
   order by c.created_at desc
$$;
revoke all on function public.ia_my_requests() from public, anon;
grant execute on function public.ia_my_requests() to authenticated;

-- =====================================================================
-- 31. VOTE EMAILS
-- The notify function emails everyone when a vote opens, and emails each
-- voter a confirmation after they vote. This table only stops the same
-- email going out twice. It holds no times and never a member's choice.
-- =====================================================================
create table if not exists public.email_log (
  key text primary key check (length(key) <= 200)
);
alter table public.email_log enable row level security;
-- No policies: only the notify function (service role) reads or writes it.

-- Emailed voting links, per vote. Opening the link marks the member as verified
-- for that one vote, with no time limit after that. The link itself works for
-- 24 hours (Supabase: Email OTP Expiration = 86400). Never stores a choice.
create table if not exists public.vote_verified (
  kind    text not null check (kind in ('poll', 'bvote')),
  ref_id  uuid not null,
  user_id uuid not null references public.profiles(id) on delete cascade,
  primary key (kind, ref_id, user_id)
);
alter table public.vote_verified enable row level security;
-- No policies: only the functions below read or write it.

-- Called by the app right after it opens from an emailed voting link (?vote= or ?bvote=).
-- Counts only if this session was opened with an emailed link in the last 15 minutes.
create or replace function public.vote_link_verify(p_kind text, p_id uuid) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or p_kind not in ('poll', 'bvote') then return false; end if;
  if not exists (
    select 1 from jsonb_array_elements(coalesce(auth.jwt() -> 'amr', '[]'::jsonb)) a
     where a ->> 'method' in ('otp', 'magiclink')
       and (a ->> 'timestamp')::bigint >= extract(epoch from now())::bigint - 900) then return false; end if;
  if p_kind = 'poll' and not (public.is_member() and exists (select 1 from public.polls where id = p_id)) then return false; end if;
  if p_kind = 'bvote' and not exists (select 1 from public.board_votes v where v.id = p_id and public.board_vote_visible(v.audience)) then return false; end if;
  insert into public.vote_verified(kind, ref_id, user_id) values (p_kind, p_id, auth.uid()) on conflict do nothing;
  return true;
end $$;
revoke all on function public.vote_link_verify(text, uuid) from public, anon;
grant execute on function public.vote_link_verify(text, uuid) to authenticated;

create or replace function public.vote_is_verified(p_kind text, p_id uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and (
    exists (select 1 from public.vote_verified where kind = p_kind and ref_id = p_id and user_id = auth.uid())
    or public.vote_link_fresh())
$$;
revoke all on function public.vote_is_verified(text, uuid) from public, anon;
grant execute on function public.vote_is_verified(text, uuid) to authenticated;

-- =====================================================================
-- 32. ELECTIONS FOR AN OPEN BOARD SEAT
-- An administrator opens nominations (usually 2 weeks). Members nominate a
-- member, or themselves (By-Law 10: no second needed). The board asks each
-- nominee and marks who accepted. An administrator then opens a secret-ballot
-- vote (usually 1 week) with the accepted nominees as the choices. The vote
-- is an ordinary member vote, so it gets the same secrecy, emails and results.
-- The board gives the winner the title by hand (Members screen).
-- =====================================================================
create table if not exists public.elections (
  id                uuid primary key default gen_random_uuid(),
  seat              text not null check (length(trim(seat)) between 2 and 80),
  details           text not null default '' check (length(details) <= 2000),
  nominations_close timestamptz not null,
  nominations_open  timestamptz not null default now(),
  status            text not null default 'nominating' check (status in ('nominating', 'voting', 'cancelled')),
  poll_id           uuid references public.polls(id) on delete set null,
  created_by        uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at        timestamptz not null default now()
);
-- One nomination per member per election (they can change it until nominations close).
create table if not exists public.election_nominations (
  election_id  uuid not null references public.elections(id) on delete cascade,
  nominator_id uuid not null references public.profiles(id) on delete cascade,
  nominee_id   uuid not null references public.profiles(id) on delete cascade,
  primary key (election_id, nominator_id)
);
-- Everyone nominated, and their answer. Accepted nominees go on the ballot.
-- Answers are kept (who answered, when, and how) even after a decline.
create table if not exists public.election_nominees (
  election_id uuid not null references public.elections(id) on delete cascade,
  user_id     uuid not null references public.profiles(id) on delete cascade,
  status      text not null default 'pending' check (status in ('pending', 'accepted', 'declined')),
  primary key (election_id, user_id)
);
alter table public.election_nominees add column if not exists nominated_at timestamptz not null default now();
alter table public.election_nominees add column if not exists responded_at timestamptz;
alter table public.election_nominees add column if not exists responded_by uuid references public.profiles(id) on delete set null;
alter table public.election_nominees add column if not exists responded_via text check (responded_via in ('app', 'email', 'board'));
alter table public.elections add column if not exists nominations_open timestamptz not null default now();
alter table public.elections add column if not exists announce boolean not null default true;
alter table public.elections enable row level security;
-- Someone not in the app yet is nominated by their contact-list entry (section 41).
alter table public.election_nominations add column if not exists nominee_roster_id bigint references public.member_roster(id) on delete cascade;
alter table public.election_nominations alter column nominee_id drop not null;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'election_nominations_one_nominee') then
    alter table public.election_nominations add constraint election_nominations_one_nominee check ((nominee_id is null) <> (nominee_roster_id is null));
  end if;
end $$;
alter table public.election_nominations enable row level security;
alter table public.election_nominees enable row level security;
-- No policies: everything goes through the functions below.

-- nominating → confirming (nominations closed, board confirming) → voting → closed; or cancelled.
create or replace function public.election_state(e public.elections) returns text
language sql stable security definer set search_path = public as $$
  select case
    when e.status = 'cancelled' then 'cancelled'
    when e.poll_id is not null then coalesce((select case when p.closed_early_at is not null or now() >= p.closes_at then 'closed' else 'voting' end
                                                from public.polls p where p.id = e.poll_id), 'confirming')
    when e.status = 'nominating' and now() < e.nominations_open then 'scheduled'
    when e.status = 'nominating' and now() < e.nominations_close then 'nominating'
    else 'confirming' end
$$;

create or replace function public.election_list() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not public.is_member() then '[]'::jsonb
    else coalesce(jsonb_agg(x.j order by x.created_at desc), '[]'::jsonb) end
  from (
    select e.created_at, jsonb_build_object(
      'id', e.id, 'seat', e.seat, 'details', e.details, 'state', public.election_state(e),
      'nominations_close', e.nominations_close, 'nominations_open', e.nominations_open, 'poll_id', e.poll_id, 'created_at', e.created_at,
      'my_nominee', (select n.nominee_id from public.election_nominations n where n.election_id = e.id and n.nominator_id = auth.uid()),
      'my_nominee_key', (select coalesce('u:' || n.nominee_id::text, 'r:' || n.nominee_roster_id::text) from public.election_nominations n where n.election_id = e.id and n.nominator_id = auth.uid()),
      'my_nominee_name', (select coalesce(pp.full_name, rr.full_name) from public.election_nominations n left join public.profiles pp on pp.id = n.nominee_id
                            left join public.member_roster rr on rr.id = n.nominee_roster_id where n.election_id = e.id and n.nominator_id = auth.uid()),
      'my_status', (select n.status from public.election_nominees n where n.election_id = e.id and n.user_id = auth.uid()),
      -- Who declined this election's nomination, so members see it when they pick that person.
      'declined', (select coalesce(jsonb_agg(n.user_id), '[]'::jsonb) from public.election_nominees n where n.election_id = e.id and n.status = 'declined'),
      'my_responded_at', (select n.responded_at from public.election_nominees n where n.election_id = e.id and n.user_id = auth.uid()),
      -- Members see only accepted nominees. The board also sees everyone nominated, how many nominations each got, and their answer.
      'nominees', (select coalesce(jsonb_agg(jsonb_build_object(
            'user_id', u.id, 'name', u.full_name, 'status', coalesce(en.status, 'pending'),
            'count', case when public.is_board() then (select count(*) from public.election_nominations n where n.election_id = e.id and n.nominee_id = u.id) end,
            'nominated_at', case when public.is_board() then en.nominated_at end,
            'responded_at', case when public.is_board() then en.responded_at end,
            'responded_via', case when public.is_board() then en.responded_via end,
            'responded_by', case when public.is_board() then (select full_name from public.profiles where id = en.responded_by) end)
          order by u.full_name), '[]'::jsonb)
         from (select nominee_id as id from public.election_nominations where election_id = e.id and nominee_id is not null
               union select user_id from public.election_nominees where election_id = e.id) ids
         join public.profiles u on u.id = ids.id
         left join public.election_nominees en on en.election_id = e.id and en.user_id = u.id
         where public.is_board() or en.status = 'accepted')) as j
    from public.elections e
    where e.created_at > now() - interval '2 years'
  ) x
$$;
revoke all on function public.election_list() from public, anon;
grant execute on function public.election_list() to authenticated;

-- Nominations can be scheduled: they open at p_nominations_open (now if null), and the hourly job
-- announces them by app and email at that time.
drop function if exists public.election_create(text, text, timestamptz);
drop function if exists public.election_create(text, text, timestamptz, timestamptz);
create or replace function public.election_create(p_seat text, p_details text, p_nominations_close timestamptz, p_nominations_open timestamptz default null, p_announce boolean default true) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_open timestamptz := greatest(coalesce(p_nominations_open, now()), now());
begin
  if not public.is_admin() then raise exception 'Only an administrator can start an election.'; end if;
  if nullif(trim(coalesce(p_seat, '')), '') is null then raise exception 'Pick the board seat.'; end if;
  if p_nominations_close is null or p_nominations_close <= v_open then raise exception 'Nominations must close after they open.'; end if;
  if p_nominations_open > now() + interval '1 year' then raise exception 'Check the start date: it is more than a year away.'; end if;
  if exists (select 1 from public.elections e where lower(e.seat) = lower(trim(p_seat)) and public.election_state(e) in ('scheduled', 'nominating', 'confirming', 'voting')) then
    raise exception 'There is already an election under way for %.', trim(p_seat);
  end if;
  insert into public.elections(seat, details, nominations_open, nominations_close, announce) values (trim(p_seat), left(coalesce(p_details, ''), 2000), v_open, p_nominations_close, coalesce(p_announce, true))
  returning id into v_id;
  perform public.log_action('election.created', jsonb_build_object('seat', trim(p_seat), 'nominations_open', v_open, 'nominations_close', p_nominations_close));
  return v_id;
end $$;

create or replace function public.election_nominate(p_id uuid, p_nominee uuid) returns void
language plpgsql security definer set search_path = public as $$
declare e public.elections;
begin
  if not public.is_member() then raise exception 'Only active members can nominate.'; end if;
  if not public.dues_eligible(auth.uid()) then raise exception 'Only members on the current dues list can nominate. If that''s a mistake, contact an administrator.'; end if;
  select * into e from public.elections where id = p_id;
  if e.id is null then raise exception 'Election not found.'; end if;
  if public.election_state(e) <> 'nominating' then raise exception 'Nominations are closed.'; end if;
  if not exists (select 1 from public.profiles where id = p_nominee and active) then raise exception 'Pick an active member.'; end if;
  if not public.dues_eligible(p_nominee) then
    raise exception '% isn''t on the current dues list, so they can''t be nominated (By-Law 10: members in good standing).', (select full_name from public.profiles where id = p_nominee);
  end if;
  if exists (select 1 from public.election_nominees where election_id = p_id and user_id = p_nominee and status = 'declined') then
    raise exception '% has declined the nomination for this election.', (select full_name from public.profiles where id = p_nominee);
  end if;
  insert into public.election_nominations(election_id, nominator_id, nominee_id) values (p_id, auth.uid(), p_nominee)
  on conflict (election_id, nominator_id) do update set nominee_id = excluded.nominee_id, nominee_roster_id = null;
  insert into public.election_nominees(election_id, user_id) values (p_id, p_nominee) on conflict do nothing;
end $$;

-- The nominee answers for themselves, in the app or from the emailed buttons.
create or replace function public.election_respond(p_id uuid, p_answer text, p_via text default 'app') returns void
language plpgsql security definer set search_path = public as $$
declare e public.elections; other text;
begin
  if p_answer not in ('accepted', 'declined') then raise exception 'Accept or decline.'; end if;
  select * into e from public.elections where id = p_id;
  if e.id is null then raise exception 'Election not found.'; end if;
  if public.election_state(e) not in ('nominating', 'confirming') then raise exception 'Voting has already opened, so the ballot can''t change. Talk to the Election Official.'; end if;
  if not exists (select 1 from public.election_nominees where election_id = p_id and user_id = auth.uid()) then raise exception 'You haven''t been nominated for this seat.'; end if;
  if p_answer = 'accepted' and not public.dues_eligible(auth.uid()) then
    raise exception 'You aren''t on the current dues list, so you can''t accept. If that''s a mistake, contact an administrator.';
  end if;
  if p_answer = 'accepted' then
    select x.seat into other from public.election_nominees n join public.elections x on x.id = n.election_id
     where n.user_id = auth.uid() and n.status = 'accepted' and x.id <> p_id and public.election_state(x) in ('scheduled', 'nominating', 'confirming', 'voting') limit 1;
    if other is not null then raise exception 'You already accepted the nomination for %. By-Law 10, Sec. 2 allows only one position. Decline that one first.', other; end if;
  end if;
  update public.election_nominees set status = p_answer, responded_at = now(), responded_by = auth.uid(),
         responded_via = case when p_via = 'email' then 'email' else 'app' end
   where election_id = p_id and user_id = auth.uid();
  perform public.log_action('election.response', jsonb_build_object('seat', e.seat, 'nominee', (select full_name from public.profiles where id = auth.uid()),
    'answer', p_answer, 'via', case when p_via = 'email' then 'email' else 'app' end));
end $$;
revoke all on function public.election_respond(uuid, text, text) from public, anon;
grant execute on function public.election_respond(uuid, text, text) to authenticated;

-- The board records a nominee's answer, or adds a nominee. p_status: pending, accepted or declined.
create or replace function public.election_set_nominee(p_id uuid, p_user uuid, p_status text) returns void
language plpgsql security definer set search_path = public as $$
declare e public.elections; other text;
begin
  if not public.is_board() then raise exception 'Board members only.'; end if;
  if p_status not in ('pending', 'accepted', 'declined') then raise exception 'Unknown answer.'; end if;
  select * into e from public.elections where id = p_id;
  if e.id is null then raise exception 'Election not found.'; end if;
  if public.election_state(e) not in ('nominating', 'confirming') then raise exception 'The nominee list is locked once voting opens.'; end if;
  if not exists (select 1 from public.profiles where id = p_user and active) then raise exception 'Pick an active member.'; end if;
  if p_status <> 'declined' and not public.dues_eligible(p_user) then
    raise exception '% isn''t on the current dues list (By-Law 10: members in good standing). An administrator can set their membership status to Keep on their page.', (select full_name from public.profiles where id = p_user);
  end if;
  if p_status = 'accepted' then
    -- By-Law 10, Sec. 2: a member may not be nominated for more than one Executive Board position.
    select x.seat into other from public.election_nominees n join public.elections x on x.id = n.election_id
     where n.user_id = p_user and n.status = 'accepted' and x.id <> p_id and public.election_state(x) in ('scheduled', 'nominating', 'confirming', 'voting') limit 1;
    if other is not null then raise exception 'Already an accepted nominee for %. By-Law 10, Sec. 2 allows only one position.', other; end if;
  end if;
  insert into public.election_nominees(election_id, user_id, status, responded_at, responded_by, responded_via)
  values (p_id, p_user, p_status, case when p_status <> 'pending' then now() end, case when p_status <> 'pending' then auth.uid() end, case when p_status <> 'pending' then 'board' end)
  on conflict (election_id, user_id) do update set status = excluded.status,
    responded_at = case when excluded.status <> 'pending' then now() else public.election_nominees.responded_at end,
    responded_by = case when excluded.status <> 'pending' then auth.uid() else public.election_nominees.responded_by end,
    responded_via = case when excluded.status <> 'pending' then 'board' else public.election_nominees.responded_via end
  where excluded.status <> 'pending' or public.election_nominees.status = 'pending';
  perform public.log_action('election.nominee', jsonb_build_object('seat', e.seat, 'nominee', (select full_name from public.profiles where id = p_user), 'status', p_status));
end $$;

create or replace function public.election_close_nominations(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Only an administrator can close nominations.'; end if;
  update public.elections set nominations_close = now() where id = p_id and status = 'nominating' and nominations_close > now();
end $$;

-- Opens the secret-ballot vote with the accepted nominees. Returns the vote's id.
create or replace function public.election_open_vote(p_id uuid, p_closes_at timestamptz) returns uuid
language plpgsql security definer set search_path = public as $$
declare e public.elections; names text[]; v_poll uuid;
begin
  if not public.is_admin() then raise exception 'Only an administrator can open the vote.'; end if;
  select * into e from public.elections where id = p_id for update;
  if e.id is null then raise exception 'Election not found.'; end if;
  if public.election_state(e) <> 'confirming' then raise exception 'Close nominations before opening the vote.'; end if;
  select array_agg(u.full_name order by u.full_name) into names
    from public.election_nominees n join public.profiles u on u.id = n.user_id
   where n.election_id = p_id and n.status = 'accepted' and u.active;
  if coalesce(cardinality(names), 0) = 0 then raise exception 'Mark at least one nominee as accepted first.'; end if;
  if 'Write-in' = any(names) then raise exception 'A nominee can''t be named Write-in.'; end if;
  if cardinality(names) > 9 then raise exception 'A vote can list at most 9 nominees.'; end if;
  v_poll := public.create_poll('Election: ' || e.seat,
    'Secret ballot to fill the ' || e.seat || ' seat. Nominees: ' || array_to_string(names, ', ') || '.'
      || ' To vote for someone else, choose Write-in and type their name.'
      || case when e.details <> '' then E'\n\n' || e.details else '' end,
    names || array['Write-in'],
    now(), p_closes_at);
  update public.polls set allow_writein = true where id = v_poll;
  update public.elections set poll_id = v_poll, status = 'voting' where id = p_id;
  return v_poll;
end $$;

create or replace function public.election_cancel(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare e public.elections;
begin
  if not public.is_admin() then raise exception 'Only an administrator can cancel an election.'; end if;
  select * into e from public.elections where id = p_id;
  if e.id is null then raise exception 'Election not found.'; end if;
  if public.election_state(e) = 'voting' then raise exception 'Voting is open. Close or delete the vote first.'; end if;
  update public.elections set status = 'cancelled' where id = p_id;
  perform public.log_action('election.cancelled', jsonb_build_object('seat', e.seat));
end $$;

do $$ declare f text; begin
  foreach f in array array['election_create(text, text, timestamptz, timestamptz, boolean)', 'election_nominate(uuid, uuid)', 'election_set_nominee(uuid, uuid, text)',
                           'election_close_nominations(uuid)', 'election_open_vote(uuid, timestamptz)', 'election_cancel(uuid)'] loop
    execute 'revoke all on function public.' || f || ' from public, anon';
    execute 'grant execute on function public.' || f || ' to authenticated';
  end loop;
end $$;
revoke all on function public.election_state(public.elections) from public, anon, authenticated;

-- =====================================================================
-- 33. LIVE ELECTION RESULTS FOR THE ELECTION OFFICIAL
-- While an election vote is open, administrators and the Vice President
-- (the Election Official, By-Law 6, Sec. 4, unless the Vice President seat is
-- on the ballot) see running totals. Nobody on the ballot sees them. Only
-- totals: the app never knows who voted for whom. Gone once voting closes.
-- =====================================================================
create or replace function public.election_live() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'election_id', e.id, 'seat', e.seat, 'poll_id', p.id, 'closes_at', p.closes_at, 'options', p.options,
      'counts', (select jsonb_agg(t.votes order by t.option_index) from public.poll_tallies t where t.poll_id = p.id),
      'writeins', (select coalesce(jsonb_agg(jsonb_build_object('name', w.name, 'votes', w.votes) order by w.votes desc, w.name), '[]'::jsonb)
                     from public.poll_writein_tallies w where w.poll_id = p.id),
      'turnout', (select count(*) from public.poll_voters v where v.poll_id = p.id),
      'eligible', (select count(*) from public.profiles where active))
    order by p.closes_at), '[]'::jsonb)
  from public.elections e
  join public.polls p on p.id = e.poll_id
  join public.profiles me on me.id = auth.uid() and me.active
  where e.status <> 'cancelled' and p.closed_early_at is null and now() >= p.opens_at and now() < p.closes_at
    and (me.role = 'admin' or (me.role in ('board', 'admin') and me.title = 'Vice President' and lower(e.seat) <> 'vice president'))
    and not exists (select 1 from public.election_nominees n where n.election_id = e.id and n.user_id = me.id and n.status = 'accepted')
$$;
revoke all on function public.election_live() from public, anon;
grant execute on function public.election_live() to authenticated;

-- With running totals visible, a list of who has voted could be matched against
-- them. So for an election, the "who has voted" list stays hidden until voting closes.
create or replace function public.poll_voter_list(p_id uuid) returns table(full_name text, badge_number text)
language sql stable security definer set search_path = public as $$
  select coalesce(pr.full_name, 'Former member (account deleted)'), pr.badge_number from public.poll_voters v left join public.profiles pr on pr.id = v.user_id
  where v.poll_id = p_id and public.is_admin()
    and not exists (select 1 from public.polls p join public.elections e on e.poll_id = p.id
                     where p.id = p_id and p.closed_early_at is null and now() < p.closes_at)
  order by 1
$$;


-- =====================================================================
-- 34. WRITE-IN NAME SUGGESTIONS
-- As a member types a write-in name, suggest people from the seniority lists
-- (and members in the app). Names only, never dates or ranks, and only on an
-- open election ballot. Nicknames work both ways: "John Smi" finds Jonathan Smith.
-- =====================================================================
create table if not exists public.name_nicknames (
  formal text not null,
  nick   text not null,
  primary key (formal, nick)
);
alter table public.name_nicknames enable row level security;
-- No policies: read only by writein_suggest().
insert into public.name_nicknames(formal, nick)
select f, unnest(string_to_array(n, ',')) from (values
  ('jonathan','jon,john,johnny,jonny'), ('johnathan','jon,john,johnny'), ('john','jack,johnny,jon'),
  ('william','will,bill,billy,willie,liam'), ('robert','rob,bob,bobby,robbie,bert'), ('richard','rich,rick,ricky,richie,dick'),
  ('michael','mike,mikey,mick,mickey'), ('christopher','chris,topher,kit'), ('christian','chris'), ('christina','chris,tina,christy'),
  ('christine','chris,tina,christy'), ('matthew','matt,matty'), ('nicholas','nick,nicky,nic'), ('anthony','tony'),
  ('joseph','joe,joey'), ('james','jim,jimmy,jamie'), ('thomas','tom,tommy'), ('daniel','dan,danny'), ('david','dave,davey'),
  ('steven','steve,stevie'), ('stephen','steve,stevie'), ('edward','ed,eddie,ted,ned'), ('benjamin','ben,benny'),
  ('samuel','sam,sammy'), ('samantha','sam,sammy'), ('alexander','alex,al,xander'), ('alexandra','alex,lexi,sandra'),
  ('andrew','andy,drew'), ('timothy','tim,timmy'), ('kenneth','ken,kenny'), ('ronald','ron,ronnie'), ('donald','don,donnie'),
  ('gerald','jerry,gerry'), ('jeffrey','jeff'), ('geoffrey','jeff'), ('gregory','greg'), ('patrick','pat,patty'),
  ('patricia','pat,patty,trish,tricia'), ('charles','charlie,chuck,chas'), ('theodore','ted,teddy,theo'),
  ('zachary','zach,zack'), ('jacob','jake'), ('joshua','josh'), ('jennifer','jen,jenny'), ('jessica','jess,jessie'),
  ('elizabeth','liz,beth,betty,lizzie,eliza'), ('katherine','kate,katie,kathy,kat'), ('kathryn','kate,katie,kathy,kat'),
  ('catherine','cathy,kate,katie,cat'), ('margaret','maggie,meg,peggy'), ('rebecca','becky,becca'), ('susan','sue,susie'),
  ('deborah','deb,debbie'), ('kimberly','kim'), ('victoria','vicky,tori'), ('abigail','abby'), ('nathaniel','nate,nat'),
  ('nathan','nate'), ('douglas','doug'), ('frederick','fred,freddie'), ('leonard','len,lenny,leo'), ('lawrence','larry'),
  ('raymond','ray'), ('phillip','phil'), ('philip','phil'), ('peter','pete'), ('gabriel','gabe'), ('vincent','vince,vinny'),
  ('jerome','jerry'), ('francis','frank,fran'), ('franklin','frank'), ('henry','hank,harry'), ('harold','harry,hal'),
  ('walter','walt'), ('albert','al,bert'), ('alan','al'), ('allen','al'), ('eugene','gene'), ('terrence','terry'),
  ('terence','terry'), ('cameron','cam'), ('dominic','dom'), ('mitchell','mitch'), ('russell','russ'), ('randall','randy'),
  ('bradley','brad'), ('nicole','nikki,nicki'), ('amanda','mandy'), ('melissa','missy,mel'), ('pamela','pam'),
  ('cynthia','cindy'), ('sandra','sandy'), ('teresa','terry,tess'), ('theresa','terry,tess'), ('angela','angie'),
  ('stephanie','steph'), ('danielle','dani'), ('jacqueline','jackie'), ('joanne','jo'), ('joanna','jo'), ('judith','judy'),
  ('dorothy','dot,dottie'), ('valerie','val'), ('jeremy','jerry'), ('jeremiah','jerry'), ('maxwell','max'), ('maximilian','max'),
  ('frances','fran'), ('ronda','ronnie'), ('veronica','ronnie'), ('gwendolyn','gwen'), ('josephine','jo,josie'),
  ('isabella','bella,izzy'), ('isabel','izzy'), ('kristopher','kris'), ('kristen','kris'), ('mathew','matt')
) v(f, n)
on conflict do nothing;

create or replace function public.writein_suggest(p_poll uuid, p_q text) returns jsonb
language sql stable security definer set search_path = public as $$
  with q as (
    select array_agg(t) toks from (
      select public.norm_name(x) t from unnest(regexp_split_to_array(trim(coalesce(p_q, '')), '[\s,]+')) x) z where t <> ''),
  ok as (
    select public.is_member() and exists (select 1 from public.polls p where p.id = p_poll and p.allow_writein
             and p.closed_early_at is null and now() >= p.opens_at and now() < p.closes_at)
       and length(array_to_string((select toks from q), '')) >= 2 as go),
  people as (
    select 1 src, s.first_name f, s.last_names l, null::text pref,
           trim(s.first_name || ' ' || array_to_string(s.last_names, ' ')) display
      from public.seniority_list s where s.first_name is not null
    union all
    select 2, split_part(trim(pr.full_name), ' ', 1), (regexp_split_to_array(trim(pr.full_name), '\s+'))[2:], pr.preferred_name, trim(pr.full_name)
      from public.profiles pr where pr.active and coalesce(trim(pr.full_name), '') <> ''),
  cand as (
    select pe.*, public.norm_name(pe.f) nf,
           array(select public.norm_name(x) from unnest(pe.l) x) nl,
           array[public.norm_name(pe.f), public.norm_name(pe.pref)]
             || array(select nick from public.name_nicknames where formal = public.norm_name(pe.f))
             || array(select formal from public.name_nicknames where nick = public.norm_name(pe.f)) fv
      from people pe, ok where ok.go),
  hit as (
    select distinct on (c.nf || '|' || array_to_string(c.nl, '|')) c.display, c.src
      from cand c, q
     where not exists (
       select 1 from unnest(q.toks) t
        where not exists (select 1 from unnest(c.fv) v where v <> '' and v like t || '%')
          and not exists (select 1 from unnest(c.nl) v where v <> '' and v like t || '%'))
     order by c.nf || '|' || array_to_string(c.nl, '|'), c.src)
  select coalesce((select jsonb_agg(display order by display) from (select display from hit order by display limit 8) h), '[]'::jsonb)
$$;
revoke all on function public.writein_suggest(uuid, text) from public, anon;
grant execute on function public.writein_suggest(uuid, text) to authenticated;

-- =====================================================================
-- 35. COUNTY DUES LIST (who is a current member)
-- The County's union-dues deduction files (Law enforcement and Dispatch)
-- are loaded here each pay period. They decide who can vote and be
-- nominated (members in good standing, By-Law 10), supply write-in names,
-- and keep the roster current. Administrators only; never on GitHub.
-- Board members and administrators are always eligible: Executive Board
-- members are exempt from dues during their term (By-Law 14, Sec. 2).
-- =====================================================================
create table if not exists public.dues_list (
  employee_id text primary key,
  last_name   text not null,
  first_name  text not null,
  middle      text,
  unit        text not null check (unit in ('Law enforcement', 'Dispatch')),
  amount      numeric(8, 2),
  plan        text,
  pay_period  date not null,
  loaded_at   timestamptz not null default now()
);
alter table public.dues_list enable row level security;
drop policy if exists "dues list admin read" on public.dues_list;
create policy "dues list admin read" on public.dues_list for select using (public.is_admin());

alter table public.member_roster add column if not exists employee_id text;
alter table public.member_roster add column if not exists dues_status text check (dues_status in ('paying', 'zero', 'not_on_list'));
alter table public.profiles add column if not exists dues_employee_id text;
alter table public.profiles add column if not exists dues_override boolean not null default false;

-- Find one person on the dues list by name. Nicknames count ("Chris" = Christopher). Ambiguous → null.
create or replace function public.dues_match(p_full text, p_pref text default null) returns text
language sql stable security definer set search_path = public as $$
  with t as (
    select array_agg(public.norm_name(x) order by i) toks
      from unnest(regexp_split_to_array(trim(coalesce(p_full, '')), '\s+')) with ordinality u(x, i)
     where public.norm_name(x) not in ('', 'jr', 'sr', 'ii', 'iii', 'iv')),
  w as (
    select toks[1] f, toks[array_length(toks, 1)] l, array_to_string(toks[2:], '') lfull, public.norm_name(p_pref) pf from t
     where array_length(toks, 1) >= 2),
  m as (
    select d.employee_id from public.dues_list d, w
     where public.norm_name(d.last_name) in (w.l, w.lfull)
       and (public.norm_name(d.first_name) in (w.f, w.pf)
            or exists (select 1 from public.name_nicknames n where (n.formal = public.norm_name(d.first_name) and n.nick in (w.f, w.pf))
                                                                 or (n.nick = public.norm_name(d.first_name) and n.formal in (w.f, w.pf))))),
  -- Fallback: same last name and first initial, when only one person on the list fits.
  i as (
    select d.employee_id from public.dues_list d, w
     where public.norm_name(d.last_name) in (w.l, w.lfull) and left(public.norm_name(d.first_name), 1) = left(w.f, 1))
  select case when (select count(*) from m) = 1 then (select employee_id from m)
              when (select count(*) from m) = 0 and (select count(*) from i) = 1 then (select employee_id from i) end
$$;
revoke all on function public.dues_match(text, text) from public, anon, authenticated;

-- Links one new account to its person on the dues list, by the same rules as a full sync.
create or replace function public.dues_link_account(p_user uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v text;
begin
  select public.dues_match(full_name, preferred_name) into v from public.profiles where id = p_user and dues_employee_id is null;
  if v is not null and not exists (select 1 from public.profiles where dues_employee_id = v) then
    update public.profiles set dues_employee_id = v where id = p_user;
  end if;
end $$;
revoke all on function public.dues_link_account(uuid) from public, anon, authenticated;

-- In good standing for voting and running: on the current dues list, a board member or administrator,
-- or verified by an administrator. Until a dues list is loaded, everyone active counts.
create or replace function public.dues_eligible(p_user uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles p where p.id = p_user and p.active and (
      p.role in ('board', 'admin') or p.dues_override
      or not exists (select 1 from public.dues_list)
      or exists (select 1 from public.dues_list d where d.employee_id = p.dues_employee_id)))
$$;
revoke all on function public.dues_eligible(uuid) from public, anon, authenticated;

-- After a new dues list is loaded: link app accounts, update the roster, add anyone missing.
create or replace function public.dues_sync_internal() returns jsonb
language plpgsql security definer set search_path = public as $$
declare added int; linked int;
begin
  if not exists (select 1 from public.dues_list) then return jsonb_build_object('error', 'No dues list loaded'); end if;
  -- App accounts: link by name where not linked yet, and only if no other account has that person.
  update public.profiles p set dues_employee_id = x.eid
    from (select id, eid from (select p2.id, public.dues_match(p2.full_name, p2.preferred_name) eid, count(*) over (partition by public.dues_match(p2.full_name, p2.preferred_name)) n
                                 from public.profiles p2 where p2.dues_employee_id is null) y where n = 1) x
   where p.id = x.id and x.eid is not null
     and not exists (select 1 from public.profiles o where o.dues_employee_id = x.eid);
  get diagnostics linked = row_count;
  -- Roster: link by name, then refresh unit and dues status.
  -- A dues-payer listed twice on the roster links only once; the other copy shows as not on the list for review.
  update public.member_roster r set employee_id = x.eid
    from (select id, eid from (select r2.id, public.dues_match(r2.full_name) eid, row_number() over (partition by public.dues_match(r2.full_name) order by r2.email is null, r2.id) k
                                 from public.member_roster r2 where r2.employee_id is null) y where k = 1) x
   where r.id = x.id and x.eid is not null
     and not exists (select 1 from public.member_roster o where o.employee_id = x.eid);
  update public.member_roster r set
    dues_status = case when d.employee_id is null then 'not_on_list' when coalesce(d.amount, 0) > 0 then 'paying' else 'zero' end,
    unit = coalesce(d.unit, r.unit)
    from public.member_roster r2 left join public.dues_list d on d.employee_id = r2.employee_id
   where r.id = r2.id;
  -- Anyone paying dues who isn't on the roster yet.
  insert into public.member_roster(full_name, unit, employee_id, dues_status)
  select d.first_name || ' ' || d.last_name, d.unit, d.employee_id, case when coalesce(d.amount, 0) > 0 then 'paying' else 'zero' end
    from public.dues_list d
   where not exists (select 1 from public.member_roster r where r.employee_id = d.employee_id);
  get diagnostics added = row_count;
  perform public.dues_fill_jobs();
  return jsonb_build_object(
    'dues', (select count(*) from public.dues_list),
    'pay_period', (select max(pay_period) from public.dues_list),
    'accounts_linked_now', linked,
    'accounts_not_on_list', (select count(*) from public.profiles p where p.active and not public.dues_eligible(p.id)),
    'roster_added', added,
    'roster_paying', (select count(*) from public.member_roster where dues_status = 'paying'),
    'roster_zero', (select count(*) from public.member_roster where dues_status = 'zero'),
    'roster_not_on_list', (select count(*) from public.member_roster where dues_status = 'not_on_list'));
end $$;
revoke all on function public.dues_sync_internal() from public, anon, authenticated;

-- Administrators: dues status of every app account: see section 43. The old Verified checkbox is gone.
drop function if exists public.dues_set_override(uuid, boolean);

-- Write-in suggestions come from the dues list (current members) once one is loaded.
create or replace function public.writein_suggest(p_poll uuid, p_q text) returns jsonb
language sql stable security definer set search_path = public as $$
  with q as (
    select array_agg(t) toks from (
      select public.norm_name(x) t from unnest(regexp_split_to_array(trim(coalesce(p_q, '')), '[\s,]+')) x) z where t <> ''),
  ok as (
    select public.is_member() and exists (select 1 from public.polls p where p.id = p_poll and p.allow_writein
             and p.closed_early_at is null and now() >= p.opens_at and now() < p.closes_at)
       and length(array_to_string((select toks from q), '')) >= 2 as go),
  people as (
    select 1 src, d.first_name f, regexp_split_to_array(d.last_name, '[\s-]+') l, null::text pref, d.first_name || ' ' || d.last_name display
      from public.dues_list d
    union all
    select 2, s.first_name, s.last_names, null::text, trim(s.first_name || ' ' || array_to_string(s.last_names, ' '))
      from public.seniority_list s where s.first_name is not null and not exists (select 1 from public.dues_list)
    union all
    select 3, split_part(trim(pr.full_name), ' ', 1), (regexp_split_to_array(trim(pr.full_name), '\s+'))[2:], pr.preferred_name, trim(pr.full_name)
      from public.profiles pr where pr.active and coalesce(trim(pr.full_name), '') <> '' and public.dues_eligible(pr.id)),
  cand as (
    select pe.*, public.norm_name(pe.f) nf,
           array(select public.norm_name(x) from unnest(pe.l) x) nl,
           array[public.norm_name(pe.f), public.norm_name(pe.pref)]
             || array(select nick from public.name_nicknames where formal = public.norm_name(pe.f))
             || array(select formal from public.name_nicknames where nick = public.norm_name(pe.f)) fv
      from people pe, ok where ok.go),
  hit as (
    select distinct on (c.nf || '|' || array_to_string(c.nl, '')) c.display, c.src
      from cand c, q
     where not exists (
       select 1 from unnest(q.toks) t
        where not exists (select 1 from unnest(c.fv) v where v <> '' and v like t || '%')
          and not exists (select 1 from unnest(c.nl) v where v <> '' and v like t || '%'))
     order by c.nf || '|' || array_to_string(c.nl, ''), c.src)
  select coalesce((select jsonb_agg(display order by display) from (select display from hit order by display limit 8) h), '[]'::jsonb)
$$;

-- Only members in good standing can be nominated (nominees asked/accepted) or vote in member votes.
create or replace function public.election_ineligible() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not public.is_member() then '[]'::jsonb else
    coalesce((select jsonb_agg(p.id) from public.profiles p where p.active and not public.dues_eligible(p.id)), '[]'::jsonb) end
$$;
revoke all on function public.election_ineligible() from public, anon;
grant execute on function public.election_ineligible() to authenticated;


-- =====================================================================
-- 36. DUES LIST DECISIONS (kept, quit, retired, unknown)
-- People not on the County dues list whom the board has reviewed. They
-- survive each new dues load. "Keep" counts as a member in good standing
-- (for example Executive Board members, who pay no dues: By-Law 14, Sec. 2).
-- Administrators only.
-- =====================================================================
create or replace function public.name_key(t text) returns text
language sql immutable as $$
  select public.norm_name(split_part(trim(coalesce(t, '')), ' ', 1)) || '|' ||
         public.norm_name((regexp_split_to_array(trim(coalesce(t, '')), '\s+'))[array_length(regexp_split_to_array(trim(coalesce(t, '')), '\s+'), 1)])
$$;
create table if not exists public.dues_exceptions (
  name_key   text primary key,
  full_name  text not null,
  status     text not null check (status in ('keep', 'quit', 'retired', 'unknown')),
  decided_at timestamptz not null default now()
);
alter table public.dues_exceptions enable row level security;
-- No policies: read only through the functions below.
alter table public.dues_exceptions add column if not exists note text;
alter table public.dues_exceptions add column if not exists decided_by uuid references public.profiles(id) on delete set null;

-- Does this name go with a saved decision's name? Nicknames count both ways.
create or replace function public.name_alike(p_full text, p_pref text, p_key text) returns boolean
language sql stable security definer set search_path = public as $$
  select split_part(p_key, '|', 2) = split_part(public.name_key(p_full), '|', 2)
     and (split_part(p_key, '|', 1) in (split_part(public.name_key(p_full), '|', 1), public.norm_name(p_pref))
          or exists (select 1 from public.name_nicknames n
                      where (n.formal = split_part(p_key, '|', 1) and n.nick in (split_part(public.name_key(p_full), '|', 1), public.norm_name(p_pref)))
                         or (n.nick = split_part(p_key, '|', 1) and n.formal in (split_part(public.name_key(p_full), '|', 1), public.norm_name(p_pref)))))
$$;
revoke all on function public.name_alike(text, text, text) from public, anon, authenticated;

-- "Verified member" used to be a separate checkbox on the account. It is now Keep, so there is one status.
-- Runs once per verified account: after this no account has the old mark.
delete from public.dues_exceptions x using public.profiles p
 where p.dues_override and public.name_alike(p.full_name, p.preferred_name, x.name_key);
insert into public.dues_exceptions(name_key, full_name, status, note)
select distinct on (public.name_key(p.full_name)) public.name_key(p.full_name), p.full_name, 'keep', 'Verified by an administrator earlier'
  from public.profiles p where p.dues_override and coalesce(trim(p.full_name), '') <> ''
on conflict (name_key) do update set status = 'keep', note = excluded.note, decided_at = now();
update public.profiles set dues_override = false where dues_override;

-- The board's decision for a name, nicknames included ("Bob" finds Robert).
create or replace function public.dues_exception_for(p_full text, p_pref text default null) returns text
language sql stable security definer set search_path = public as $$
  select x.status from public.dues_exceptions x
   where public.name_alike(p_full, p_pref, x.name_key)
   order by x.name_key = public.name_key(p_full) desc, x.decided_at desc   -- the exact name first
   limit 1
$$;
revoke all on function public.dues_exception_for(text, text) from public, anon, authenticated;

-- Good standing also counts anyone the board marked Keep.
create or replace function public.dues_eligible(p_user uuid) returns boolean
language sql stable security definer set search_path = public as $$
  -- Quit or Retired always wins, even over the dues list (the County file can lag) or a board seat.
  select exists (select 1 from public.profiles p where p.id = p_user and p.active
      and coalesce(public.dues_exception_for(p.full_name, p.preferred_name), '') not in ('quit', 'retired')
      and (p.role in ('board', 'admin')
            or not exists (select 1 from public.dues_list)
            or exists (select 1 from public.dues_list d where d.employee_id = p.dues_employee_id)
            or public.dues_exception_for(p.full_name, p.preferred_name) = 'keep'))
$$;
revoke all on function public.dues_eligible(uuid) from public, anon, authenticated;

-- Write-in suggestions: the dues list, minus anyone the board marked Quit or Retired.
create or replace function public.writein_suggest(p_poll uuid, p_q text) returns jsonb
language sql stable security definer set search_path = public as $$
  with q as (
    select array_agg(t) toks from (
      select public.norm_name(x) t from unnest(regexp_split_to_array(trim(coalesce(p_q, '')), '[\s,]+')) x) z where t <> ''),
  ok as (
    select public.is_member() and exists (select 1 from public.polls p where p.id = p_poll and p.allow_writein
             and p.closed_early_at is null and now() >= p.opens_at and now() < p.closes_at)
       and length(array_to_string((select toks from q), '')) >= 2 as go),
  people as (
    select 1 src, d.first_name f, regexp_split_to_array(d.last_name, '[\s-]+') l, null::text pref, d.first_name || ' ' || d.last_name display
      from public.dues_list d where coalesce(public.dues_exception_for(d.first_name || ' ' || d.last_name), '') not in ('quit', 'retired')
    union all
    select 2, s.first_name, s.last_names, null::text, trim(s.first_name || ' ' || array_to_string(s.last_names, ' '))
      from public.seniority_list s where s.first_name is not null and not exists (select 1 from public.dues_list)
    union all
    select 3, split_part(trim(pr.full_name), ' ', 1), (regexp_split_to_array(trim(pr.full_name), '\s+'))[2:], pr.preferred_name, trim(pr.full_name)
      from public.profiles pr where pr.active and coalesce(trim(pr.full_name), '') <> '' and public.dues_eligible(pr.id)),
  cand as (
    select pe.*, public.norm_name(pe.f) nf,
           array(select public.norm_name(x) from unnest(pe.l) x) nl,
           array[public.norm_name(pe.f), public.norm_name(pe.pref)]
             || array(select nick from public.name_nicknames where formal = public.norm_name(pe.f))
             || array(select formal from public.name_nicknames where nick = public.norm_name(pe.f)) fv
      from people pe, ok where ok.go),
  hit as (
    select distinct on (c.nf || '|' || array_to_string(c.nl, '')) c.display, c.src
      from cand c, q
     where not exists (
       select 1 from unnest(q.toks) t
        where not exists (select 1 from unnest(c.fv) v where v <> '' and v like t || '%')
          and not exists (select 1 from unnest(c.nl) v where v <> '' and v like t || '%'))
     order by c.nf || '|' || array_to_string(c.nl, ''), c.src)
  select coalesce((select jsonb_agg(display order by display) from (select display from hit order by display limit 8) h), '[]'::jsonb)
$$;


-- =====================================================================
-- 37. JOIN WITH YOUR EMPLOYEE NUMBER
-- Anyone on the County dues list can join without an invite code: their
-- employee number must be on the list and the last name they type must match
-- it. One account per employee number. Quit or Retired (section 36) can't.
-- Someone marked Keep can too, if the contact list has their number.
-- Anything that doesn't match goes to the board as an invite request.
-- Invite codes still work for everyone else (board members, Keep, others).
-- =====================================================================
create unique index if not exists profiles_dues_employee_id on public.profiles(dues_employee_id) where dues_employee_id is not null;

-- Limits tries from one place, so numbers can't be guessed.
create table if not exists public.employee_join_attempts (
  ip text not null,
  at timestamptz not null default now()
);
create index if not exists employee_join_attempts_at on public.employee_join_attempts(ip, at);
alter table public.employee_join_attempts enable row level security;
-- A roomful of members on one Wi-Fi can all join: only wrong tries count against a network.
-- Every try counts against its employee number, so nobody can keep guessing at one person.
alter table public.employee_join_attempts add column if not exists emp text;
alter table public.employee_join_attempts add column if not exists failed boolean not null default true;
create index if not exists employee_join_attempts_emp on public.employee_join_attempts(emp, at);

-- Does this name end with the last name on the dues list? ("Samuel J. Vander Bent" ends with "VanderBent"; Jr, Sr, II… ignored)
create or replace function public.last_name_matches(p_full text, p_last text) returns boolean
language sql immutable as $$
  select public.norm_name(p_last) <> '' and
         public.norm_name(regexp_replace(trim(coalesce(p_full, '')), '[\s,]+(jr|sr|ii|iii|iv)\.?$', '', 'i')) like '%' || public.norm_name(p_last)
$$;

-- Does the first name fit the dues list? Nicknames count ("Bob" = Robert), and so does going by a middle name.
create or replace function public.first_name_matches(p_full text, p_first text, p_middle text) returns boolean
language sql stable security definer set search_path = public as $$
  with t as (select public.norm_name(split_part(trim(coalesce(p_full, '')), ' ', 1)) f,
                    public.norm_name(split_part(trim(coalesce(p_first, '')), ' ', 1)) d,
                    public.norm_name(p_first) dfull, public.norm_name(p_middle) m)
  select f <> '' and (f in (d, dfull) or (length(m) > 1 and f = m)
         or exists (select 1 from public.name_nicknames n where (n.formal = d and n.nick = f) or (n.nick = d and n.formal = f))
         -- two short forms of the same name: "Bob" and "Rob"
         or exists (select 1 from public.name_nicknames a join public.name_nicknames b on b.formal = a.formal where a.nick = d and b.nick = f))
    from t
$$;
revoke all on function public.first_name_matches(text, text, text) from public, anon, authenticated;

-- Board members aren't on the dues list. An unused board invite marked auto_join lets its owner in without
-- anyone approving: when they ask to join, their invite link is emailed to the address the union already has.
-- A name or number alone never gives board access.
alter table public.invite_codes add column if not exists auto_join boolean not null default false;
alter table public.invite_codes add column if not exists auto_sent_at timestamptz;

create or replace function public.board_join_invite(p_full text) returns text
language sql stable security definer set search_path = public as $$
  select min(i.code) from public.invite_codes i
   where i.auto_join and i.role = 'board' and i.used_by is null and not i.revoked and (i.expires_at is null or i.expires_at > now())
     and (public.name_alike(p_full, null, public.name_key(i.full_name))
          or exists (select 1 from public.board_directory b where b.invite_code = i.code and public.name_alike(p_full, null, public.name_key(b.name))))
  having count(*) = 1
$$;
revoke all on function public.board_join_invite(text) from public, anon, authenticated;

-- For the notify function only. Returns {code, email, name} to send, {wait: true} if it went out in the last
-- 15 minutes, or null when this request isn't a board member's. The email typed on the request is never used.
create or replace function public.board_join_claim(p_request uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r public.invite_requests%rowtype; i public.invite_codes%rowtype; v_email text;
begin
  select * into r from public.invite_requests where id = p_request and status = 'pending';
  if not found then return null; end if;
  select * into i from public.invite_codes where code = public.board_join_invite(r.full_name) for update;
  if not found then return null; end if;
  if i.auto_sent_at > now() - interval '15 minutes' then return jsonb_build_object('wait', true, 'code', i.code); end if;
  select min(lower(trim(m.email))) into v_email from public.member_roster m
   where coalesce(trim(m.email), '') <> '' and public.name_alike(i.full_name, null, public.name_key(m.full_name))
  having count(distinct lower(trim(m.email))) = 1;
  if v_email is null then return null; end if;
  update public.invite_codes set auto_sent_at = now() where code = i.code;
  return jsonb_build_object('code', i.code, 'email', v_email, 'name', i.full_name);
end $$;
revoke all on function public.board_join_claim(uuid) from public, anon, authenticated;
grant execute on function public.board_join_claim(uuid) to service_role;

-- After the email: sent = the request is done; not sent = it stays waiting for the board.
create or replace function public.board_join_done(p_request uuid, p_code text, p_sent boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not p_sent then update public.invite_codes set auto_sent_at = null where code = p_code; return; end if;
  update public.invite_requests set status = 'approved', invite_code = p_code, handled_at = now() where id = p_request and status = 'pending';
  insert into public.audit_log(actor_id, action, details)
  select null, 'board.link_emailed', jsonb_build_object('name', full_name) from public.invite_codes where code = p_code;
end $$;
revoke all on function public.board_join_done(uuid, text, boolean) from public, anon, authenticated;
grant execute on function public.board_join_done(uuid, text, boolean) to service_role;

-- 'ok', 'no_match', 'in_use', 'not_eligible' or 'board_email'. Internal: the sign-up check and the trigger share it.
create or replace function public.employee_join_status(p_emp text, p_full text) returns text
language plpgsql stable security definer set search_path = public as $$
declare d public.dues_list%rowtype;
begin
  select * into d from public.dues_list where employee_id = trim(coalesce(p_emp, ''));
  -- Not on the dues list, but the board marked them Keep and the union's contact list has this number for them.
  if not found then
    -- A board member with a waiting board invite: their link goes to the email on file (below).
    if public.board_join_invite(p_full) is not null then return 'board_email'; end if;
    if not exists (select 1 from public.member_roster r where r.employee_id = trim(coalesce(p_emp, ''))
                      and public.name_alike(p_full, null, public.name_key(r.full_name))
                      and public.dues_exception_for(r.full_name) = 'keep')
       or coalesce(public.dues_exception_for(p_full), '') <> 'keep' then return 'no_match'; end if;
    if exists (select 1 from public.profiles where dues_employee_id = trim(p_emp)) then return 'in_use'; end if;
    return 'ok';
  end if;
  if not public.last_name_matches(p_full, d.last_name)
     -- the first name as payroll has it, or as the union's contact list has it
     or not (public.first_name_matches(p_full, d.first_name, d.middle)
             or exists (select 1 from public.member_roster r where r.employee_id = d.employee_id and public.first_name_matches(p_full, r.full_name, null)))
  then return 'no_match'; end if;
  if exists (select 1 from public.profiles where dues_employee_id = d.employee_id) then return 'in_use'; end if;
  if coalesce(public.dues_exception_for(d.first_name || ' ' || d.last_name), '') in ('quit', 'retired')
     or coalesce(public.dues_exception_for(p_full), '') in ('quit', 'retired') then return 'not_eligible'; end if;
  return 'ok';
end $$;
revoke all on function public.employee_join_status(text, text) from public, anon, authenticated;

-- Called by the sign-up page before it creates the account. Says only ok / no_match / in_use / not_eligible / board_email.
create or replace function public.employee_join_check(p_emp text, p_full text) returns text
language plpgsql security definer set search_path = public as $$
declare v_ip text := coalesce(public.request_ip(), 'unknown'); st text;
begin
  if (select count(*) from public.employee_join_attempts where ip = v_ip and failed and at > now() - interval '1 hour') >= 30
     or (select count(*) from public.employee_join_attempts where emp = trim(p_emp) and at > now() - interval '1 hour') >= 10 then
    raise exception 'Too many tries. Please wait an hour, or ask the board for an invite code.';
  end if;
  st := public.employee_join_status(p_emp, p_full);
  insert into public.employee_join_attempts(ip, emp, failed) values (v_ip, left(trim(p_emp), 20), st <> 'ok');
  delete from public.employee_join_attempts where at < now() - interval '1 day';
  return st;
end $$;
revoke all on function public.employee_join_check(text, text) from public;
grant execute on function public.employee_join_check(text, text) to anon, authenticated;

-- Members (and admins) see the employee number on their account.
create or replace function public.my_employee_id() returns text
language sql stable security definer set search_path = public as $$
  select dues_employee_id from public.profiles where id = auth.uid()
$$;
revoke all on function public.my_employee_id() from public, anon;
grant execute on function public.my_employee_id() to authenticated;


-- =====================================================================
-- 38. EMAIL ON FILE WHEN JOINING WITH AN EMPLOYEE NUMBER
-- If the contact list has a different email for that employee number, they
-- still get in, and the difference is recorded in the audit log.
-- The email on file is only ever shown partly hidden (j•••@gmail.com); to
-- use it they type it in full. The sign-up trigger enforces this.
-- =====================================================================
create or replace function public.mask_email(e text) returns text
language sql immutable as $$
  select case when position('@' in coalesce(e, '')) > 1 then left(e, 1) || '•••@' || split_part(e, '@', 2) end
$$;

create or replace function public.employee_email_ok(p_emp text, p_email text) returns boolean
language sql stable security definer set search_path = public as $$
  select not exists (select 1 from public.member_roster where employee_id = trim(p_emp) and coalesce(trim(email), '') <> '')
      or exists (select 1 from public.member_roster where employee_id = trim(p_emp) and lower(trim(email)) = lower(trim(coalesce(p_email, ''))))
$$;
revoke all on function public.employee_email_ok(text, text) from public, anon, authenticated;

-- {status, email_on_file (hidden), email_matches}. Same limits as employee_join_check.
create or replace function public.employee_join_check2(p_emp text, p_full text, p_email text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare st text; v_file text;
begin
  st := public.employee_join_check(p_emp, p_full);
  if st <> 'ok' then return jsonb_build_object('status', st); end if;
  select email into v_file from public.member_roster where employee_id = trim(p_emp) and email is not null order by id limit 1;
  return jsonb_build_object('status', 'ok',
    'email_on_file', public.mask_email(v_file),
    'email_matches', public.employee_email_ok(p_emp, p_email));
end $$;
revoke all on function public.employee_join_check2(text, text, text) from public;
grant execute on function public.employee_join_check2(text, text, text) to anon, authenticated;

-- The same, plus whether their seniority date fits the list (matched / differs / not_on_list, never the list's date).
create or replace function public.employee_join_check3(p_emp text, p_full text, p_email text, p_date date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r jsonb := public.employee_join_check2(p_emp, p_full, p_email);
begin
  if r->>'status' = 'ok' and p_date is not null then
    r := r || jsonb_build_object('seniority', public.seniority_lookup(p_full, p_date)->>'status');
  end if;
  return r;
end $$;
revoke all on function public.employee_join_check3(text, text, text, date) from public;
grant execute on function public.employee_join_check3(text, text, text, date) to anon, authenticated;


-- =====================================================================
-- 39. VOTE REMINDERS
-- The hourly event-reminders function reminds members who haven't voted
-- yet, by app and email, 7 days and 3 days before a member vote closes and
-- on its last day. Only members in good standing; never says anything about
-- how anyone voted. Each reminder goes once (email_log).
-- =====================================================================
create or replace function public.poll_reminder_targets(p_poll uuid) returns table (id uuid, email text)
language sql stable security definer set search_path = public as $$
  select p.id, p.email from public.profiles p
   where p.active and public.dues_eligible(p.id)
     and not exists (select 1 from public.poll_voters v where v.poll_id = p_poll and v.user_id = p.id)
$$;
revoke all on function public.poll_reminder_targets(uuid) from public, anon, authenticated;


-- =====================================================================
-- 40. AUTOMATIC DUES LIST LOADING
-- The County's "KCECO & KCLEA Union Dues" emails are forwarded to the union
-- Gmail. A Google Apps Script there (set up from the Admin panel, like the
-- backup) reads the two CSV files and calls dues_import() with a private key.
-- A newer, complete list is loaded and synced (section 35); an older one is
-- ignored; one that looks wrong (a missing file, or 10% fewer people than
-- now) waits for an administrator to approve it. The script emails the
-- administrators a summary. Only a hash of the key is stored.
-- =====================================================================
create table if not exists public.dues_import_keys (
  id           int primary key default 1 check (id = 1),
  key_hash     text not null,
  created_at   timestamptz not null default now(),
  last_used_at timestamptz
);
alter table public.dues_import_keys enable row level security;
revoke all on public.dues_import_keys from anon, authenticated;

create table if not exists public.dues_imports (
  id         bigint generated always as identity primary key,
  at         timestamptz not null default now(),
  pay_period date,
  status     text not null check (status in ('loaded', 'held', 'old', 'rejected', 'approved', 'discarded')),
  summary    jsonb,
  rows       jsonb          -- kept only while a list waits for approval
);
alter table public.dues_imports enable row level security;
revoke all on public.dues_imports from anon, authenticated;

-- Replace the dues list, sync, and say what changed. Internal.
create or replace function public.dues_apply(p_period date, p_rows jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_old jsonb; v_sync jsonb; v_new jsonb;
begin
  select coalesce(jsonb_agg(jsonb_build_object('id', employee_id, 'name', first_name || ' ' || last_name, 'unit', unit)), '[]'::jsonb) into v_old from public.dues_list;
  delete from public.dues_list;
  insert into public.dues_list(employee_id, last_name, first_name, middle, unit, amount, plan, pay_period)
  select trim(employee_id), trim(last), trim(first), nullif(trim(middle), ''), unit, amount, plan, p_period
    from jsonb_to_recordset(p_rows) as x(employee_id text, last text, first text, middle text, unit text, amount numeric, plan text)
  on conflict (employee_id) do nothing;
  v_sync := public.dues_sync_internal();
  select coalesce(jsonb_agg(jsonb_build_object('id', employee_id, 'name', first_name || ' ' || last_name, 'unit', unit)), '[]'::jsonb) into v_new from public.dues_list;
  return jsonb_build_object(
    'pay_period', p_period,
    'total', (select count(*) from public.dues_list),
    'law_enforcement', (select count(*) from public.dues_list where unit = 'Law enforcement'),
    'dispatch', (select count(*) from public.dues_list where unit = 'Dispatch'),
    'new', (select coalesce(jsonb_agg(n->>'name' || ' (' || (n->>'unit') || ')' order by n->>'name'), '[]'::jsonb) from jsonb_array_elements(v_new) n
             where not exists (select 1 from jsonb_array_elements(v_old) o where o->>'id' = n->>'id') and jsonb_array_length(v_old) > 0),
    'dropped', (select coalesce(jsonb_agg(o->>'name' || ' (' || (o->>'unit') || ')' ||
                  coalesce(' – marked ' || public.dues_exception_for(o->>'name'), '') order by o->>'name'), '[]'::jsonb) from jsonb_array_elements(v_old) o
             where not exists (select 1 from jsonb_array_elements(v_new) n where n->>'id' = o->>'id')),
    'zero', (select coalesce(jsonb_agg(first_name || ' ' || last_name order by last_name), '[]'::jsonb) from public.dues_list where coalesce(amount, 0) = 0),
    'sync', v_sync);
end $$;
revoke all on function public.dues_apply(date, jsonb) from public, anon, authenticated;

-- Called by the Apps Script. p_rows: [{employee_id, last, first, middle, unit, amount, plan}]
create or replace function public.dues_import(p_key text, p_period date, p_rows jsonb, p_source text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare n int; v_cur date; v_have int; v_reason text; v_sum jsonb;
        v_notify jsonb := (select coalesce(jsonb_agg(email), '[]'::jsonb) from public.profiles where role = 'admin' and active and email is not null);
begin
  if p_key is null or length(p_key) < 40 or not exists (
       select 1 from public.dues_import_keys where id = 1 and key_hash = encode(sha256(convert_to(p_key, 'UTF8')), 'hex')) then
    perform pg_sleep(1);
    raise exception 'Dues key not recognized.';
  end if;
  update public.dues_import_keys set last_used_at = now() where id = 1;
  n := coalesce(jsonb_array_length(case when jsonb_typeof(p_rows) = 'array' then p_rows end), 0);
  -- Does it look like the County's two files?
  v_reason := case
    when p_period is null then 'no pay-period date in the file names'
    when n < 20 or n > 5000 then n || ' people is not a believable dues list'
    when exists (select 1 from jsonb_array_elements(p_rows) r where coalesce(trim(r->>'employee_id'), '') = '' or coalesce(trim(r->>'last'), '') = '') then 'rows without an employee number or name'
    when exists (select 1 from jsonb_array_elements(p_rows) r where r->>'unit' not in ('Law enforcement', 'Dispatch')) then 'an unknown unit'
    when not exists (select 1 from jsonb_array_elements(p_rows) r where r->>'unit' = 'Law enforcement') then 'the law enforcement (EKLEA) file is missing'
    when not exists (select 1 from jsonb_array_elements(p_rows) r where r->>'unit' = 'Dispatch') then 'the Dispatch (ECECO) file is missing'
  end;
  if v_reason is not null and (p_period is null or n < 20 or n > 5000) then
    insert into public.dues_imports(pay_period, status, summary) values (p_period, 'rejected', jsonb_build_object('reason', v_reason, 'source', p_source));
    return jsonb_build_object('status', 'rejected', 'reason', v_reason, 'notify', v_notify);
  end if;
  select max(pay_period), count(*) into v_cur, v_have from public.dues_list;
  if v_cur is not null and p_period <= v_cur then
    insert into public.dues_imports(pay_period, status, summary) values (p_period, 'old', jsonb_build_object('current', v_cur, 'source', p_source));
    return jsonb_build_object('status', 'old', 'current', v_cur);
  end if;
  if v_reason is null and v_have > 0 and n < v_have * 0.9 then
    v_reason := (v_have - n) || ' fewer people than the current list (' || n || ' now, ' || v_have || ' before)';
  end if;
  if v_reason is not null then
    update public.dues_imports set status = 'discarded', rows = null where status = 'held';
    insert into public.dues_imports(pay_period, status, summary, rows)
    values (p_period, 'held', jsonb_build_object('reason', v_reason, 'total', n, 'source', p_source), p_rows);
    return jsonb_build_object('status', 'held', 'reason', v_reason, 'pay_period', p_period, 'total', n, 'notify', v_notify);
  end if;
  v_sum := public.dues_apply(p_period, p_rows);
  insert into public.dues_imports(pay_period, status, summary) values (p_period, 'loaded', v_sum || jsonb_build_object('source', p_source));
  insert into public.audit_log(actor_id, action, details) values (null, 'dues.loaded', jsonb_build_object('pay_period', p_period, 'total', v_sum->'total'));
  return jsonb_build_object('status', 'loaded', 'summary', v_sum, 'notify', v_notify);
end $$;
revoke all on function public.dues_import(text, date, jsonb, text) from public;
grant execute on function public.dues_import(text, date, jsonb, text) to anon, authenticated;

-- Administrators: status, set up, approve or discard a held list.
create or replace function public.dues_import_status() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not public.is_admin() then null else jsonb_build_object(
    'on', exists (select 1 from public.dues_import_keys),
    'created_at', (select created_at from public.dues_import_keys where id = 1),
    'last_used_at', (select last_used_at from public.dues_import_keys where id = 1),
    'current_period', (select max(pay_period) from public.dues_list),
    'current_total', (select count(*) from public.dues_list),
    'last', (select jsonb_build_object('at', at, 'status', status, 'pay_period', pay_period, 'summary', summary) from public.dues_imports
              where status in ('loaded', 'approved', 'rejected') order by at desc limit 1),
    'pending', (select jsonb_build_object('id', id, 'at', at, 'pay_period', pay_period, 'reason', summary->>'reason', 'total', summary->'total') from public.dues_imports
                 where status = 'held' order by at desc limit 1)) end
$$;
revoke all on function public.dues_import_status() from public, anon;
grant execute on function public.dues_import_status() to authenticated;

create or replace function public.dues_import_new_key() returns text
language plpgsql security definer set search_path = public as $$
declare k text := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
begin
  if not public.is_admin() then raise exception 'Administrators only.'; end if;
  insert into public.dues_import_keys(id, key_hash, created_at, last_used_at) values (1, encode(sha256(convert_to(k, 'UTF8')), 'hex'), now(), null)
  on conflict (id) do update set key_hash = excluded.key_hash, created_at = now(), last_used_at = null;
  perform public.log_action('dues.import_key_created', '{}'::jsonb);
  return k;
end $$;
revoke all on function public.dues_import_new_key() from public, anon;
grant execute on function public.dues_import_new_key() to authenticated;

create or replace function public.dues_import_turn_off() returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Administrators only.'; end if;
  delete from public.dues_import_keys where id = 1;
  perform public.log_action('dues.import_turned_off', '{}'::jsonb);
end $$;
revoke all on function public.dues_import_turn_off() from public, anon;
grant execute on function public.dues_import_turn_off() to authenticated;

create or replace function public.dues_pending_resolve(p_id bigint, p_approve boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r public.dues_imports; v_sum jsonb;
begin
  if not public.is_admin() then raise exception 'Administrators only.'; end if;
  select * into r from public.dues_imports where id = p_id and status = 'held' for update;
  if r.id is null then raise exception 'That list is no longer waiting.'; end if;
  if not p_approve then
    update public.dues_imports set status = 'discarded', rows = null where id = p_id;
    perform public.log_action('dues.discarded', jsonb_build_object('pay_period', r.pay_period));
    return jsonb_build_object('status', 'discarded');
  end if;
  v_sum := public.dues_apply(r.pay_period, r.rows);
  update public.dues_imports set status = 'approved', rows = null, summary = r.summary || v_sum where id = p_id;
  perform public.log_action('dues.approved', jsonb_build_object('pay_period', r.pay_period, 'total', v_sum->'total'));
  return jsonb_build_object('status', 'approved', 'summary', v_sum);
end $$;
revoke all on function public.dues_pending_resolve(bigint, boolean) from public, anon;
grant execute on function public.dues_pending_resolve(bigint, boolean) to authenticated;


-- =====================================================================
-- 41. NOMINATING MEMBERS WHO HAVEN'T JOINED THE APP
-- Anyone in good standing can be nominated: everyone on the County dues
-- list (and anyone the board marked Keep), joined or not. Someone not in the
-- app is nominated by their contact-list (roster) entry and emailed with
-- Accept / Decline, which takes them to join. When they join, their
-- nominations move to their new account and they answer in the app.
-- =====================================================================

-- The contact-list entry for an app account (by employee number, then email, then name).
create or replace function public.roster_for_profile(p_user uuid) returns bigint
language sql stable security definer set search_path = public as $$
  select r.id from public.member_roster r, public.profiles p
   where p.id = p_user and (
         (p.dues_employee_id is not null and r.employee_id = p.dues_employee_id)
      or (r.email is not null and lower(r.email) = lower(p.email))
      or public.norm_name(r.full_name) = public.norm_name(p.full_name))
   order by (p.dues_employee_id is not null and r.employee_id = p.dues_employee_id) desc, (lower(r.email) = lower(p.email)) desc nulls last
   limit 1
$$;
revoke all on function public.roster_for_profile(uuid) from public, anon, authenticated;

-- Contact-list entries in good standing who haven't joined: on the dues list, or marked Keep; never Quit/Retired.
create or replace function public.roster_candidates() returns table (roster_id bigint, name text)
language sql stable security definer set search_path = public as $$
  select r.id, r.full_name from public.member_roster r
   where (exists (select 1 from public.dues_list d where d.employee_id = r.employee_id) or public.dues_exception_for(r.full_name) = 'keep')
     and coalesce(public.dues_exception_for(r.full_name), '') not in ('quit', 'retired')
     and not exists (select 1 from public.profiles p where p.active and (
           (p.dues_employee_id is not null and p.dues_employee_id = r.employee_id) or (r.email is not null and lower(p.email) = lower(r.email))))
$$;
revoke all on function public.roster_candidates() from public, anon, authenticated;

-- Everyone a member can nominate, names only: app members in good standing ("u:…") and others ("r:…").
create or replace function public.election_candidates(p_id uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not public.is_member() then '[]'::jsonb else coalesce((select jsonb_agg(jsonb_build_object('key', key, 'name', name, 'joined', joined,
           'declined', declined,
           -- nicknames of the first name, both ways, so "Mike St" finds Michael Stahl
           'alts', (select coalesce(jsonb_agg(distinct v), '[]'::jsonb) from (
                      select nick v from public.name_nicknames where formal = public.norm_name(split_part(name, ' ', 1))
                      union select formal from public.name_nicknames where nick = public.norm_name(split_part(name, ' ', 1))) a)) order by name) from (
      select 'u:' || p.id as key, p.full_name as name, true as joined,
             exists (select 1 from public.election_nominees n where n.election_id = p_id and n.user_id = p.id and n.status = 'declined') as declined
        from public.profiles p where p.active and public.dues_eligible(p.id)
      union all
      select 'r:' || c.roster_id, c.name, false, false from public.roster_candidates() c) z), '[]'::jsonb) end
$$;
revoke all on function public.election_candidates(uuid) from public, anon;
grant execute on function public.election_candidates(uuid) to authenticated;

-- Nominate by key. App members go through election_nominate(); others by their roster entry.
create or replace function public.election_nominate_key(p_id uuid, p_key text) returns void
language plpgsql security definer set search_path = public as $$
declare e public.elections; v_r bigint;
begin
  if p_key like 'u:%' then perform public.election_nominate(p_id, substr(p_key, 3)::uuid); return; end if;
  if p_key not like 'r:%' then raise exception 'Pick a member.'; end if;
  if not public.is_member() then raise exception 'Only active members can nominate.'; end if;
  if not public.dues_eligible(auth.uid()) then raise exception 'Only members on the current dues list can nominate. If that''s a mistake, contact an administrator.'; end if;
  select * into e from public.elections where id = p_id;
  if e.id is null then raise exception 'Election not found.'; end if;
  if public.election_state(e) <> 'nominating' then raise exception 'Nominations are closed.'; end if;
  v_r := substr(p_key, 3)::bigint;
  if not exists (select 1 from public.roster_candidates() c where c.roster_id = v_r) then
    raise exception 'That person isn''t a member in good standing on the current dues list.';
  end if;
  insert into public.election_nominations(election_id, nominator_id, nominee_id, nominee_roster_id) values (p_id, auth.uid(), null, v_r)
  on conflict (election_id, nominator_id) do update set nominee_id = null, nominee_roster_id = excluded.nominee_roster_id;
end $$;
revoke all on function public.election_nominate_key(uuid, text) from public, anon;
grant execute on function public.election_nominate_key(uuid, text) to authenticated;

-- Board view: people nominated who haven't joined yet.
create or replace function public.election_invited(p_id uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not public.is_board() then '[]'::jsonb else coalesce((select jsonb_agg(jsonb_build_object('roster_id', r.id, 'name', r.full_name,
           'count', z.n, 'has_email', r.email is not null) order by r.full_name)
      from (select nominee_roster_id, count(*) n from public.election_nominations where election_id = p_id and nominee_roster_id is not null group by 1) z
      join public.member_roster r on r.id = z.nominee_roster_id), '[]'::jsonb) end
$$;
revoke all on function public.election_invited(uuid) from public, anon;
grant execute on function public.election_invited(uuid) to authenticated;

-- When someone joins: their nominations move to the new account, and they can answer in the app.
create or replace function public.election_link_new_member(p_user uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v_r bigint := public.roster_for_profile(p_user);
begin
  if v_r is null then return; end if;
  insert into public.election_nominees(election_id, user_id)
  select distinct n.election_id, p_user from public.election_nominations n join public.elections e on e.id = n.election_id
   where n.nominee_roster_id = v_r and public.election_state(e) in ('nominating', 'confirming')
  on conflict do nothing;
  update public.election_nominations set nominee_id = p_user, nominee_roster_id = null where nominee_roster_id = v_r;
end $$;
revoke all on function public.election_link_new_member(uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 42. JOB TITLE: Road Patrol, Dispatch or Sergeant
--     Members pick their own (Profile, or when they sign up). Administrators
--     set anyone's, including people on the roster who haven't joined yet;
--     it carries over when they join. Blank jobs are filled in from the dues list:
--     the Dispatch plan (ECECO, $27.00) is Dispatch; the law enforcement plan
--     (EKLEA, $29.50) is Sergeant if they're on the Sergeant seniority list, else
--     Road Patrol. The plan is used, not the amount, so a dues change can't break it.
-- ---------------------------------------------------------------------
alter table public.member_roster add column if not exists job text;
alter table public.member_roster drop constraint if exists member_roster_job_check;
alter table public.member_roster add constraint member_roster_job_check check (job in ('Road Patrol', 'Dispatch', 'Sergeant'));

create or replace function public.admin_set_job(p_id uuid, p_job text) returns void
language plpgsql security definer set search_path = public as $$
declare v_old text; v_full text; v_new text := nullif(trim(coalesce(p_job, '')), '');
begin
  if not public.is_admin() then raise exception 'Only an administrator can change this.'; end if;
  if v_new is not null and v_new not in ('Road Patrol', 'Dispatch', 'Sergeant') then raise exception 'Pick Road Patrol, Dispatch or Sergeant.'; end if;
  select job, full_name into v_old, v_full from public.profiles where id = p_id;
  if not found then raise exception 'Member not found.'; end if;
  if v_old is not distinct from v_new then return; end if;
  update public.profiles set job = v_new where id = p_id;
  perform public.log_action('member.job', jsonb_build_object('member', v_full, 'job', coalesce(v_old, 'none') || ' → ' || coalesce(v_new, 'none')));
end $$;
revoke all on function public.admin_set_job(uuid, text) from public, anon;
grant execute on function public.admin_set_job(uuid, text) to authenticated;

create or replace function public.roster_set_job(p_id bigint, p_job text) returns void
language plpgsql security definer set search_path = public as $$
declare v_old text; v_full text; v_new text := nullif(trim(coalesce(p_job, '')), '');
begin
  if not public.is_admin() then raise exception 'Administrators only.'; end if;
  if v_new is not null and v_new not in ('Road Patrol', 'Dispatch', 'Sergeant') then raise exception 'Pick Road Patrol, Dispatch or Sergeant.'; end if;
  select job, full_name into v_old, v_full from public.member_roster where id = p_id for update;
  if not found then raise exception 'Not on the roster.'; end if;
  if v_old is not distinct from v_new then return; end if;
  update public.member_roster set job = v_new where id = p_id;
  perform public.log_action('roster.job', jsonb_build_object('name', v_full, 'job', coalesce(v_old, 'none') || ' → ' || coalesce(v_new, 'none')));
end $$;
revoke all on function public.roster_set_job(bigint, text) from public, anon;
grant execute on function public.roster_set_job(bigint, text) to authenticated;

-- Fills in blank jobs only. A job someone picked, or an administrator set, is never changed.
create or replace function public.dues_fill_jobs() returns void
language plpgsql security definer set search_path = public as $$
declare v_sgt text[];
begin
  if not exists (select 1 from public.member_roster where job is null and employee_id is not null)
     and not exists (select 1 from public.profiles where job is null and dues_employee_id is not null) then return; end if;
  select coalesce(array_agg(x.emp) filter (where x.emp is not null), '{}') into v_sgt
    from (select public.dues_match(first_name || ' ' || array_to_string(last_names, ' ')) emp from public.seniority_list where list_name = 'Sergeant') x;
  update public.member_roster r set job = case when d.unit = 'Dispatch' then 'Dispatch' when d.employee_id = any(v_sgt) then 'Sergeant' else 'Road Patrol' end
    from public.dues_list d where d.employee_id = r.employee_id and r.job is null;
  -- Accounts: their roster row's job first, since an administrator may have set it.
  update public.profiles p set job = coalesce((select r.job from public.member_roster r where r.employee_id = d.employee_id and r.job is not null order by r.id limit 1),
         case when d.unit = 'Dispatch' then 'Dispatch' when d.employee_id = any(v_sgt) then 'Sergeant' else 'Road Patrol' end)
    from public.dues_list d where d.employee_id = p.dues_employee_id and p.job is null;
end $$;
revoke all on function public.dues_fill_jobs() from public, anon, authenticated;

-- On sign-up: the job they picked, else the one on their roster row (filled in from the dues list).
-- Runs after handle_new_user (triggers fire in name order).
create or replace function public.set_job_on_signup() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_job text := nullif(trim(coalesce(new.raw_user_meta_data->>'job', '')), '');
begin
  if v_job is not null and v_job not in ('Road Patrol', 'Dispatch', 'Sergeant') then v_job := null; end if;
  update public.profiles p set job = coalesce(v_job,
      (select r.job from public.member_roster r
        where r.job is not null and ((p.dues_employee_id is not null and r.employee_id = p.dues_employee_id) or (r.email is not null and lower(r.email) = lower(p.email)))
        order by r.id limit 1))
   where p.id = new.id and p.job is null;
  if exists (select 1 from public.profiles where id = new.id and job is null and dues_employee_id is not null) then perform public.dues_fill_jobs(); end if;
  return new;
exception when others then return new;   -- never block a sign-up over a job title
end $$;
revoke all on function public.set_job_on_signup() from public, anon, authenticated;
drop trigger if exists zz_set_job_on_signup on auth.users;
create trigger zz_set_job_on_signup after insert on auth.users
  for each row execute function public.set_job_on_signup();

do $$ begin perform public.dues_fill_jobs(); end $$;

-- ---------------------------------------------------------------------
-- 43. MEMBERSHIP STATUS: Keep, Quit, Retired or Unknown, set on a person's page
--     One status per person, joined or not, on top of the dues list.
--     Administrators only. Every change is in the audit log.
-- ---------------------------------------------------------------------
-- Dues status of every app account.
create or replace function public.dues_account_status() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not public.is_admin() then null else jsonb_build_object(
    'pay_period', (select max(pay_period) from public.dues_list),
    'loaded', exists (select 1 from public.dues_list),
    'accounts', (select coalesce(jsonb_object_agg(p.id, jsonb_build_object(
        'status', case when x.decision in ('quit', 'retired') then x.decision
                       when d.employee_id is not null then (case when coalesce(d.amount, 0) > 0 then 'paying' else 'zero' end)
                       when p.role in ('board', 'admin') then 'board' when x.decision = 'keep' then 'keep' else 'not_found' end,
        'unit', d.unit)), '{}'::jsonb)
      from public.profiles p left join public.dues_list d on d.employee_id = p.dues_employee_id
      cross join lateral (select public.dues_exception_for(p.full_name, p.preferred_name) decision) x)) end
$$;
revoke all on function public.dues_account_status() from public, anon;
grant execute on function public.dues_account_status() to authenticated;

-- Every name one person goes by: app account, contact list and dues list. Give the account or the contact-list entry.
create or replace function public.member_status_names(p_user uuid, p_roster bigint) returns table (full_name text, pref text)
language sql stable security definer set search_path = public as $$
  with r as (select * from public.member_roster where id = coalesce(p_roster, public.roster_for_profile(p_user))),
  n as (
    select p.full_name, p.preferred_name pref from public.profiles p where p.id = p_user
    union select r.full_name, null from r
    union select d.first_name || ' ' || d.last_name, null from public.dues_list d
     where d.employee_id = coalesce((select p.dues_employee_id from public.profiles p where p.id = p_user), (select r.employee_id from r)))
  select n.full_name, n.pref from n where coalesce(trim(n.full_name), '') <> ''
$$;
revoke all on function public.member_status_names(uuid, bigint) from public, anon, authenticated;

-- The status, who set it and when, and anyone else it would also apply to (decisions go by name).
create or replace function public.member_status(p_user uuid, p_roster bigint) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare x public.dues_exceptions; v_r bigint := coalesce(p_roster, public.roster_for_profile(p_user)); v_same jsonb;
begin
  if not public.is_admin() then raise exception 'Administrators only.'; end if;
  select e.* into x from public.dues_exceptions e
   where exists (select 1 from public.member_status_names(p_user, p_roster) n where public.name_alike(n.full_name, n.pref, e.name_key))
   order by exists (select 1 from public.member_status_names(p_user, p_roster) n where public.name_key(n.full_name) = e.name_key) desc, e.decided_at desc limit 1;
  select coalesce(jsonb_agg(distinct o.full_name), '[]'::jsonb) into v_same from (
      select r.full_name, null::text pref from public.member_roster r
       where r.id is distinct from v_r and (p_user is null or public.roster_for_profile(p_user) is distinct from r.id)
      union all
      select p.full_name, p.preferred_name from public.profiles p
       where p.id is distinct from p_user and (v_r is null or public.roster_for_profile(p.id) is distinct from v_r)) o
   where exists (select 1 from public.member_status_names(p_user, p_roster) n where public.name_alike(o.full_name, o.pref, public.name_key(n.full_name)));
  return jsonb_build_object('status', x.status, 'note', x.note, 'at', x.decided_at,
    'by', (select p.full_name from public.profiles p where p.id = x.decided_by), 'same_name', v_same);
end $$;
revoke all on function public.member_status(uuid, bigint) from public, anon;
grant execute on function public.member_status(uuid, bigint) to authenticated;

-- Set it. Blank = no decision: the dues list decides.
create or replace function public.member_set_status(p_user uuid, p_roster bigint, p_status text, p_note text default null) returns void
language plpgsql security definer set search_path = public as $$
declare v_new text := nullif(trim(coalesce(p_status, '')), ''); v_note text := nullif(left(trim(coalesce(p_note, '')), 300), ''); v_old text; v_name text;
begin
  if not public.is_admin() then raise exception 'Administrators only.'; end if;
  if v_new is not null and v_new not in ('keep', 'quit', 'retired', 'unknown') then raise exception 'Pick a status from the list.'; end if;
  if (p_user is null) = (p_roster is null) then raise exception 'Pick one person.'; end if;
  v_name := case when p_user is not null then (select full_name from public.profiles where id = p_user)
                 else (select full_name from public.member_roster where id = p_roster) end;
  if coalesce(trim(v_name), '') = '' then raise exception 'Member not found.'; end if;
  v_old := public.member_status(p_user, p_roster)->>'status';
  delete from public.dues_exceptions e
   where exists (select 1 from public.member_status_names(p_user, p_roster) n where public.name_alike(n.full_name, n.pref, e.name_key));
  if v_new is not null then
    insert into public.dues_exceptions(name_key, full_name, status, note, decided_by)
    select distinct on (public.name_key(n.full_name)) public.name_key(n.full_name), n.full_name, v_new, v_note, auth.uid()
      from public.member_status_names(p_user, p_roster) n;
  end if;
  perform public.log_action('member.status', jsonb_strip_nulls(jsonb_build_object('member', v_name,
    'status', coalesce(v_old, 'dues list') || ' → ' || coalesce(v_new, 'dues list'), 'note', v_note)));
end $$;
revoke all on function public.member_set_status(uuid, bigint, text, text) from public, anon;
grant execute on function public.member_set_status(uuid, bigint, text, text) to authenticated;

-- ---------------------------------------------------------------------
-- 44. EDIT DETAILS: fix a member's details from their page
--     Board members: a regular member's name, phone, badge and seniority date.
--     Administrators: anyone's, plus email, date of birth and employee number.
--     Every change is in the audit log. A date of birth is never written there.
-- ---------------------------------------------------------------------
-- Changes only the fields given in p_changes: full_name, phone, badge_number, seniority_date, birth_date, employee_id.
-- All or nothing. Returns {changed, seniority, status}: status = a Keep/Quit/Retired decision the new name now picks up.
create or replace function public.member_edit_details(p_id uuid, p_changes jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  c jsonb := coalesce(p_changes, '{}'::jsonb); old public.profiles%rowtype; v text; d date; v_log jsonb := '{}'::jsonb; v_adm boolean := public.is_admin();
  v_st jsonb; v_was text; v_now text; v_sen text; v_status text; v_old_dob date;
begin
  if not public.is_board() then raise exception 'Only board members can edit a member''s details.'; end if;
  select * into old from public.profiles where id = p_id for update;
  if not found then raise exception 'Member not found.'; end if;
  if not v_adm and old.role <> 'member' then raise exception 'Only an administrator can change board members and administrators.'; end if;
  if not v_adm and (c ? 'birth_date' or c ? 'employee_id') then raise exception 'Only an administrator can change that.'; end if;

  if c ? 'phone' then
    v := nullif(trim(coalesce(c->>'phone', '')), '');
    if v is distinct from old.phone then
      if length(regexp_replace(coalesce(v, ''), '\D', '', 'g')) not between 10 and 15 or length(v) > 30 then raise exception 'Enter their mobile number, with the area code.'; end if;
      update public.profiles set phone = v where id = p_id;
      v_log := v_log || jsonb_build_object('phone', coalesce(old.phone, 'none') || ' → ' || v);
    end if;
  end if;

  if c ? 'badge_number' then
    v := nullif(trim(coalesce(c->>'badge_number', '')), '');
    if v is distinct from old.badge_number then
      if length(v) > 20 then raise exception 'That badge number is too long.'; end if;
      update public.profiles set badge_number = v where id = p_id;
      v_log := v_log || jsonb_build_object('badge', coalesce(old.badge_number, 'none') || ' → ' || coalesce(v, 'none'));
    end if;
  end if;

  if c ? 'employee_id' then
    v := nullif(trim(coalesce(c->>'employee_id', '')), '');
    if v is distinct from old.dues_employee_id then
      if v is not null and not exists (select 1 from public.dues_list where employee_id = v) then raise exception 'That employee number isn''t on the current dues list.'; end if;
      if v is not null and exists (select 1 from public.profiles where dues_employee_id = v and id <> p_id) then raise exception 'Another account already has that employee number.'; end if;
      update public.profiles set dues_employee_id = v where id = p_id;
      v_log := v_log || jsonb_build_object('employee_number', coalesce(old.dues_employee_id, 'none') || ' → ' || coalesce(v, 'none'));
    end if;
  end if;

  if c ? 'full_name' then
    v := regexp_replace(trim(coalesce(c->>'full_name', '')), '\s+', ' ', 'g');
    if v is distinct from old.full_name then
      if v !~ '\S\s+\S' or length(v) > 120 then raise exception 'Enter their first and last name.'; end if;
      -- Keep, Quit and Retired go by name, so a new name must not drop one or pick one up unnoticed.
      v_was := public.dues_exception_for(old.full_name, old.preferred_name); v_now := public.dues_exception_for(v, old.preferred_name);
      if not v_adm and (v_was is not null or v_now is not null) then raise exception 'An administrator needs to change this person''s legal name.'; end if;
      if v_adm then v_st := public.member_status(p_id, null); end if;
      update public.profiles set full_name = v where id = p_id;
      v_log := v_log || jsonb_build_object('name', old.full_name || ' → ' || v);
      if v_was is not null and v_now is distinct from v_was then perform public.member_set_status(p_id, null, v_was, v_st->>'note');
      elsif v_was is null and v_now is not null then v_status := v_now; end if;
    end if;
  end if;

  -- After the name, because the date is compared with the seniority list by name.
  if c ? 'seniority_date' then
    d := nullif(trim(coalesce(c->>'seniority_date', '')), '')::date;
    if d is distinct from old.seniority_date then
      if d is null or d < date '1960-01-01' or d > (now() at time zone 'America/Detroit')::date then raise exception 'Please enter a valid seniority date.'; end if;
      v_log := v_log || jsonb_build_object('seniority_date', coalesce(old.seniority_date::text, 'none') || ' → ' || d);
    end if;
  else d := old.seniority_date; end if;
  if d is not null and (v_log ? 'seniority_date' or v_log ? 'name') then v_sen := public.store_seniority(p_id, d); end if;

  if c ? 'birth_date' then
    d := nullif(trim(coalesce(c->>'birth_date', '')), '')::date;
    select birth_date into v_old_dob from public.member_private where user_id = p_id;
    if d is distinct from v_old_dob then
      if d is null then raise exception 'Please enter a valid date of birth.'; end if;
      insert into public.member_private(user_id, birth_date) values (p_id, d) on conflict (user_id) do update set birth_date = excluded.birth_date;
      v_log := v_log || jsonb_build_object('date_of_birth', 'changed');
    end if;
  end if;

  if v_log <> '{}'::jsonb then perform public.log_action('member.details', jsonb_build_object('member', old.full_name) || v_log); end if;
  return jsonb_build_object('changed', v_log <> '{}'::jsonb, 'seniority', v_sen, 'status', v_status);
end $$;
revoke all on function public.member_edit_details(uuid, jsonb) from public, anon;
grant execute on function public.member_edit_details(uuid, jsonb) to authenticated;

-- Whose number is this? Shown to an administrator before they save an employee number.
create or replace function public.dues_person(p_emp text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare x public.dues_list%rowtype;
begin
  if not public.is_admin() then raise exception 'Administrators only.'; end if;
  select * into x from public.dues_list where employee_id = trim(coalesce(p_emp, ''));
  if not found then return null; end if;
  return jsonb_build_object('name', trim(coalesce(x.first_name, '') || ' ' || coalesce(x.last_name, '')), 'unit', x.unit,
    'account', (select jsonb_build_object('id', p.id, 'name', p.full_name) from public.profiles p where p.dues_employee_id = x.employee_id));
end $$;
revoke all on function public.dues_person(text) from public, anon;
grant execute on function public.dues_person(text) to authenticated;

-- The email is also the sign-in, so the notify function changes it: check here, change the sign-in, then finish here.
create or replace function public.member_email_check(p_id uuid, p_email text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare p public.profiles%rowtype; v_email text := lower(trim(coalesce(p_email, '')));
begin
  if not public.is_admin() then raise exception 'Only an administrator can change an email.'; end if;
  select * into p from public.profiles where id = p_id;
  if not found then raise exception 'Member not found.'; end if;
  -- Changing the email is a way into the account, and this account sees the Security monitor and the backups.
  if p_id is distinct from auth.uid() and exists (select 1 from public.security_officers where user_id = p_id) then
    raise exception 'Only the security officer can change their own email.';
  end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or length(v_email) > 254 then raise exception 'Enter a valid email address.'; end if;
  if v_email = lower(coalesce(p.email, '')) then raise exception 'That''s already their email.'; end if;
  if exists (select 1 from public.profiles where lower(email) = v_email and id <> p_id) or exists (select 1 from auth.users where lower(email) = v_email and id <> p_id) then
    raise exception 'Someone already has an account with that email.';
  end if;
  if exists (select 1 from public.member_roster r where lower(r.email) = v_email and r.id is distinct from public.roster_for_profile(p_id)) then
    raise exception 'Someone else on the union''s list has that email.';
  end if;
  return jsonb_build_object('name', p.full_name, 'old', p.email);
end $$;
revoke all on function public.member_email_check(uuid, text) from public, anon;
grant execute on function public.member_email_check(uuid, text) to authenticated;

-- Runs only once the sign-in already has the new email, so the two can't drift apart.
create or replace function public.member_email_finish(p_id uuid, p_email text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r jsonb := public.member_email_check(p_id, p_email); v_email text := lower(trim(p_email)); v_roster bigint := public.roster_for_profile(p_id);
begin
  if not exists (select 1 from auth.users where id = p_id and lower(email) = v_email) then raise exception 'The sign-in email hasn''t changed yet.'; end if;
  update public.profiles set email = v_email where id = p_id;
  update public.member_roster set email = v_email where id = v_roster and lower(email) = lower(r->>'old');
  perform public.log_action('member.email', jsonb_build_object('member', r->>'name', 'email', coalesce(r->>'old', 'none') || ' → ' || v_email));
  return r;
end $$;
revoke all on function public.member_email_finish(uuid, text) from public, anon;
grant execute on function public.member_email_finish(uuid, text) to authenticated;

-- ---------------------------------------------------------------------
-- 45. BOARD FORMS: blank forms the board downloads and prints
--     Board members see and download them. Administrators add, replace and remove them.
--     The files sit in their own private storage, so members can't open them, even with a link.
-- ---------------------------------------------------------------------
create table if not exists public.board_forms (
  id          uuid primary key default gen_random_uuid(),
  title       text not null check (length(trim(title)) between 1 and 120),
  note        text check (length(note) <= 300),
  pdf_path    text,     -- the version to fill in or print
  edit_path   text,     -- the Word or Excel version
  created_by  uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  check (pdf_path is not null or edit_path is not null)
);
alter table public.board_forms enable row level security;
revoke all on public.board_forms from anon;
grant select, insert, update, delete on public.board_forms to authenticated;
drop policy if exists "board forms read"  on public.board_forms;
drop policy if exists "board forms write" on public.board_forms;
create policy "board forms read"  on public.board_forms for select using (public.is_board());
create policy "board forms write" on public.board_forms for all using (public.is_admin()) with check (public.is_admin());

insert into storage.buckets (id, name, public, file_size_limit) values ('board-forms', 'board-forms', false, 26214400)
on conflict (id) do update set public = false, file_size_limit = 26214400;
drop policy if exists "board forms files read"   on storage.objects;
drop policy if exists "board forms files add"    on storage.objects;
drop policy if exists "board forms files remove" on storage.objects;
create policy "board forms files read"   on storage.objects for select using (bucket_id = 'board-forms' and public.is_board());
create policy "board forms files add"    on storage.objects for insert with check (bucket_id = 'board-forms' and public.is_admin());
create policy "board forms files remove" on storage.objects for delete using (bucket_id = 'board-forms' and public.is_admin());

create or replace function public.audit_board_form() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' then
    if (new.title, new.note, new.pdf_path, new.edit_path) is not distinct from (old.title, old.note, old.pdf_path, old.edit_path) then return new; end if;
    new.updated_at := now();
  end if;
  perform public.log_action(case tg_op when 'INSERT' then 'board_form.added' when 'UPDATE' then 'board_form.updated' else 'board_form.removed' end,
    jsonb_build_object('title', case when tg_op = 'DELETE' then old.title else new.title end));
  return case when tg_op = 'DELETE' then old else new end;
end $$;
revoke all on function public.audit_board_form() from public, anon, authenticated;
drop trigger if exists audit_board_forms on public.board_forms;
create trigger audit_board_forms before insert or update or delete on public.board_forms
  for each row execute function public.audit_board_form();

-- ---------------------------------------------------------------------
-- 46. REP REPORTS: the Union Representative Report, written inside an IA case
--     Whoever can see the case can read its reports and write their own. Only the writer and
--     administrators change one. A finished report is locked until it is reopened.
--     Starting, finishing, reopening and deleting are in the case history.
-- ---------------------------------------------------------------------
create table if not exists public.ia_reports (
  id          uuid primary key default gen_random_uuid(),
  case_id     uuid not null references public.ia_cases(id) on delete cascade,
  author_id   uuid references public.profiles(id) on delete set null default auth.uid(),
  status      text not null default 'draft' check (status in ('draft','finished')),
  data        jsonb not null default '{}'::jsonb check (jsonb_typeof(data) = 'object' and length(data::text) <= 90000),
  rev         int not null default 1,   -- goes up with every save, so two phones can't overwrite each other
  finished_at timestamptz,
  finished_by uuid references public.profiles(id) on delete set null,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index if not exists ia_reports_case on public.ia_reports(case_id, created_at);
alter table public.ia_reports enable row level security;
revoke all on public.ia_reports from anon;
grant select, insert, update, delete on public.ia_reports to authenticated;

create or replace function public.ia_report_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    new.author_id := auth.uid(); new.status := 'draft'; new.rev := 1; new.finished_at := null; new.finished_by := null;
    new.created_at := now(); new.updated_at := now();
    return new;
  end if;
  -- An account was deleted: only the name link is cleared.
  if (new.data, new.status, new.case_id, new.rev) is not distinct from (old.data, old.status, old.case_id, old.rev)
     and ((new.author_id is null and old.author_id is not null) or (new.finished_by is null and old.finished_by is not null)) then
    new.finished_at := old.finished_at; new.created_at := old.created_at; new.updated_at := old.updated_at;
    return new;
  end if;
  new.id := old.id; new.case_id := old.case_id; new.author_id := old.author_id; new.created_at := old.created_at;
  new.finished_at := old.finished_at; new.finished_by := old.finished_by;
  if old.status = 'finished' then
    if new.status = 'finished' then raise exception 'This report is finished. Reopen it to make changes.'; end if;
    new.data := old.data; new.finished_at := null; new.finished_by := null;
  elsif new.status = 'finished' then
    new.finished_at := now(); new.finished_by := auth.uid();
  end if;
  new.rev := old.rev + 1; new.updated_at := now();
  return new;
end $$;
create or replace function public.ia_report_logged() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_case uuid := case when tg_op = 'DELETE' then old.case_id else new.case_id end; v_action text;
begin
  v_action := case when tg_op = 'INSERT' then 'report_started' when tg_op = 'DELETE' then 'report_deleted'
    when old.status = 'draft' and new.status = 'finished' then 'report_finished'
    when old.status = 'finished' and new.status = 'draft' then 'report_reopened' end;
  -- Nothing to add when the whole case is being deleted.
  if v_action is not null and exists (select 1 from public.ia_cases where id = v_case) then
    insert into public.ia_history(case_id, actor_id, action, changes) values (v_case, auth.uid(), v_action,
      jsonb_build_object('writer', (select full_name from public.profiles where id = case when tg_op = 'DELETE' then old.author_id else new.author_id end)));
  end if;
  return null;
end $$;
revoke all on function public.ia_report_guard() from public, anon, authenticated;
revoke all on function public.ia_report_logged() from public, anon, authenticated;
drop trigger if exists ia_report_guard on public.ia_reports;
create trigger ia_report_guard before insert or update on public.ia_reports for each row execute function public.ia_report_guard();
drop trigger if exists ia_report_logged on public.ia_reports;
create trigger ia_report_logged after insert or update or delete on public.ia_reports for each row execute function public.ia_report_logged();

drop policy if exists "ia reports read"   on public.ia_reports;
drop policy if exists "ia reports add"    on public.ia_reports;
drop policy if exists "ia reports edit"   on public.ia_reports;
drop policy if exists "ia reports remove" on public.ia_reports;
create policy "ia reports read"   on public.ia_reports for select using (public.can_see_case(case_id));
create policy "ia reports add"    on public.ia_reports for insert with check (public.can_see_case(case_id) and author_id = auth.uid());
create policy "ia reports edit"   on public.ia_reports for update using (public.can_see_case(case_id) and (author_id = auth.uid() or public.is_admin()))
                                                         with check (public.can_see_case(case_id) and (author_id = auth.uid() or public.is_admin()));
-- The writer can delete an unfinished report. Only an administrator can delete a finished one.
create policy "ia reports remove" on public.ia_reports for delete using (public.can_see_case(case_id) and (public.is_admin() or (author_id = auth.uid() and status = 'draft')));

-- ---------------------------------------------------------------------
-- 47. BOARD GUIDES: who sees which IA cases, and the Discipline buttons
-- ---------------------------------------------------------------------
update public.guides set body = replace(body, '1. **Discipline → + New IA case**. Enter',
  '1. You see the cases where you are the Union Rep, were asked to cover, or added the case yourself. The executive board and administrators see every case. **Discipline** has buttons to start a rep report, open your cases or find one.
1. **Discipline → + New IA case**. Enter')
 where slug like 'board%' and position('**Discipline** has buttons' in body) = 0;
update public.guides set body = replace(body, 'Check **Executive board only** on a case the rest of the board shouldn''t see. A trustee still sees it only if they are its Union Rep, created it, or were asked to cover the interview.',
  'Trustees see only the cases where they are the Union Rep, created it, or were asked to cover. Check **Executive board only** to also hide a case from administrators who aren''t on the executive board.')
 where position('on a case the rest of the board shouldn''t see. A trustee' in body) > 0;

-- ---------------------------------------------------------------------
-- 48. DELETE PRIVATE MESSAGES (board members)
--   A board member can delete one message, or a whole conversation, that they
--   can already see. It is gone for everyone. The audit log keeps who deleted
--   it, when, and whose conversation it was, never the subject or the words.
--   Deleting the only message in a conversation removes the conversation.
-- ---------------------------------------------------------------------
create or replace function public.delete_board_thread(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare t public.threads%rowtype; n int;
begin
  if not public.is_board() then raise exception 'Board members only.'; end if;
  select * into t from public.threads where id = p_id for update;
  if not found or not (t.member_id = auth.uid() or public.board_can_see_thread(t.to_user, t.to_exec)) then raise exception 'Conversation not found.'; end if;
  select count(*) into n from public.thread_messages where thread_id = p_id;
  delete from public.threads where id = p_id;
  perform public.log_action('message.conversation_deleted', jsonb_build_object(
    'kind', 'message to the board', 'member', (select full_name from public.profiles where id = t.member_id), 'messages', n));
end $$;
revoke all on function public.delete_board_thread(uuid) from public, anon;
grant execute on function public.delete_board_thread(uuid) to authenticated;

-- Returns true when that was the only message, so the conversation is gone too.
create or replace function public.delete_board_message(p_id uuid) returns boolean
language plpgsql security definer set search_path = public as $$
declare t public.threads%rowtype; m public.thread_messages%rowtype; l public.thread_messages%rowtype;
begin
  if not public.is_board() then raise exception 'Board members only.'; end if;
  select * into m from public.thread_messages where id = p_id;
  if not found then raise exception 'Message not found.'; end if;
  select * into t from public.threads where id = m.thread_id for update;
  if not found or not (t.member_id = auth.uid() or public.board_can_see_thread(t.to_user, t.to_exec)) then raise exception 'Message not found.'; end if;
  select * into l from public.thread_messages where thread_id = t.id order by created_at desc, id desc limit 1;
  delete from public.thread_messages where id = p_id;
  perform public.log_action('message.deleted', jsonb_build_object(
    'kind', 'message to the board', 'member', (select full_name from public.profiles where id = t.member_id),
    'written_by', (select full_name from public.profiles where id = m.sender_id), 'sent', m.created_at));
  if not exists (select 1 from public.thread_messages where thread_id = t.id) then
    delete from public.threads where id = t.id; return true;
  end if;
  -- The newest message went: "needs reply" and the date follow the one before it.
  if l.id = p_id then
    select * into l from public.thread_messages where thread_id = t.id order by created_at desc, id desc limit 1;
    update public.threads set last_activity_at = l.created_at,
           awaiting_board = case when l.sender_id is not distinct from m.sender_id then awaiting_board else l.sender_id is not distinct from member_id end
     where id = t.id;
  end if;
  return false;
end $$;
revoke all on function public.delete_board_message(uuid) from public, anon;
grant execute on function public.delete_board_message(uuid) to authenticated;

create or replace function public.dm_delete_thread(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v_people text; n int;
begin
  if not public.is_board() then raise exception 'Board members only.'; end if;
  if not public.dm_in(p_id) then raise exception 'Conversation not found.'; end if;
  perform 1 from public.dm_threads where id = p_id for update;
  select string_agg(p.full_name, ', ' order by p.full_name) into v_people
    from public.dm_members x join public.profiles p on p.id = x.user_id where x.thread_id = p_id and x.user_id <> auth.uid();
  select count(*) into n from public.dm_messages where thread_id = p_id;
  delete from public.dm_threads where id = p_id;
  perform public.log_action('message.conversation_deleted', jsonb_build_object('kind', 'direct message', 'with', v_people, 'messages', n));
end $$;
revoke all on function public.dm_delete_thread(uuid) from public, anon;
grant execute on function public.dm_delete_thread(uuid) to authenticated;

create or replace function public.dm_delete_message(p_id uuid) returns boolean
language plpgsql security definer set search_path = public as $$
declare m public.dm_messages%rowtype; l public.dm_messages%rowtype; v_people text;
begin
  if not public.is_board() then raise exception 'Board members only.'; end if;
  select * into m from public.dm_messages where id = p_id;
  if not found or not public.dm_in(m.thread_id) then raise exception 'Message not found.'; end if;
  perform 1 from public.dm_threads where id = m.thread_id for update;
  select string_agg(p.full_name, ', ' order by p.full_name) into v_people
    from public.dm_members x join public.profiles p on p.id = x.user_id where x.thread_id = m.thread_id and x.user_id <> auth.uid();
  delete from public.dm_messages where id = p_id;
  perform public.log_action('message.deleted', jsonb_build_object('kind', 'direct message', 'with', v_people,
    'written_by', (select full_name from public.profiles where id = m.author_id), 'sent', m.created_at));
  select * into l from public.dm_messages where thread_id = m.thread_id order by created_at desc, id desc limit 1;
  if not found then delete from public.dm_threads where id = m.thread_id; return true; end if;
  update public.dm_threads set last_activity_at = l.created_at, last_message_by = l.author_id,
         message_count = (select count(*) from public.dm_messages where thread_id = m.thread_id) where id = m.thread_id;
  return false;
end $$;
revoke all on function public.dm_delete_message(uuid) from public, anon;
grant execute on function public.dm_delete_message(uuid) to authenticated;
