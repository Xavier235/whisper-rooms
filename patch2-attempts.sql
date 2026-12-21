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
