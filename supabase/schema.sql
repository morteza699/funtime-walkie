-- =====================================================================
--  واکی تاکی فان تایم — Supabase schema (v2)
--  ⚠️ این اسکیما را فقط روی یک پروژهٔ Supabase «جدید و جداگانه» اجرا کنید.
--     هرگز روی پروژهٔ personal-accounting اجرا نشود.
--  ⚠️ پیش از اجرا بخش‌های README را بخوانید: ثبت‌نام باز خاموش،
--     برای ورود بدون ایمیل/تلفن از Anonymous sign-ins استفاده کنید.
--
--  تغییرات v2 (عضویت با @username + رمز شخصی، تأیید ادمین، اعلان):
--    • room_members: username یکتا در هر اتاق (lower), status
--      ('pending'|'approved'|'rejected'|'removed'), pin_hash (bcrypt),
--      failed_pin_attempts، pin_locked_until (قفل ۶۰ ثانیه‌ای بعد از ۵ تلاش)
--    • rooms: join_locked (قفل عضویت جدید توسط ادمین)
--    • RLS: فقط اعضای status='approved' به پیام‌ها و فایل‌های media دسترسی دارند؛
--      pending هیچ دسترسی‌ای به پیام/عکس/صدا ندارد.
--    • RPCهای امن: request_join_room, verify_member_pin, admin_approve_member,
--      admin_reject_member, admin_reset_member_pin, admin_remove_member,
--      admin_toggle_join_lock, rotate_invite_code
--    • push_subscriptions: آمادگی Web Push (فقط اعضای approved مشترک می‌شوند
--      و Edge Function فقط برای اعضای approved ارسال می‌کند)
--
--  قواعد نگهداری پیام‌ها (هم‌راستا با اپ):
--    • متن: دائمی (expires_at = null)
--    • صدا: حذف خودکار بعد از ۲۴ ساعت  (created_at + interval '1 day')
--    • عکس: حذف خودکار بعد از ۴۸ ساعت  (created_at + interval '2 days')
--  چت خصوصی ۱به‌۱ هنوز غیرفعال است؛ مدل داده آماده است.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 0) پیش‌نیازها (در Supabase از قبل آماده‌اند)
-- ---------------------------------------------------------------------
create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------------
-- 1) نوع‌های شمارشی
-- ---------------------------------------------------------------------
do $$ begin
  create type public.room_type as enum ('group', 'dm');
exception when duplicate_object then null; end $$;

do $$ begin
  create type public.member_role as enum ('owner', 'admin', 'member');
exception when duplicate_object then null; end $$;

do $$ begin
  create type public.message_type as enum ('text', 'voice', 'image');
exception when duplicate_object then null; end $$;

do $$ begin
  create type public.member_status as enum ('pending', 'approved', 'rejected', 'removed');
exception when duplicate_object then null; end $$;

-- ---------------------------------------------------------------------
-- 2) جدول‌ها
-- ---------------------------------------------------------------------

-- اتاق‌ها: کد دعوت هرگز به‌صورت متن ساده ذخیره نمی‌شود (فقط sha256).
create table if not exists public.rooms (
  id                uuid primary key default gen_random_uuid(),
  name              text not null check (char_length(btrim(name)) between 1 and 80),
  room_type         public.room_type not null default 'group',
  invite_code_hash  text unique check (invite_code_hash is null or invite_code_hash ~ '^[0-9a-f]{64}$'),
  pin_hash          text,                      -- bcrypt از pgcrypto (اختیاری، برای قفل PIN اتاق)
  join_locked       boolean not null default false,   -- v2: قفل عضویت جدید توسط ادمین
  invite_rotated_at timestamptz not null default now(),
  owner_id          uuid not null references auth.users(id) on delete restrict,
  max_members       integer not null default 16 check (max_members between 2 and 64),
  settings          jsonb not null default jsonb_build_object(
                      'photo_ttl_hours', 48,
                      'voice_ttl_hours', 24,
                      'allow_photos', true,
                      'allow_voice', true,
                      'dm_enabled', false
                    ),
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now(),
  constraint rooms_settings_object check (jsonb_typeof(settings) = 'object'),
  -- فقط گروه. برای فعال‌کردن چت خصوصی ۱به‌۱ این قید را حذف کنید.
  constraint rooms_v1_group_only check (room_type = 'group')
);

-- اعضای اتاق + آواتار (شناسهٔ شخصیت SVG یا عکس آپلودی ۲۵۶×۲۵۶)
-- عضویت با @username یکتا + رمز شخصی (فقط هش bcrypt) و تأیید ادمین انجام می‌شود.
create table if not exists public.room_members (
  id                  uuid primary key default gen_random_uuid(),
  room_id             uuid not null references public.rooms(id) on delete cascade,
  user_id             uuid not null references auth.users(id) on delete cascade,
  display_name        text not null check (char_length(btrim(display_name)) between 1 and 40),
  username            text not null check (username = lower(username) and username ~ '^[a-z0-9_.]{3,20}$'),
  avatar_svg_id       text check (avatar_svg_id is null or avatar_svg_id in
                        ('curly','beanie','dj','bun','shades','mustache','cap','headband')),
  avatar_url          text check (avatar_url is null or (avatar_url ~ '^https://' and char_length(avatar_url) <= 500)),
  role                public.member_role not null default 'member',
  status              public.member_status not null default 'pending',
  pin_hash            text check (pin_hash is null or pin_hash ~ '^\$2[aby]\$'),   -- bcrypt، هرگز متن ساده
  failed_pin_attempts integer not null default 0 check (failed_pin_attempts between 0 and 100),
  pin_locked_until    timestamptz,             -- قفل موقت ورود بعد از ۵ تلاش اشتباه (۶۰ ثانیه)
  requested_at        timestamptz not null default now(),
  approved_at         timestamptz,
  pin_updated_at      timestamptz,
  joined_at           timestamptz not null default now(),
  last_seen_at        timestamptz,
  unique (room_id, user_id),
  constraint room_members_one_avatar check (not (avatar_svg_id is not null and avatar_url is not null))
);
create index if not exists room_members_user_idx on public.room_members (user_id);
create index if not exists room_members_room_idx on public.room_members (room_id);
create index if not exists room_members_status_idx on public.room_members (room_id, status);
-- نام کاربری یکتا در هر اتاق (بدون حساسیت به بزرگی/کوچکی حروف)
create unique index if not exists room_members_room_username_idx
  on public.room_members (room_id, lower(username));

