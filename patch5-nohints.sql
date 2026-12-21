-- Patch 5: no hints from join failures. Every failed join returns the SAME plain
-- message with the SAME shape, whether the code is malformed, does not exist,
-- the room is full, or too many tries were made in the last minute.
-- Failed tries are still counted (10 per rolling minute) so guessing is throttled.

create or replace function public.join_room(p_room text, p_session text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare code text := upper(regexp_replace(coalesce(p_room,''), '[^A-Za-z0-9]', '', 'g'));
  cname text; pid uuid; exp timestamptz;
begin
  if p_session is null or p_session !~ '^[A-Za-z0-9-]{8,80}$' then
    return jsonb_build_object('error', 'That code is wrong. Check the code you were sent and try again.');
  end if;
  perform public.c_cleanup();
  delete from public.c_join_tries where at < now() - interval '2 minutes';
  if (select count(*) from public.c_join_tries where at > now() - interval '60 seconds') >= 10 then
    return jsonb_build_object('error', 'That code is wrong. Check the code you were sent and try again.');
  end if;
  select expires_at into exp from public.c_rooms where room_code = code;
  if exp is null then
    insert into public.c_join_tries default values;
    return jsonb_build_object('error', 'That code is wrong. Check the code you were sent and try again.');
  end if;
  select id, codename into pid, cname from public.c_people where room_code = code and session_id = p_session;
  if pid is not null then
    update public.c_people set last_seen_at = now() where id = pid;
    return jsonb_build_object('room_code', code, 'codename', cname, 'person_id', pid, 'expires_at', exp);
  end if;
  if (select count(*) from public.c_people where room_code = code) >= 50 then
    insert into public.c_join_tries default values;
    return jsonb_build_object('error', 'That code is wrong. Check the code you were sent and try again.');
  end if;
  cname := public.c_pick_name(code);
  insert into public.c_people(room_code, session_id, codename) values (code, p_session, cname) returning id into pid;
  return jsonb_build_object('room_code', code, 'codename', cname, 'person_id', pid, 'expires_at', exp);
end;
$$;
