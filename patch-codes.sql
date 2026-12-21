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