-- پیام‌ها: متن (دائمی) / صدا (۲۴ ساعت) / عکس (۴۸ ساعت)
create table if not exists public.messages (
  id              uuid primary key default gen_random_uuid(),
  room_id         uuid not null references public.rooms(id) on delete cascade,
  -- در حالت گروهی conversation_id همیشه برابر room_id است (تریگر زیر تضمین می‌کند).
  conversation_id uuid not null default gen_random_uuid(),
  sender_id       uuid not null references auth.users(id) on delete cascade,
  type            public.message_type not null,
  text_content    text check (text_content is null or char_length(text_content) between 1 and 2000),
  -- مسیر فایل در باکت خصوصی media:  {room_id}/{img|voice}/{file}
  media_path      text check (media_path is null or
                    (char_length(media_path) <= 400 and media_path ~ '^[0-9a-f-]{36}/(img|voice)/[A-Za-z0-9._-]+$')),
  media_url       text check (media_url is null or media_url ~ '^https://'),   -- فقط signed URL کوتاه‌عمر (اختیاری/کش)
  media_size_bytes bigint check (media_size_bytes is null or media_size_bytes between 1 and 5242880),
  media_mime      text check (media_mime is null or media_mime in
                    ('image/webp','image/jpeg','audio/webm','audio/mp4','audio/ogg')),
  width           integer check (width is null or width between 1 and 4096),
  height          integer check (height is null or height between 1 and 4096),
  duration_sec    numeric(6,2) check (duration_sec is null or duration_sec between 0 and 60),
  waveform        smallint[] check (waveform is null or (array_length(waveform, 1) between 1 and 64)),
  -- شکل: { "😂": ["<user uuid>", ...], ... } — فقط با RPC toggle_reaction تغییر می‌کند.
  reactions       jsonb not null default '{}'::jsonb,
  created_at      timestamptz not null default now(),
  -- متن: null | صدا: created_at + 1 day | عکس: created_at + 2 days (تریگر messages_set_defaults)
  expires_at      timestamptz,
  constraint messages_reactions_object check (jsonb_typeof(reactions) = 'object'),
  constraint messages_shape check (
    (type = 'text'  and text_content is not null and media_path is null and media_size_bytes is null)
    or
    (type in ('voice','image') and text_content is null and media_path is not null and media_size_bytes is not null)
  ),
  constraint messages_mime_matches_type check (
    media_mime is null
    or (type = 'image' and media_mime in ('image/webp','image/jpeg'))
    or (type = 'voice' and media_mime in ('audio/webm','audio/mp4','audio/ogg'))
  ),
  constraint messages_text_no_expiry check (type <> 'text'  or expires_at is null),
  constraint messages_voice_ttl_24h  check (type <> 'voice' or (expires_at is not null and expires_at > created_at and expires_at <= created_at + interval '1 day')),
  constraint messages_image_ttl_48h  check (type <> 'image' or (expires_at is not null and expires_at > created_at and expires_at <= created_at + interval '2 days')),
  constraint messages_v1_conversation check (conversation_id = room_id)
);
create index if not exists messages_room_created_idx on public.messages (room_id, created_at desc);
create index if not exists messages_expires_idx on public.messages (expires_at) where expires_at is not null;
create index if not exists messages_sender_idx on public.messages (sender_id);

-- v2: اشتراک‌های Web Push (فقط اعضای status='approved' می‌توانند داشته باشند).
-- Edge Function با VAPID فقط برای اعضای approved به این endpointها push می‌فرستد.
create table if not exists public.push_subscriptions (
  id          uuid primary key default gen_random_uuid(),
  member_id   uuid not null references public.room_members(id) on delete cascade,
  endpoint    text not null unique check (char_length(endpoint) between 20 and 2048 and endpoint ~ '^https://'),
  p256dh      text not null check (char_length(p256dh) between 16 and 256),
  auth        text not null check (char_length(auth) between 8 and 256),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index if not exists push_subscriptions_member_idx on public.push_subscriptions (member_id);

-- ---------------------------------------------------------------------
-- 3) توابع کمکی (همه با search_path ثابت)
-- ---------------------------------------------------------------------

-- تبدیل امن متن به uuid (برای مسیرهای Storage؛ هرگز خطا پرتاب نمی‌کند)
create or replace function public.try_uuid(p text)
returns uuid
language plpgsql
immutable
set search_path = public
as $$
begin
  return p::uuid;
exception when others then
  return null;
end;
$$;

-- آیا کاربر احرازشده «عضو تأییدشده»ٔ این اتاق است؟ (v2: فقط status='approved')
create or replace function public.is_room_member(p_room_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.room_members m
    where m.room_id = p_room_id and m.user_id = auth.uid()
      and m.status = 'approved'
  );
$$;

-- آیا کاربر احرازشده مدیر/مالک «تأییدشده»ٔ این اتاق است؟
create or replace function public.is_room_admin(p_room_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.room_members m
    where m.room_id = p_room_id and m.user_id = auth.uid()
      and m.status = 'approved'
      and m.role in ('owner', 'admin')
  );
$$;

-- آیا این رکورد عضویت مال خود کاربر است و وضعیتش approved است؟ (برای push_subscriptions)
create or replace function public.is_own_approved_member(p_member_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.room_members m
    where m.id = p_member_id and m.user_id = auth.uid()
      and m.status = 'approved'
  );
$$;

-- هش کد دعوت (sha256 هگز) — کد خام هرگز ذخیره نمی‌شود
create or replace function public.hash_invite_code(p_code text)
returns text
language sql
immutable
set search_path = public
as $$
  select encode(sha256(convert_to(upper(btrim(coalesce(p_code, ''))), 'UTF8')), 'hex');
$$;

-- پالت مجاز واکنش‌ها (بدون هیچ ایموجی حیوانی؛ هم‌راستا با اپ)
create or replace function public.reaction_palette()
returns text[]
language sql
immutable
parallel safe
as $$
  select array[
    '😂','❤️','🔥','👏','😍','👍','🥰','🤩','😎','🤣','😄','😅','🙌','💪','✨','💯',
    '🎉','🎈','💜','🧡','💚','💛','☕','📻','🎧','🍕','🍩','⭐','🌟','🙏','😮','🤝',
    '💫','🌈','🚀','🎤'
  ]::text[];
