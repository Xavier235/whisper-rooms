-- Whisper Rooms backend. Run once in Supabase SQL Editor.
-- Replace __ADMIN_SECRET__ below with the owner secret at run time only (the copy in git keeps the placeholder if you re-run from here).
create extension if not exists pgcrypto;

create table if not exists public.c_rooms (
  room_code text primary key,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null
);
create table if not exists public.c_people (
  id uuid primary key default gen_random_uuid(),
  room_code text not null references public.c_rooms(room_code) on delete cascade,
  session_id text not null,
  codename text not null,
  joined_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  unique (room_code, session_id)
);
create table if not exists public.c_msgs (
  id bigint generated always as identity primary key,
  room_code text not null references public.c_rooms(room_code) on delete cascade,
  person_id uuid not null references public.c_people(id) on delete cascade,
  codename text not null,
  body text not null check (char_length(body) between 1 and 1000),
  created_at timestamptz not null default now()
);
create table if not exists public.c_admin (
  id int primary key check (id = 1),
  pw_hash text not null
);
create table if not exists public.c_attempts (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  ok boolean not null
);
create index if not exists c_msgs_room_id_idx on public.c_msgs(room_code, id);
create index if not exists c_people_room_idx on public.c_people(room_code);
create index if not exists c_rooms_exp_idx on public.c_rooms(expires_at);

alter table public.c_rooms enable row level security;
alter table public.c_people enable row level security;
alter table public.c_msgs enable row level security;
alter table public.c_admin enable row level security;
alter table public.c_attempts enable row level security;
revoke all on all tables in schema public from anon, authenticated;

insert into public.c_admin(id, pw_hash) values (1, crypt('__ADMIN_SECRET__', gen_salt('bf', 12)))
on conflict (id) do update set pw_hash = excluded.pw_hash;

create or replace function public.c_cleanup() returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from public.c_rooms where expires_at < now();
  delete from public.c_attempts where at < now() - interval '1 day';
end;
$$;

create or replace function public.c_pick_name(p_room text) returns text
language plpgsql security definer set search_path = public as $$
declare
  adj text[] := array['Quiet','Brave','Swift','Gentle','Bright','Hidden','Curious','Calm','Bold','Misty','Happy','Silent','Clever','Warm','Proud','Lucky'];
  noun text[] := array['Otter','Fox','Heron','Maple','Comet','Lagoon','Badger','Falcon','Willow','Cinder','Harbor','Orchid','Quartz','Breeze','Summit','Timber'];
  name text; i int := 0;
begin
  loop
    i := i + 1;
    name := adj[1 + floor(random()*array_length(adj,1))::int] || ' ' || noun[1 + floor(random()*array_length(noun,1))::int] || ' ' || (10 + floor(random()*90))::int;
    exit when not exists (select 1 from public.c_people where room_code = p_room and codename = name) or i > 60;
  end loop;
  return name || '-' || i;
end;
$$;

