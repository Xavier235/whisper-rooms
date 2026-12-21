-- Patch 4: room notes. Notes belong to a room and a codename (person).
-- Only the author (same room + session + person token) can edit/delete their own note.
-- Tables are locked: RLS on, no direct anon access. All access goes through SECURITY DEFINER RPCs below.

create table if not exists public.c_notes (
  id bigint generated always as identity primary key,
  room_code text not null references public.c_rooms(room_code) on delete cascade,
  person_id uuid not null references public.c_people(id) on delete cascade,
  codename text not null,
  body text not null check (char_length(body) between 1 and 1000),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists c_notes_room_idx on public.c_notes(room_code, id);
create index if not exists c_notes_person_idx on public.c_notes(person_id, created_at);

alter table public.c_notes enable row level security;
revoke all on table public.c_notes from anon, authenticated, public;

-- leave a note
create or replace function public.leave_note(p_room text, p_session text, p_person uuid, p_body text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare code text := upper(regexp_replace(coalesce(p_room,''), '[^A-Za-z0-9]', '', 'g'));
  cname text; txt text := btrim(coalesce(p_body,'')); rec public.c_notes; recent int;
begin
  perform public.c_cleanup();
  select codename into cname from public.c_people where id = p_person and room_code = code and session_id = p_session;
  if cname is null then raise exception 'You are not in this room'; end if;
  if char_length(txt) = 0 then raise exception 'Write something first'; end if;
  if char_length(txt) > 1000 then raise exception 'Notes can be at most 1000 characters'; end if;
  select count(*) into recent from public.c_notes where person_id = p_person and created_at > now() - interval '10 seconds';
  if recent >= 5 then raise exception 'Slow down a little — too many notes in a few seconds'; end if;
  select count(*) into recent from public.c_notes where person_id = p_person and created_at > now() - interval '60 seconds';
  if recent >= 30 then raise exception 'Slow down a little — too many notes in a minute'; end if;
  insert into public.c_notes(room_code, person_id, codename, body) values (code, p_person, cname, txt) returning * into rec;
  update public.c_people set last_seen_at = now() where id = p_person;
  return jsonb_build_object('id', rec.id, 'codename', rec.codename, 'body', rec.body, 'created_at', rec.created_at, 'updated_at', rec.updated_at, 'person_id', rec.person_id);
end;
$$;

-- edit own note only
create or replace function public.edit_note(p_room text, p_session text, p_person uuid, p_note bigint, p_body text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare code text := upper(regexp_replace(coalesce(p_room,''), '[^A-Za-z0-9]', '', 'g'));
  cname text; txt text := btrim(coalesce(p_body,'')); rec public.c_notes; recent int;
begin
  perform public.c_cleanup();
  select codename into cname from public.c_people where id = p_person and room_code = code and session_id = p_session;
  if cname is null then raise exception 'You are not in this room'; end if;
  if char_length(txt) = 0 then raise exception 'Write something first'; end if;
  if char_length(txt) > 1000 then raise exception 'Notes can be at most 1000 characters'; end if;
  select count(*) into recent from public.c_notes where person_id = p_person and updated_at > now() - interval '10 seconds';
  if recent >= 5 then raise exception 'Slow down a little — too many edits in a few seconds'; end if;
  update public.c_notes set body = txt, updated_at = now()
    where id = p_note and room_code = code and person_id = p_person
    returning * into rec;
  if rec.id is null then raise exception 'That note is not yours to edit'; end if;
  update public.c_people set last_seen_at = now() where id = p_person;
  return jsonb_build_object('id', rec.id, 'codename', rec.codename, 'body', rec.body, 'created_at', rec.created_at, 'updated_at', rec.updated_at, 'person_id', rec.person_id);
end;
$$;

-- delete own note only
create or replace function public.delete_note(p_room text, p_session text, p_person uuid, p_note bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare code text := upper(regexp_replace(coalesce(p_room,''), '[^A-Za-z0-9]', '', 'g'));
  cname text; gone int;
begin
  perform public.c_cleanup();
  select codename into cname from public.c_people where id = p_person and room_code = code and session_id = p_session;
  if cname is null then raise exception 'You are not in this room'; end if;
  delete from public.c_notes where id = p_note and room_code = code and person_id = p_person;
  get diagnostics gone = row_count;
  if gone = 0 then raise exception 'That note is not yours to delete'; end if;
  update public.c_people set last_seen_at = now() where id = p_person;
  return jsonb_build_object('ok', true, 'id', p_note);
end;
$$;

-- list notes for the room (anyone properly in the room can read them)
create or replace function public.list_notes(p_room text, p_session text, p_person uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare code text := upper(regexp_replace(coalesce(p_room,''), '[^A-Za-z0-9]', '', 'g'));
  cname text;
begin
  perform public.c_cleanup();
  select codename into cname from public.c_people where id = p_person and room_code = code and session_id = p_session;
  if cname is null then raise exception 'You are not in this room'; end if;
  update public.c_people set last_seen_at = now() where id = p_person;
  return jsonb_build_object('notes', coalesce((select jsonb_agg(jsonb_build_object('id', n.id, 'codename', n.codename, 'body', n.body, 'created_at', n.created_at, 'updated_at', n.updated_at, 'person_id', n.person_id, 'mine', (n.person_id = p_person)) order by n.id)
    from (select * from public.c_notes where room_code = code order by id limit 200) n), '[]'::jsonb));
end;
$$;

-- admin overview: same as before plus each person's notes (count + texts while they exist)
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
              'note_count', (select count(*) from public.c_notes n where n.person_id = cp.id),
              'messages', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'body', m.body, 'created_at', m.created_at) order by m.id) from public.c_msgs m where m.person_id = cp.id), '[]'::jsonb),
              'notes', coalesce((select jsonb_agg(jsonb_build_object('id', n.id, 'body', n.body, 'created_at', n.created_at, 'updated_at', n.updated_at) order by n.id) from public.c_notes n where n.person_id = cp.id), '[]'::jsonb)
            ) as p from public.c_people cp where cp.room_code = r.room_code) sub), '[]'::jsonb)
        ) as obj
      from public.c_rooms r order by r.created_at desc limit 20
    ) t), '[]'::jsonb));
end;
$$;

revoke all on function public.leave_note(text, text, uuid, text) from public;
revoke all on function public.edit_note(text, text, uuid, bigint, text) from public;
revoke all on function public.delete_note(text, text, uuid, bigint) from public;
revoke all on function public.list_notes(text, text, uuid) from public;
grant execute on function public.leave_note(text, text, uuid, text) to anon;
grant execute on function public.edit_note(text, text, uuid, bigint, text) to anon;
grant execute on function public.delete_note(text, text, uuid, bigint) to anon;
grant execute on function public.list_notes(text, text, uuid) to anon;