$$;

-- ---------------------------------------------------------------------
-- 4) تریگرها (اعتبارسنجی و مقادیر پیش‌فرض)
-- ---------------------------------------------------------------------

-- پیام‌ها: تاریخ، انقضای متناسب با نوع، conversation_id و مسیر فایل
create or replace function public.messages_set_defaults()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  new.created_at := now();
  new.conversation_id := new.room_id;          -- گروهی

  if new.type = 'image' then
    new.expires_at := new.created_at + interval '2 days';   -- عکس: ۴۸ ساعت
  elsif new.type = 'voice' then
    new.expires_at := new.created_at + interval '1 day';    -- صدا: ۲۴ ساعت
  else
    new.expires_at := null;                                  -- متن: دائمی
  end if;

  if auth.uid() is not null and new.sender_id <> auth.uid() then
    raise exception 'sender_id must equal the authenticated user' using errcode = '42501';
  end if;

  if new.media_path is not null and split_part(new.media_path, '/', 1) <> new.room_id::text then
    raise exception 'media_path must be inside the room folder' using errcode = '22023';
  end if;

  if new.type = 'voice' and new.duration_sec is not null and new.duration_sec > 60 then
    raise exception 'voice message too long (max 60s)' using errcode = '22023';
  end if;

  return new;
end;
$$;

-- اعتبارسنجی شکل واکنش‌ها هنگام درج
create or replace function public.messages_validate_reactions()
returns trigger
language plpgsql
set search_path = public
as $$
declare
  v_key text;
  v_arr jsonb;
begin
  if jsonb_typeof(new.reactions) <> 'object' then
    raise exception 'reactions must be a json object' using errcode = '22023';
  end if;
  for v_key in select jsonb_object_keys(new.reactions) loop
    if not (v_key = any (public.reaction_palette())) then
      raise exception 'emoji not allowed: %', v_key using errcode = '22023';
    end if;
    v_arr := new.reactions -> v_key;
    if jsonb_typeof(v_arr) <> 'array' or jsonb_array_length(v_arr) > 64 then
      raise exception 'invalid reaction list for %', v_key using errcode = '22023';
    end if;
  end loop;
  return new;
end;
$$;

-- محتوای پیام پس از درج تغییرناپذیر است (فقط reactions از طریق RPC عوض می‌شود)
create or replace function public.messages_guard_update()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.id <> old.id
     or new.room_id <> old.room_id
     or new.conversation_id <> old.conversation_id
     or new.sender_id <> old.sender_id
     or new.type <> old.type
     or new.text_content is distinct from old.text_content
     or new.media_path is distinct from old.media_path
     or new.created_at <> old.created_at
     or new.expires_at is distinct from old.expires_at then
    raise exception 'message content is immutable' using errcode = '42501';
  end if;
  return new;
end;
$$;

-- اتاق: فیلدهای ثابت قابل تغییر نیستند
create or replace function public.rooms_guard()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.id <> old.id
     or new.owner_id <> old.owner_id
     or new.room_type <> old.room_type
     or new.created_at <> old.created_at then
    raise exception 'immutable room fields cannot be changed' using errcode = '42501';
  end if;
  new.updated_at := now();
  new.name := btrim(new.name);
  return new;
end;
$$;

-- عضویت: جابه‌جایی ممنوع، تغییر نقش/وضعیت/رمز فقط مدیر یا سرویس، حذف مالک ممنوع.
-- استثناها: (۱) خود عضو می‌تواند رکورد pending/rejected/removed خود را دوباره به pending
-- برگرداند (request_join_room)؛ (۲) بعد از تأیید درست رمز، verify_member_pin می‌تواند
-- user_id را به دستگاه جدید منتقل کند (پرچم تراکنشی app.pin_verified).
create or replace function public.room_members_guard()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if tg_op = 'UPDATE' then
    if new.room_id <> old.room_id
       or (new.user_id <> old.user_id and coalesce(current_setting('app.pin_verified', true), '') <> '1') then
      raise exception 'membership cannot be moved to another user/room' using errcode = '42501';
    end if;

    if auth.uid() is not null and not public.is_room_admin(old.room_id) then
      if new.role <> old.role or new.joined_at <> old.joined_at then
        raise exception 'role/joined_at change is not allowed' using errcode = '42501';
      end if;
      if old.status in ('pending', 'rejected', 'removed') then
        if new.status <> 'pending' then
          raise exception 'status change is not allowed' using errcode = '42501';
        end if;
      elsif old.status = 'approved' then
        if new.status <> 'approved' or new.username <> old.username
           or new.pin_hash is distinct from old.pin_hash then
          raise exception 'status/username/pin change requires an admin' using errcode = '42501';
        end if;
      else
        raise exception 'update is not allowed' using errcode = '42501';
      end if;
    end if;

    new.display_name := btrim(new.display_name);
    new.username := lower(btrim(new.username));
    return new;
  elsif tg_op = 'DELETE' then
    if old.role = 'owner' then
      raise exception 'the owner cannot be removed' using errcode = '42501';
    end if;
    return old;
  end if;
  return new;
end;
$$;

-- push_subscriptions: به‌روزرسانی updated_at
create or replace function public.push_subscriptions_touch()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists messages_set_defaults_trg on public.messages;
create trigger messages_set_defaults_trg
  before insert on public.messages
  for each row execute function public.messages_set_defaults();

drop trigger if exists messages_validate_reactions_trg on public.messages;
create trigger messages_validate_reactions_trg
  before insert or update on public.messages
  for each row execute function public.messages_validate_reactions();

drop trigger if exists messages_guard_update_trg on public.messages;
create trigger messages_guard_update_trg
  before update on public.messages
  for each row execute function public.messages_guard_update();

drop trigger if exists rooms_guard_trg on public.rooms;
create trigger rooms_guard_trg
  before update on public.rooms
  for each row execute function public.rooms_guard();

drop trigger if exists room_members_guard_trg on public.room_members;
create trigger room_members_guard_trg
  before update or delete on public.room_members
  for each row execute function public.room_members_guard();