create or replace function public.create_room(p_session text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare code text; adj text[] := array['night','quiet','amber','misty','velvet','cobalt','maple','onyx','willow','harbor','lumen','cinder'];
  noun text[] := array['market','lagoon','orchard','falcon','comet','breeze','summit','timber','quartz','meadow','signal','garden'];
  cname text; pid uuid;
begin
  if p_session is null or p_session !~ '^[A-Za-z0-9-]{8,80}$' then raise exception 'Bad session'; end if;
  perform public.c_cleanup();
  loop
    code := adj[1 + floor(random()*array_length(adj,1))::int] || '-' || noun[1 + floor(random()*array_length(noun,1))::int] || '-' || lpad((floor(random()*1000000))::int::text, 6, '0');
    exit when not exists (select 1 from public.c_rooms where room_code = code);
  end loop;
  insert into public.c_rooms(room_code, expires_at) values (code, now() + interval '24 hours');
  cname := public.c_pick_name(code);
  insert into public.c_people(room_code, session_id, codename) values (code, p_session, cname) returning id into pid;
  return jsonb_build_object('room_code', code, 'codename', cname, 'person_id', pid, 'expires_at', now() + interval '24 hours');
end;
$$;

create or replace function public.join_room(p_room text, p_session text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare code text := lower(trim(p_room)); cname text; pid uuid; exp timestamptz;
begin
  if p_session is null or p_session !~ '^[A-Za-z0-9-]{8,80}$' then raise exception 'Bad session'; end if;
  perform public.c_cleanup();
  select expires_at into exp from public.c_rooms where room_code = code;
  if exp is null then raise exception 'Room not found or it has expired'; end if;
  select id, codename into pid, cname from public.c_people where room_code = code and session_id = p_session;
  if pid is not null then
    update public.c_people set last_seen_at = now() where id = pid;
    return jsonb_build_object('room_code', code, 'codename', cname, 'person_id', pid, 'expires_at', exp);
  end if;
  if (select count(*) from public.c_people where room_code = code) >= 50 then raise exception 'Room is full'; end if;
  cname := public.c_pick_name(code);
  insert into public.c_people(room_code, session_id, codename) values (code, p_session, cname) returning id into pid;
  return jsonb_build_object('room_code', code, 'codename', cname, 'person_id', pid, 'expires_at', exp);
end;
$$;

create or replace function public.heartbeat(p_room text, p_session text, p_person uuid) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  update public.c_people set last_seen_at = now()
  where room_code = lower(trim(p_room)) and session_id = p_session and id = p_person;
  return found;
end;
$$;

create or replace function public.send_msg(p_room text, p_session text, p_person uuid, p_body text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare code text := lower(trim(p_room)); txt text := trim(coalesce(p_body,'')); cname text; mid bigint; ts timestamptz;
begin
  if char_length(txt) < 1 or char_length(txt) > 1000 then raise exception 'Message must be 1 to 1000 characters'; end if;
  if not exists (select 1 from public.c_rooms where room_code = code and expires_at > now()) then raise exception 'Room not found or it has expired'; end if;
  select codename into cname from public.c_people where id = p_person and room_code = code and session_id = p_session;
  if cname is null then raise exception 'You are not in this room'; end if;
  if (select count(*) from public.c_msgs where person_id = p_person and created_at > now() - interval '10 seconds') >= 5
     or (select count(*) from public.c_msgs where person_id = p_person and created_at > now() - interval '1 minute') >= 30 then
    raise exception 'You are sending too fast. Wait a few seconds.';
  end if;
  insert into public.c_msgs(room_code, person_id, codename, body) values (code, p_person, cname, txt) returning id, created_at into mid, ts;
  update public.c_people set last_seen_at = now() where id = p_person;
  return jsonb_build_object('id', mid, 'codename', cname, 'body', txt, 'created_at', ts, 'person_id', p_person);
end;
$$;

create or replace function public.history(p_room text, p_session text, p_person uuid, p_after bigint default 0) returns jsonb
language plpgsql security definer set search_path = public as $$
declare code text := lower(trim(p_room)); cname text;
begin
  perform public.c_cleanup();
  select codename into cname from public.c_people where id = p_person and room_code = code and session_id = p_session;
  if cname is null then raise exception 'You are not in this room'; end if;
  update public.c_people set last_seen_at = now() where id = p_person;
  return jsonb_build_object(
    'codename', cname,
    'people_here', (select count(*) from public.c_people where room_code = code and last_seen_at > now() - interval '90 seconds'),
    'messages', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'codename', m.codename, 'body', m.body, 'created_at', m.created_at, 'person_id', m.person_id) order by m.id)
      from (select * from public.c_msgs where room_code = code and id > coalesce(p_after,0) order by id limit 200) m), '[]'::jsonb));
end;
$$;

