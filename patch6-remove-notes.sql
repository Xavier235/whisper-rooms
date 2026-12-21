-- Patch 6: remove the notes feature from the backend.
-- Restores the pre-notes admin_overview (Patch 2 version, no note fields),
-- drops the four notes RPCs, and drops the notes table.
-- Chat, join limits and owner-secret checking are unchanged by this patch.

create or replace function public.admin_overview(p_secret text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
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
$$;;

alter function public.admin_overview(text) set search_path = public, extensions;

drop function if exists public.leave_note(text, text, uuid, text);
drop function if exists public.edit_note(text, text, uuid, bigint, text);
drop function if exists public.delete_note(text, text, uuid, bigint);
drop function if exists public.list_notes(text, text, uuid);
drop table if exists public.c_notes;