drop trigger if exists push_subscriptions_touch_trg on public.push_subscriptions;
create trigger push_subscriptions_touch_trg
  before update on public.push_subscriptions
  for each row execute function public.push_subscriptions_touch();

-- ---------------------------------------------------------------------
-- 5) RPCهای امن (security definer) — نوشتن فقط از این مسیرها انجام می‌شود
-- ---------------------------------------------------------------------

-- پاک‌سازی امضای قدیمی v1 (در صورت ارتقا از v1)
drop function if exists public.join_room_by_invite(text, text, text, text);
drop function if exists public.create_group_room(text, text, text, text, text);

-- ساخت گروه جدید + عضویت مالک (اتمیک)
-- p_pin = قفل PIN اختیاری اتاق (۴ تا ۸ رقم)؛ p_member_pin = رمز شخصی اختیاری مالک (۴ تا ۶ رقم)
create or replace function public.create_group_room(
  p_name text,
  p_invite_code text,
  p_pin text default null,
  p_display_name text default 'عضو',
  p_username text default 'owner',
  p_avatar_svg_id text default 'beanie',
  p_member_pin text default null
)
returns uuid
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_uid  uuid := auth.uid();
  v_code text := upper(btrim(coalesce(p_invite_code, '')));
  v_uname text := lower(btrim(coalesce(p_username, 'owner')));
  v_room uuid;
begin
  if v_uid is null then
    raise exception 'not authenticated' using errcode = '28000';
  end if;
  if v_code !~ '^[A-Z0-9]{6,12}$' then
    raise exception 'invite code must be 6-12 chars A-Z/0-9' using errcode = '22023';
  end if;
  if p_pin is not null and p_pin !~ '^[0-9]{4,8}$' then
    raise exception 'room pin must be 4-8 digits' using errcode = '22023';
  end if;
  if p_member_pin is not null and p_member_pin !~ '^[0-9]{4,6}$' then
    raise exception 'personal pin must be 4-6 digits' using errcode = '22023';
  end if;
  if v_uname !~ '^[a-z0-9_.]{3,20}$' then
    raise exception 'username must be 3-20 chars of a-z, 0-9, underscore or dot' using errcode = '22023';
  end if;
  if p_name is null or char_length(btrim(p_name)) not between 1 and 80 then
    raise exception 'invalid room name' using errcode = '22023';
  end if;
  if p_display_name is null or char_length(btrim(p_display_name)) not between 1 and 40 then
    raise exception 'invalid display name' using errcode = '22023';
  end if;
  if p_avatar_svg_id is not null and p_avatar_svg_id not in ('curly','beanie','dj','bun','shades','mustache','cap','headband') then
    raise exception 'invalid avatar id' using errcode = '22023';
  end if;
  if exists (select 1 from public.rooms r where r.invite_code_hash = public.hash_invite_code(v_code)) then
    raise exception 'invite code already in use' using errcode = '23505';
  end if;
  if (select count(*) from public.room_members m where m.user_id = v_uid) >= 20 then
    raise exception 'room limit reached for this user' using errcode = '54000';
  end if;

  insert into public.rooms (name, room_type, invite_code_hash, pin_hash, join_locked, owner_id, settings)
  values (
    btrim(p_name), 'group', public.hash_invite_code(v_code),
    case when p_pin is null then null
         else extensions.crypt(p_pin, extensions.gen_salt('bf', 10)) end,
    false,
    v_uid,
    jsonb_build_object(
      'photo_ttl_hours', 48,
      'voice_ttl_hours', 24,
      'allow_photos', true,
      'allow_voice', true,
      'dm_enabled', false
    )
  )
  returning id into v_room;

  insert into public.room_members
    (room_id, user_id, display_name, username, avatar_svg_id, role, status, approved_at, pin_hash)
  values
    (v_room, v_uid, btrim(p_display_name), v_uname, p_avatar_svg_id, 'owner', 'approved', now(),
     case when p_member_pin is null then null
          else extensions.crypt(p_member_pin, extensions.gen_salt('bf', 10)) end);

  return v_room;
end;
$$;

-- درخواست عضویت با لینک دعوت فعال (v2): بدون ایمیل/تلفن — @username یکتا + رمز شخصی
-- خروجی: id رکورد room_members (وضعیت pending). تا تأیید ادمین هیچ دسترسی‌ای ندارد.
create or replace function public.request_join_room(
  p_invite_code text,
  p_username text,
  p_display_name text,
  p_pin text,
  p_avatar_svg_id text default null
)
returns uuid
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_uid      uuid := auth.uid();
  v_room     public.rooms%rowtype;
  v_uname    text := lower(btrim(coalesce(p_username, '')));
  v_existing public.room_members%rowtype;
  v_count    integer;
  v_member_id uuid;