create or replace function public.admin_overview(p_secret text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare h text; fails int;
begin
  perform public.c_cleanup();
  delete from public.c_attempts where at < now() - interval '2 minutes';
  select count(*) into fails from public.c_attempts where not ok and at > now() - interval '60 seconds';
  if fails >= 5 then raise exception 'Too many tries. Wait a minute and try again.'; end if;
  select pw_hash into h from public.c_admin where id = 1;
  if h is null or crypt(coalesce(p_secret,''), h) <> h then
    insert into public.c_attempts(ok) values (false);
    raise exception 'Wrong secret';
  end if;
  insert into public.c_attempts(ok) values (true);
  return jsonb_build_object('rooms', coalesce((
    select jsonb_agg(obj order by created desc) from (
      select r.created_at as created,
        jsonb_build_object('room_code', r.room_code, 'created_at', r.created_at, 'expires_at', r.expires_at,
          'people', coalesce((select jsonb_agg(p order by p->>'joined_at') from (
            select jsonb_build_object('codename', cp.codename, 'session_short', left(cp.session_id, 8),
              'joined_at', cp.joined_at, 'last_seen_at', cp.last_seen_at,
              'msg_count', (select count(*) from public.c_msgs m where m.person_id = cp.id),
              'messages', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'body', m.body, 'created_at', m.created_at) order by m.id) from public.c_msgs m where m.person_id = cp.id), '[]'::jsonb)
            ) as p from public.c_people cp where cp.room_code = r.room_code) sub), '[]'::jsonb)
        ) as obj
      from public.c_rooms r order by r.created_at desc limit 20
    ) t), '[]'::jsonb));
end;
$$;

revoke all on function public.create_room(text) from public;
revoke all on function public.join_room(text, text) from public;
revoke all on function public.heartbeat(text, text, uuid) from public;
revoke all on function public.send_msg(text, text, uuid, text) from public;
revoke all on function public.history(text, text, uuid, bigint) from public;
revoke all on function public.admin_overview(text) from public;
grant execute on function public.create_room(text) to anon;
grant execute on function public.join_room(text, text) to anon;
grant execute on function public.heartbeat(text, text, uuid) to anon;
grant execute on function public.send_msg(text, text, uuid, text) to anon;
grant execute on function public.history(text, text, uuid, bigint) to anon;
grant execute on function public.admin_overview(text) to anon;

-- After running the above once, run this once too (pgcrypto lives in the extensions schema):
alter function public.admin_overview(text) set search_path = public, extensions;
-- Patch: strongly random room codes + join-attempt limiting. Run once in Supabase SQL Editor.
create table if not exists public.c_join_tries (
  id bigint generated always as identity primary key,
  at timestamptz not null default now()
);
alter table public.c_join_tries enable row level security;
revoke all on public.c_join_tries from anon, authenticated;

create or replace function public.c_cleanup() returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from public.c_rooms where expires_at < now();
  delete from public.c_attempts where at < now() - interval '1 day';
  delete from public.c_join_tries where at < now() - interval '1 day';
end;
$$;

create or replace function public.c_new_code() returns text
language plpgsql security definer set search_path = public, extensions as $$
declare raw bytea := gen_random_bytes(12);
  alpha text := '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
  out text := ''; i int;
begin
  for i in 1..12 loop
    out := out || substr(alpha, (get_byte(raw, i-1) % 32) + 1, 1);
  end loop;
  return out;
end;
$$;

