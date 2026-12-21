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