begin
  if v_uid is null then
    raise exception 'not authenticated' using errcode = '28000';
  end if;
  if p_display_name is null or char_length(btrim(p_display_name)) not between 1 and 40 then
    raise exception 'invalid display name' using errcode = '22023';
  end if;
  if v_uname !~ '^[a-z0-9_.]{3,20}$' then
    raise exception 'username must be 3-20 chars of a-z, 0-9, underscore or dot' using errcode = '22023';
  end if;
  if p_pin is null or p_pin !~ '^[0-9]{4,6}$' then
    raise exception 'pin must be 4-6 digits' using errcode = '22023';
  end if;
  if p_avatar_svg_id is not null and p_avatar_svg_id not in ('curly','beanie','dj','bun','shades','mustache','cap','headband') then
    raise exception 'invalid avatar id' using errcode = '22023';
  end if;

  select * into v_room
    from public.rooms
   where invite_code_hash = public.hash_invite_code(p_invite_code)
     and room_type = 'group'
   limit 1;
  if not found then
    raise exception 'invite link is expired or invalid' using errcode = 'P0002';
  end if;
  if v_room.join_locked then
    raise exception 'new joins are locked by admin' using errcode = '55000';
  end if;

  -- نام کاربری یکتا در کل اتاق (حتی اعضای rejected/removed هم نامشان رزرو می‌ماند)
  select * into v_existing
    from public.room_members
   where room_id = v_room.id and lower(username) = v_uname
   limit 1;
  if found and (v_existing.user_id <> v_uid or v_existing.status = 'approved') then
    raise exception 'username already taken' using errcode = '23505';
  end if;

  -- اگر همین کاربر از قبل رکورد pending/rejected/removed در اتاق دارد، همان را به‌روز کن
  select * into v_existing
    from public.room_members
   where room_id = v_room.id and user_id = v_uid
   limit 1;
  if found then
    if v_existing.status = 'approved' then
      raise exception 'already a member of this room' using errcode = '23505';
    end if;
    update public.room_members
       set display_name = btrim(p_display_name),
           username = v_uname,
           avatar_svg_id = p_avatar_svg_id,
           avatar_url = case when p_avatar_svg_id is null then avatar_url else null end,
           pin_hash = extensions.crypt(p_pin, extensions.gen_salt('bf', 10)),
           failed_pin_attempts = 0,
           pin_locked_until = null,
           status = 'pending',
           requested_at = now()
     where id = v_existing.id
     returning id into v_member_id;
    return v_member_id;
  end if;

  select count(*) into v_count
    from public.room_members
   where room_id = v_room.id and status = 'approved';
  if v_count >= v_room.max_members then
    raise exception 'room is full' using errcode = '54000';
  end if;
  if (select count(*) from public.room_members where user_id = v_uid and status in ('pending','approved')) >= 20 then
    raise exception 'room limit reached for this user' using errcode = '54000';
  end if;

  insert into public.room_members
    (room_id, user_id, display_name, username, avatar_svg_id, role, status, pin_hash)
  values
    (v_room.id, v_uid, btrim(p_display_name), v_uname, p_avatar_svg_id, 'member', 'pending',
     extensions.crypt(p_pin, extensions.gen_salt('bf', 10)))
  returning id into v_member_id;

  return v_member_id;
end;
$$;

-- ورود با @username + رمز شخصی (v2)
-- تلاش اشتباه شمرده می‌شود؛ بعد از ۵ تلاش اشتباه، ورود ۶۰ ثانیه قفل می‌شود
-- (failed_pin_attempts + pin_locked_until). خروجی jsonb:
--   { ok, reason?, retry_after_seconds?, attempts_left?, member_id?, status?, role?, ... }
create or replace function public.verify_member_pin(
  p_room_id uuid,
  p_username text,
  p_pin text
)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_uid      uuid := auth.uid();
  v_uname    text := regexp_replace(lower(btrim(coalesce(p_username, ''))), '^@+', '');
  v_member   public.room_members%rowtype;
  v_attempts integer;
  v_left     integer;
  v_retry    integer;
  v_other    uuid;
begin
  if v_uid is null then
    raise exception 'not authenticated' using errcode = '28000';
  end if;
  if p_pin is null or p_pin !~ '^[0-9]{4,6}$' then
    raise exception 'pin must be 4-6 digits' using errcode = '22023';
  end if;

  select * into v_member
    from public.room_members
   where room_id = p_room_id and lower(username) = v_uname
   for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'not_found');
  end if;

  if v_member.pin_locked_until is not null then
    v_retry := ceil(extract(epoch from (v_member.pin_locked_until - now())))::integer;
    if v_retry > 0 then
      return jsonb_build_object('ok', false, 'reason', 'locked', 'retry_after_seconds', v_retry);
    end if;
    update public.room_members
       set pin_locked_until = null, failed_pin_attempts = 0
     where id = v_member.id;
  end if;

  if v_member.pin_hash is null then
    return jsonb_build_object('ok', false, 'reason', 'no_pin');
  end if;

  if extensions.crypt(p_pin, v_member.pin_hash) <> v_member.pin_hash then
    v_attempts := coalesce(v_member.failed_pin_attempts, 0) + 1;
    if v_attempts >= 5 then
      update public.room_members
         set failed_pin_attempts = 0,
             pin_locked_until = now() + interval '60 seconds'
       where id = v_member.id;
      return jsonb_build_object('ok', false, 'reason', 'locked', 'retry_after_seconds', 60);
    end if;
    update public.room_members
       set failed_pin_attempts = v_attempts
     where id = v_member.id;
    v_left := 5 - v_attempts;
    return jsonb_build_object('ok', false, 'reason', 'wrong_pin', 'attempts_left', v_left);
  end if;

  -- رمز درست است
  if v_member.status = 'approved' and v_member.user_id <> v_uid then
    -- انتقال عضویت تأییدشده به دستگاه/نشست فعلی (بدون ایمیل/تلفن)
    select id into v_other
      from public.room_members
     where room_id = p_room_id and user_id = v_uid and id <> v_member.id
     limit 1;
    if v_other is not null then
      delete from public.room_members
       where id = v_other and status in ('pending', 'rejected', 'removed');
    end if;
    if exists (select 1 from public.room_members where room_id = p_room_id and user_id = v_uid and id <> v_member.id) then
      return jsonb_build_object('ok', false, 'reason', 'duplicate_membership');
    end if;
    perform set_config('app.pin_verified', '1', true);
    update public.room_members set user_id = v_uid where id = v_member.id;
    v_member.user_id := v_uid;
  end if;

  update public.room_members
     set failed_pin_attempts = 0,
         pin_locked_until = null,
         last_seen_at = now()
   where id = v_member.id;

  return jsonb_build_object(
    'ok', true,
    'member_id', v_member.id,
    'user_id', v_uid,
    'status', v_member.status::text,
    'role', v_member.role::text,
    'display_name', v_member.display_name,
    'username', v_member.username,
    'avatar_svg_id', v_member.avatar_svg_id,
    'avatar_url', v_member.avatar_url
  );
end;
$$;