create or replace function public.create_room(p_session text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare code text; cname text; pid uuid;
begin
  if p_session is null or p_session !~ '^[A-Za-z0-9-]{8,80}$' then raise exception 'Bad session'; end if;
  perform public.c_cleanup();
  if (select count(*) from public.c_rooms where created_at > now() - interval '60 seconds') >= 30 then
    raise exception 'The site is busy right now. Try again in a minute.';
  end if;
  loop
    code := public.c_new_code();
    exit when not exists (select 1 from public.c_rooms where room_code = code);
  end loop;
  insert into public.c_rooms(room_code, expires_at) values (code, now() + interval '24 hours');
  cname := public.c_pick_name(code);
  insert into public.c_people(room_code, session_id, codename) values (code, p_session, cname) returning id into pid;
  return jsonb_build_object('room_code', code, 'codename', cname, 'person_id', pid, 'expires_at', now() + interval '24 hours');
end;
$$;

create or replace function public.join_room(p_room text, p_session text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare code text := upper(regexp_replace(coalesce(p_room,''), '[^A-Za-z0-9]', '', 'g'));
  cname text; pid uuid; exp timestamptz;
begin
  if p_session is null or p_session !~ '^[A-Za-z0-9-]{8,80}$' then raise exception 'Bad session'; end if;
  perform public.c_cleanup();
  delete from public.c_join_tries where at < now() - interval '2 minutes';
  if (select count(*) from public.c_join_tries where at > now() - interval '60 seconds') >= 10 then
    raise exception 'Room not found or it has expired';
  end if;
  select expires_at into exp from public.c_rooms where room_code = code;
  if exp is null then
    insert into public.c_join_tries default values;
    raise exception 'Room not found or it has expired';
  end if;
  select id, codename into pid, cname from public.c_people where room_code = code and session_id = p_session;
  if pid is not null then
    update public.c_people set last_seen_at = now() where id = pid;
    return jsonb_build_object('room_code', code, 'codename', cname, 'person_id', pid, 'expires_at', exp);
  end if;
  if (select count(*) from public.c_people where room_code = code) >= 50 then raise exception 'Room is full'; end if;
  cname := public.c_pick_name(code);
  insert into public.c_people(room_code, session_id, codename) values (code, p_session, cname) returning id into pid;
  return jsonb_build_object('room_code', code, 'codename', cname, 'person_id', pid, 'expires_at', exp);
end;
$$;

create or replace function public.heartbeat(p_room text, p_session text, p_person uuid) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  update public.c_people set last_seen_at = now()
  where room_code = upper(regexp_replace(coalesce(p_room,''), '[^A-Za-z0-9]', '', 'g')) and session_id = p_session and id = p_person;
  return found;
end;
$$;

create or replace function public.send_msg(p_room text, p_session text, p_person uuid, p_body text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare code text := upper(regexp_replace(coalesce(p_room,''), '[^A-Za-z0-9]', '', 'g'));
  txt text := trim(coalesce(p_body,'')); cname text; mid bigint; ts timestamptz;
begin
  if char_length(txt) < 1 or char_length(txt) > 1000 then raise exception 'Message must be 1 to 1000 characters'; end if;
  if not exists (select 1 from public.c_rooms where room_code = code and expires_at > now()) then raise exception 'Room not found or it has expired'; end if;
  select codename into cname from public.c_people where id = p_person and room_code = code and session_id = p_session;
  if cname is null then raise exception 'You are not in this room'; end if;
  if (select count(*) from public.c_msgs where person_id = p_person and created_at > now() - interval '10 seconds') >= 5
     or (select count(*) from public.c_msgs where person_id = p_person and created_at > now() - interval '1 minute') >= 30 then
    raise exception 'You are sending too fast. Wait a few seconds.';
  end if;
  insert into public.c_msgs(room_code, person_id, codename, body) values (code, p_person, cname, txt) returning id, created_at into mid, ts;
  update public.c_people set last_seen_at = now() where id = p_person;
  return jsonb_build_object('id', mid, 'codename', cname, 'body', txt, 'created_at', ts, 'person_id', p_person);
end;
$$;

create or replace function public.history(p_room text, p_session text, p_person uuid, p_after bigint default 0) returns jsonb
language plpgsql security definer set search_path = public as $$
declare code text := upper(regexp_replace(coalesce(p_room,''), '[^A-Za-z0-9]', '', 'g'));
  cname text;
begin
  perform public.c_cleanup();
  select codename into cname from public.c_people where id = p_person and room_code = code and session_id = p_session;
  if cname is null then raise exception 'You are not in this room'; end if;
  update public.c_people set last_seen_at = now() where id = p_person;
  return jsonb_build_object(
    'codename', cname,
    'people_here', (select count(*) from public.c_people where room_code = code and last_seen_at > now() - interval '90 seconds'),
    'messages', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'codename', m.codename, 'body', m.body, 'created_at', m.created_at, 'person_id', m.person_id) order by m.id)
      from (select * from public.c_msgs where room_code = code and id > coalesce(p_after,0) order by id limit 200) m), '[]'::jsonb));