-- تأیید درخواست عضویت (فقط ادمین/مالک تأییدشدهٔ همان اتاق)
create or replace function public.admin_approve_member(p_member_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_member public.room_members%rowtype;
  v_room   public.rooms%rowtype;
  v_count  integer;
begin
  if auth.uid() is null then
    raise exception 'not authenticated' using errcode = '28000';
  end if;
  select * into v_member from public.room_members where id = p_member_id for update;
  if not found then
    raise exception 'member not found' using errcode = 'P0002';
  end if;
  if not public.is_room_admin(v_member.room_id) then
    raise exception 'only room admins can approve members' using errcode = '42501';
  end if;
  if v_member.status <> 'pending' then
    raise exception 'only pending requests can be approved' using errcode = '22023';
  end if;
  select * into v_room from public.rooms where id = v_member.room_id;
  select count(*) into v_count from public.room_members where room_id = v_member.room_id and status = 'approved';
  if v_count >= v_room.max_members then
    raise exception 'room is full' using errcode = '54000';
  end if;
  update public.room_members
     set status = 'approved', approved_at = now(), joined_at = now()
   where id = p_member_id;
end;
$$;

-- رد درخواست عضویت (فقط ادمین/مالک)
create or replace function public.admin_reject_member(p_member_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_member public.room_members%rowtype;
begin
  if auth.uid() is null then
    raise exception 'not authenticated' using errcode = '28000';
  end if;
  select * into v_member from public.room_members where id = p_member_id for update;
  if not found then
    raise exception 'member not found' using errcode = 'P0002';
  end if;
  if not public.is_room_admin(v_member.room_id) then
    raise exception 'only room admins can reject members' using errcode = '42501';
  end if;
  if v_member.status <> 'pending' then
    raise exception 'only pending requests can be rejected' using errcode = '22023';
  end if;
  update public.room_members set status = 'rejected' where id = p_member_id;
  delete from public.push_subscriptions where member_id = p_member_id;
end;
$$;

-- تغییر رمز شخصی یک عضو توسط ادمین (فقط هش bcrypt ذخیره می‌شود؛ قفل/شمارنده صفر می‌شود)
create or replace function public.admin_reset_member_pin(p_member_id uuid, p_new_pin text)
returns void
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_member public.room_members%rowtype;
begin
  if auth.uid() is null then
    raise exception 'not authenticated' using errcode = '28000';
  end if;
  if p_new_pin is null or p_new_pin !~ '^[0-9]{4,6}$' then
    raise exception 'pin must be 4-6 digits' using errcode = '22023';
  end if;
  select * into v_member from public.room_members where id = p_member_id for update;
  if not found then
    raise exception 'member not found' using errcode = 'P0002';
  end if;
  if not public.is_room_admin(v_member.room_id) then
    raise exception 'only room admins can reset member pins' using errcode = '42501';
  end if;
  if v_member.role = 'owner' and v_member.user_id <> auth.uid() then
    raise exception 'only the owner can reset the owner pin' using errcode = '42501';
  end if;
  update public.room_members
     set pin_hash = extensions.crypt(p_new_pin, extensions.gen_salt('bf', 10)),
         failed_pin_attempts = 0,
         pin_locked_until = null,
         pin_updated_at = now()
   where id = p_member_id;
end;
$$;

-- حذف عضو از گروه توسط ادمین (وضعیت removed؛ مالک حذف نمی‌شود؛ اشتراک‌های push پاک می‌شوند)
create or replace function public.admin_remove_member(p_member_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_member public.room_members%rowtype;
begin
  if auth.uid() is null then
    raise exception 'not authenticated' using errcode = '28000';
  end if;
  select * into v_member from public.room_members where id = p_member_id for update;
  if not found then
    raise exception 'member not found' using errcode = 'P0002';
  end if;
  if not public.is_room_admin(v_member.room_id) then
    raise exception 'only room admins can remove members' using errcode = '42501';
  end if;
  if v_member.role = 'owner' then
    raise exception 'the owner cannot be removed' using errcode = '42501';
  end if;
  update public.room_members set status = 'removed' where id = p_member_id;
  delete from public.push_subscriptions where member_id = p_member_id;
end;
$$;

-- قفل/بازکردن عضویت جدید (فقط ادمین/مالک)
create or replace function public.admin_toggle_join_lock(p_room_id uuid, p_locked boolean)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_locked boolean := coalesce(p_locked, false);
begin
  if auth.uid() is null then
    raise exception 'not authenticated' using errcode = '28000';
  end if;
  if not public.is_room_admin(p_room_id) then
    raise exception 'only room admins can toggle join lock' using errcode = '42501';
  end if;
  update public.rooms
     set join_locked = v_locked,
         updated_at = now()
   where id = p_room_id;
  return v_locked;
end;
$$;

-- چرخاندن کد دعوت (فقط مالک/مدیر اتاق) — لینک قبلی فوراً باطل می‌شود
create or replace function public.rotate_invite_code(p_room_id uuid, p_new_code text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_code text := upper(btrim(coalesce(p_new_code, '')));
begin
  if auth.uid() is null then
    raise exception 'not authenticated' using errcode = '28000';
  end if;
  if not public.is_room_admin(p_room_id) then
    raise exception 'only room admins can rotate the invite code' using errcode = '42501';
  end if;
  if v_code !~ '^[A-Z0-9]{6,12}$' then
    raise exception 'invite code must be 6-12 chars A-Z/0-9' using errcode = '22023';
  end if;
  if exists (select 1 from public.rooms r where r.invite_code_hash = public.hash_invite_code(v_code) and r.id <> p_room_id) then
    raise exception 'invite code already in use' using errcode = '23505';
  end if;
  update public.rooms
     set invite_code_hash = public.hash_invite_code(v_code),
         invite_rotated_at = now(),
         updated_at = now()
   where id = p_room_id;
end;
$$;

-- افزودن/برداشتن واکنش (فقط عضو تأییدشدهٔ همان اتاق؛ فقط ایموجی‌های پالت)
-- خروجی: شیء reactions جدید
create or replace function public.toggle_reaction(p_message_id uuid, p_emoji text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_msg public.messages%rowtype;
  v_arr jsonb;
  v_out jsonb;
  v_key text;
begin
  if v_uid is null then
    raise exception 'not authenticated' using errcode = '28000';
  end if;
  select * into v_msg from public.messages where id = p_message_id for update;
  if not found then
    raise exception 'message not found' using errcode = 'P0002';
  end if;
  if not public.is_room_member(v_msg.room_id) then
    raise exception 'not a room member' using errcode = '42501';
  end if;
  if v_msg.expires_at is not null and v_msg.expires_at <= now() then
    raise exception 'message has expired' using errcode = '22023';
  end if;
  if p_emoji is null or length(p_emoji) > 8 or not (p_emoji = any (public.reaction_palette())) then
    raise exception 'emoji not allowed' using errcode = '22023';
  end if;

  v_arr := coalesce(v_msg.reactions -> p_emoji, '[]'::jsonb);
  if v_arr ? v_uid::text then
    v_arr := v_arr - v_uid::text;               -- برداشتن واکنش من
  else
    if jsonb_array_length(v_arr) >= 64 then
      raise exception 'too many reactions' using errcode = '54000';
    end if;
    v_arr := v_arr || to_jsonb(v_uid::text);     -- افزودن واکنش من
  end if;

  select coalesce(jsonb_object_agg(key, value), '{}'::jsonb)
    into v_out
    from jsonb_each(v_msg.reactions)
   where key <> p_emoji;

  if jsonb_array_length(v_arr) > 0 then
    v_out := v_out || jsonb_build_object(p_emoji, v_arr);
  end if;

  update public.messages set reactions = v_out where id = p_message_id;
  return v_out;
end;
$$;

-- پاک‌سازی ردیف‌های منقضی (عکس‌های قدیمی‌تر از ۲ روز، صداهای قدیمی‌تر از ۱ روز)
-- فقط سرویس/کرون (postgres / service_role) می‌تواند صدا بزند.
create or replace function public.cleanup_expired_messages()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_count integer;
begin
  with gone as (
    delete from public.messages
     where expires_at is not null
       and expires_at <= now()
     returning 1
  )
  select count(*) into v_count from gone;
  return v_count;
end;
$$;

-- ---------------------------------------------------------------------
-- 6) امنیت سطح ردیف (RLS) — anon هیچ دسترسی‌ای ندارد
--    v2: pending هیچ دسترسی‌ای به messages/media ندارد (همه از is_room_member
--    استفاده می‌کنند که فقط status='approved' را true برمی‌گرداند).
-- ---------------------------------------------------------------------
alter table public.rooms              enable row level security;
alter table public.room_members       enable row level security;
alter table public.messages           enable row level security;
alter table public.push_subscriptions enable row level security;

-- ---- rooms ----
drop policy if exists rooms_select_members on public.rooms;
create policy rooms_select_members on public.rooms
  for select to authenticated
  using (public.is_room_member(id));

-- نوشتن روی rooms فقط از طریق RPCهای security definer (درست/نقش/تنظیمات)
drop policy if exists rooms_update_admins on public.rooms;
drop policy if exists rooms_delete_owner on public.rooms;

-- ---- room_members ----
-- اعضای تأییدشده اعضای تأییدشده را می‌بینند؛ ادمین درخواست‌های pending را هم می‌بیند؛
-- هر کاربر فقط رکورد خودش را می‌بیند (حتی وقتی pending است).
drop policy if exists room_members_select_members on public.room_members;
create policy room_members_select_members on public.room_members
  for select to authenticated
  using (
    (public.is_room_member(room_id) and status = 'approved')
    or public.is_room_admin(room_id)
    or user_id = auth.uid()
  );

-- INSERT/UPDATE/DELETE مستقیم وجود ندارد؛ همه از RPCها
drop policy if exists room_members_update_self on public.room_members;
drop policy if exists room_members_delete_self_or_admin on public.room_members;

-- ---- messages ----
drop policy if exists messages_select_members on public.messages;
create policy messages_select_members on public.messages
  for select to authenticated
  using (
    public.is_room_member(room_id)
    and (expires_at is null or expires_at > now())
  );

drop policy if exists messages_insert_members on public.messages;
create policy messages_insert_members on public.messages
  for insert to authenticated
  with check (
    public.is_room_member(room_id)
    and sender_id = auth.uid()
    and conversation_id = room_id
    and (
      (type = 'text'  and char_length(coalesce(text_content, '')) between 1 and 2000)
      or (type = 'image' and media_mime in ('image/webp', 'image/jpeg') and media_size_bytes <= 5242880)
      or (type = 'voice' and media_mime in ('audio/webm', 'audio/mp4', 'audio/ogg') and media_size_bytes <= 262144 and duration_sec <= 60)
    )
  );

-- UPDATE مستقیم وجود ندارد؛ واکنش‌ها فقط با RPC toggle_reaction

drop policy if exists messages_delete_sender_or_admin on public.messages;
create policy messages_delete_sender_or_admin on public.messages
  for delete to authenticated
  using (
    (sender_id = auth.uid() and public.is_room_member(room_id))
    or public.is_room_admin(room_id)
  );

-- ---- push_subscriptions ----
drop policy if exists push_subscriptions_select_own on public.push_subscriptions;
create policy push_subscriptions_select_own on public.push_subscriptions
  for select to authenticated
  using (public.is_own_approved_member(member_id));

drop policy if exists push_subscriptions_insert_own on public.push_subscriptions;
create policy push_subscriptions_insert_own on public.push_subscriptions
  for insert to authenticated
  with check (public.is_own_approved_member(member_id));

drop policy if exists push_subscriptions_update_own on public.push_subscriptions;
create policy push_subscriptions_update_own on public.push_subscriptions
  for update to authenticated
  using (public.is_own_approved_member(member_id))
  with check (public.is_own_approved_member(member_id));

drop policy if exists push_subscriptions_delete_own on public.push_subscriptions;
create policy push_subscriptions_delete_own on public.push_subscriptions
  for delete to authenticated
  using (public.is_own_approved_member(member_id));

-- ---- مجوزها ----
revoke all on table public.rooms, public.room_members, public.messages, public.push_subscriptions from anon, public;
-- rooms/room_members فقط خواندنی‌اند؛ همهٔ تغییرات از RPC
grant select on table public.rooms, public.room_members to authenticated;
-- messages: خواندن + درج (RLS approved-only) + حذف؛ بدون UPDATE مستقیم
grant select, insert, delete on table public.messages to authenticated;
grant select, insert, update, delete on table public.push_subscriptions to authenticated;

revoke all on function public.is_room_member(uuid) from public, anon;
revoke all on function public.is_room_admin(uuid) from public, anon;
revoke all on function public.is_own_approved_member(uuid) from public, anon;
revoke all on function public.try_uuid(text) from public, anon;
revoke all on function public.reaction_palette() from public, anon;
revoke all on function public.hash_invite_code(text) from public, anon, authenticated;
revoke all on function public.create_group_room(text, text, text, text, text, text, text) from public, anon;
revoke all on function public.request_join_room(text, text, text, text, text) from public, anon;
revoke all on function public.verify_member_pin(uuid, text, text) from public, anon;
revoke all on function public.admin_approve_member(uuid) from public, anon;
revoke all on function public.admin_reject_member(uuid) from public, anon;
revoke all on function public.admin_reset_member_pin(uuid, text) from public, anon;
revoke all on function public.admin_remove_member(uuid) from public, anon;
revoke all on function public.admin_toggle_join_lock(uuid, boolean) from public, anon;
revoke all on function public.rotate_invite_code(uuid, text) from public, anon;
revoke all on function public.toggle_reaction(uuid, text) from public, anon;
revoke all on function public.cleanup_expired_messages() from public, anon, authenticated;

grant execute on function public.is_room_member(uuid) to authenticated;
grant execute on function public.is_room_admin(uuid) to authenticated;
grant execute on function public.is_own_approved_member(uuid) to authenticated;
grant execute on function public.try_uuid(text) to authenticated;
grant execute on function public.reaction_palette() to authenticated;
grant execute on function public.create_group_room(text, text, text, text, text, text, text) to authenticated;
grant execute on function public.request_join_room(text, text, text, text, text) to authenticated;
grant execute on function public.verify_member_pin(uuid, text, text) to authenticated;
grant execute on function public.admin_approve_member(uuid) to authenticated;
grant execute on function public.admin_reject_member(uuid) to authenticated;
grant execute on function public.admin_reset_member_pin(uuid, text) to authenticated;
grant execute on function public.admin_remove_member(uuid) to authenticated;
grant execute on function public.admin_toggle_join_lock(uuid, boolean) to authenticated;
grant execute on function public.rotate_invite_code(uuid, text) to authenticated;
grant execute on function public.toggle_reaction(uuid, text) to authenticated;

-- ---------------------------------------------------------------------
-- 7) Storage — باکت خصوصی «media» (فایل‌ها هرگز عمومی نیستند)
--    مسیر: {room_id}/img/{file}.webp  |  {room_id}/voice/{file}.webm
--    v2: is_room_member فقط status='approved' را true می‌کند؛ پس pending
--    هیچ فایلی را نمی‌بیند و نمی‌تواند آپلود کند.
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('media', 'media', false, 5242880,
        array['image/webp', 'image/jpeg', 'audio/webm', 'audio/mp4', 'audio/ogg'])
on conflict (id) do update
  set public = false,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

-- خواندن: فقط اعضای تأییدشدهٔ همان اتاق؛ عکس فقط تا ۴۸ ساعت، صدا فقط تا ۲۴ ساعت
drop policy if exists media_read_room_members on storage.objects;
create policy media_read_room_members on storage.objects
  for select to authenticated
  using (
    bucket_id = 'media'
    and (storage.foldername(name))[2] in ('img', 'voice')
    and public.is_room_member(public.try_uuid((storage.foldername(name))[1]))
    and (
      ((storage.foldername(name))[2] = 'img'   and created_at > now() - interval '2 days')
      or
      ((storage.foldername(name))[2] = 'voice' and created_at > now() - interval '1 day')
    )
  );

-- آپلود: فقط داخل پوشهٔ اتاقی که کاربر عضو تأییدشدهٔ آن است (و نه بیشتر از ۵ مگابایت)
drop policy if exists media_insert_room_members on storage.objects;
create policy media_insert_room_members on storage.objects
  for insert to authenticated
  with check (
    bucket_id = 'media'
    and (storage.foldername(name))[2] in ('img', 'voice')
    and public.is_room_member(public.try_uuid((storage.foldername(name))[1]))
  );

-- حذف دستی: فقط مدیر/مالک تأییدشدهٔ اتاق (پاک‌سازی خودکار با service_role انجام می‌شود)
drop policy if exists media_delete_room_admins on storage.objects;
create policy media_delete_room_admins on storage.objects
  for delete to authenticated
  using (
    bucket_id = 'media'
    and public.is_room_admin(public.try_uuid((storage.foldername(name))[1]))
  );
-- هیچ policy برای UPDATE نیست: فایل‌های رسانه تغییرناپذیرند.

-- ---------------------------------------------------------------------
-- 8) پاک‌سازی خودکار (pg_cron)
--    یک بار در داشبورد Supabase: Database > Extensions > pg_cron و pg_net را فعال کنید.
-- ---------------------------------------------------------------------
do $$ begin
  execute 'create extension if not exists pg_cron with schema pg_catalog';
exception when others then
  raise notice 'pg_cron را از داشبورد Supabase (Database > Extensions) فعال کنید: %', sqlerrm;
end $$;

-- حذف ردیف‌های منقضی هر ۱۵ دقیقه (عکس > ۴۸ ساعت، صدا > ۲۴ ساعت)
select cron.schedule(
  'cleanup-expired-messages',
  '*/15 * * * *',
  $$ select public.cleanup_expired_messages(); $$
);

-- پاک‌سازی فایل‌های Storage منقضی: Edge Function «cleanup-expired-media» را دیپلوی کنید
-- (کد نمونه در supabase/README.md) و سپس این job را فعال کنید. دو راز را در Vault بگذارید:
--   select vault.create_secret('https://<PROJECT_REF>.supabase.co', 'project_url');
--   select vault.create_secret('<SERVICE_ROLE_KEY>', 'service_role_key');
--
-- select cron.schedule(
--   'cleanup-expired-media',
--   '*/30 * * * *',
--   $$
--     select net.http_post(
--       url := (select decrypted_secret from vault.decrypted_secrets where name = 'project_url')
--              || '/functions/v1/cleanup-expired-media',
--       headers := jsonb_build_object(
--         'Content-Type', 'application/json',
--         'Authorization', 'Bearer ' || (select decrypted_secret from vault.decrypted_secrets where name = 'service_role_key')
--       ),
--       body := '{}'::jsonb,
--       timeout_milliseconds := 60000
--     );
--   $$
-- );

-- ---------------------------------------------------------------------
-- 9) Realtime (اختیاری — برای همگام‌سازی زندهٔ پیام‌ها)
--    در داشبورد: Database > Publications > supabase_realtime → جدول messages را اضافه کنید
--    یا یک بار این را اجرا کنید:
-- ---------------------------------------------------------------------
-- do $$ begin
--   alter publication supabase_realtime add table public.messages;
-- exception when duplicate_object then null; when others then null; end $$;