end;
$$;

revoke all on function public.c_new_code() from public;
-- Patch 2: failed-attempt logging must survive (return error JSON instead of raising after insert, so the inserted try is not rolled back).
create or replace function public.join_room(p_room text, p_session text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare code text := upper(regexp_replace(coalesce(p_room,''), '[^A-Za-z0-9]', '', 'g'));
  cname text; pid uuid; exp timestamptz;
begin
  if p_session is null or p_session !~ '^[A-Za-z0-9-]{8,80}$' then raise exception 'Bad session'; end if;
  perform public.c_cleanup();
  delete from public.c_join_tries where at < now() - interval '2 minutes';
  if (select count(*) from public.c_join_tries where at > now() - interval '60 seconds') >= 10 then
    raise exception 'Room not found or it has expired';
  end if;
  select expires_at into exp from public.c_rooms where room_code = code;
  if exp is null then
    insert into public.c_join_tries default values;
    return jsonb_build_object('error', 'Room not found or it has expired');
  end if;
  select id, codename into pid, cname from public.c_people where room_code = code and session_id = p_session;
  if pid is not null then
    update public.c_people set last_seen_at = now() where id = pid;
    return jsonb_build_object('room_code', code, 'codename', cname, 'person_id', pid, 'expires_at', exp);
  end if;
  if (select count(*) from public.c_people where room_code = code) >= 50 then raise exception 'Room is full'; end if;
  cname := public.c_pick_name(code);
  insert into public.c_people(room_code, session_id, codename) values (code, p_session, cname) returning id into pid;
  return jsonb_build_object('room_code', code, 'codename', cname, 'person_id', pid, 'expires_at', exp);
end;
$$;

create or replace function public.admin_overview(p_secret text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare h text; fails int;
begin
  perform public.c_cleanup();
  delete from public.c_attempts where at < now() - interval '2 minutes';
  select count(*) into fails from public.c_attempts where not ok and at > now() - interval '60 seconds';
  if fails >= 5 then raise exception 'Too many tries. Wait a minute and try again.'; end if;
  select pw_hash into h from public.c_admin where id = 1;
  if h is null or crypt(coalesce(p_secret,''), h) <> h then
    insert into public.c_attempts(ok) values (false);
    return jsonb_build_object('error', 'Wrong secret');
  end if;
  insert into public.c_attempts(ok) values (true);
  return jsonb_build_object('rooms', coalesce((
    select jsonb_agg(obj order by created desc) from (
      select r.created_at as created,
        jsonb_build_object('room_code', r.room_code, 'created_at', r.created_at, 'expires_at', r.expires_at,
          'people', coalesce((select jsonb_agg(p order by p->>'joined_at') from (
            select jsonb_build_object('codename', cp.codename, 'session_short', left(cp.session_id, 8),
              'joined_at', cp.joined_at, 'last_seen_at', cp.last_seen_at,
              'msg_count', (select count(*) from public.c_msgs m where m.person_id = cp.id),
              'messages', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'body', m.body, 'created_at', m.created_at) order by m.id) from public.c_msgs m where m.person_id = cp.id), '[]'::jsonb)
            ) as p from public.c_people cp where cp.room_code = r.room_code) sub), '[]'::jsonb)
        ) as obj
      from public.c_rooms r order by r.created_at desc limit 20
    ) t), '[]'::jsonb));
end;
$$;
-- Patch 2: failed-attempt logging must survive (return error JSON instead of raising after insert, so the inserted try is not rolled back).
create or replace function public.join_room(p_room text, p_session text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare code text := upper(regexp_replace(coalesce(p_room,''), '[^A-Za-z0-9]', '', 'g'));
  cname text; pid uuid; exp timestamptz;
begin
  if p_session is null or p_session !~ '^[A-Za-z0-9-]{8,80}$' then raise exception 'Bad session'; end if;
  perform public.c_cleanup();
  delete from public.c_join_tries where at < now() - interval '2 minutes';
  if (select count(*) from public.c_join_tries where at > now() - interval '60 seconds') >= 10 then
    raise exception 'Room not found or it has expired';
  end if;
  select expires_at into exp from public.c_rooms where room_code = code;
  if exp is null then
    insert into public.c_join_tries default values;
    return jsonb_build_object('error', 'Room not found or it has expired');
  end if;
  select id, codename into pid, cname from public.c_people where room_code = code and session_id = p_session;
  if pid is not null then
    update public.c_people set last_seen_at = now() where id = pid;
    return jsonb_build_object('room_code', code, 'codename', cname, 'person_id', pid, 'expires_at', exp);
  end if;
  if (select count(*) from public.c_people where room_code = code) >= 50 then raise exception 'Room is full'; end if;
  cname := public.c_pick_name(code);
  insert into public.c_people(room_code, session_id, codename) values (code, p_session, cname) returning id into pid;
  return jsonb_build_object('room_code', code, 'codename', cname, 'person_id', pid, 'expires_at', exp);
end;
$$;

create or replace function public.admin_overview(p_secret text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare h text; fails int;
begin
  perform public.c_cleanup();
  delete from public.c_attempts where at < now() - interval '2 minutes';
  select count(*) into fails from public.c_attempts where not ok and at > now() - interval '60 seconds';
  if fails >= 5 then raise exception 'Too many tries. Wait a minute and try again.'; end if;
  select pw_hash into h from public.c_admin where id = 1;
  if h is null or crypt(coalesce(p_secret,''), h) <> h then
    insert into public.c_attempts(ok) values (false);
    return jsonb_build_object('error', 'Wrong secret');
  end if;
  insert into public.c_attempts(ok) values (true);
  return jsonb_build_object('rooms', coalesce((
    select jsonb_agg(obj order by created desc) from (
      select r.created_at as created,
        jsonb_build_object('room_code', r.room_code, 'created_at', r.created_at, 'expires_at', r.expires_at,
          'people', coalesce((select jsonb_agg(p order by p->>'joined_at') from (
            select jsonb_build_object('codename', cp.codename, 'session_short', left(cp.session_id, 8),
              'joined_at', cp.joined_at, 'last_seen_at', cp.last_seen_at,
              'msg_count', (select count(*) from public.c_msgs m where m.person_id = cp.id),
              'messages', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'body', m.body, 'created_at', m.created_at) order by m.id) from public.c_msgs m where m.person_id = cp.id), '[]'::jsonb)
            ) as p from public.c_people cp where cp.room_code = r.room_code) sub), '[]'::jsonb)
        ) as obj
      from public.c_rooms r order by r.created_at desc limit 20
    ) t), '[]'::jsonb));
end;
$$;

alter function public.admin_overview(text) set search_path = public, extensions;
-- Patch 3: history also returns the room's codenames with join times, so clients can show a real "joined" line (retained identities return with the same person id, so no duplicate join lines).
create or replace function public.history(p_room text, p_session text, p_person uuid, p_after bigint default 0) returns jsonb
language plpgsql security definer set search_path = public as $$
declare code text := upper(regexp_replace(coalesce(p_room,''), '[^A-Za-z0-9]', '', 'g'));
  cname text;
begin
  perform public.c_cleanup();
  select codename into cname from public.c_people where id = p_person and room_code = code and session_id = p_session;
  if cname is null then raise exception 'You are not in this room'; end if;
  update public.c_people set last_seen_at = now() where id = p_person;
  return jsonb_build_object(
    'codename', cname,
    'people_here', (select count(*) from public.c_people where room_code = code and last_seen_at > now() - interval '90 seconds'),
    'people', coalesce((select jsonb_agg(jsonb_build_object('person_id', cp.id, 'codename', cp.codename, 'joined_at', cp.joined_at) order by cp.joined_at) from public.c_people cp where cp.room_code = code), '[]'::jsonb),
    'messages', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'codename', m.codename, 'body', m.body, 'created_at', m.created_at, 'person_id', m.person_id) order by m.id)
      from (select * from public.c_msgs where room_code = code and id > coalesce(p_after,0) order by id limit 200) m), '[]'::jsonb));
end;
$$;
