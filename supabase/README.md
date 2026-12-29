# 🗄️ بک‌اند Supabase برای «واکی تاکی فان تایم» (v2)

این پوشه یک **پروژهٔ Supabase جدید، جداگانه و رایگان** را آماده می‌کند.
⚠️ **هرگز روی پروژهٔ `personal-accounting` یا هیچ پروژهٔ دیگری اجرا نشود.**

نسخهٔ ۲ عضویت را عوض کرده: **بدون ایمیل و بدون شماره تلفن** — هر عضو با **`@username` یکتا + «نام نمایشی» + رمز شخصی ۴ تا ۶ رقمی** درخواست عضویت می‌دهد، ادمین تأیید/رد می‌کند و تا تأیید، هیچ دسترسی‌ای به پیام‌ها/عکس‌ها/صداها ندارد.

## راه‌اندازی (مرحله‌به‌مرحله)

1. **پروژهٔ جدید بسازید** — dashboard.supabase.com → New project (منطقهٔ نزدیک به کاربران، مثلاً Frankfurt یا Singapore؛ یک رمز قوی برای دیتابیس).
2. **Schema را اجرا کنید** — SQL Editor → محتوای `schema.sql` را کامل کپی و Run کنید (idempotent نوشته شده؛ اجرای دوباره خطا نمی‌دهد).
3. **ثبت‌نام باز با ایمیل/تلفن را خاموش کنید** — Authentication → Sign In / Providers → Email → **Allow new users to sign up = OFF**.
   چون ورود با پیامک/ایمیل نداریم، در بخش Authentication → Sign In / Providers → **Anonymous sign-ins** را روشن کنید (هر دستگاه یک `auth.uid()` پایدار می‌گیرد؛ هویت واقعی عضو همان `@username` + رمز شخصی است). حتماً **rate limit** و اگر امکانش هست **CAPTCHA** را هم روشن کنید.
4. **Storage** — اسکیما خودش باکت **خصوصی** `media` (سقف ۵MB، MIMEهای مجاز WebP/JPEG/WebM/MP4/OGG) را می‌سازد و سیاست‌های دسترسی را می‌گذارد:
   - مسیر فایل: `{room_id}/img/{file}.webp` برای عکس و `{room_id}/voice/{file}.webm` برای صدا.
   - خواندن/آپلود فقط برای **اعضای `status='approved'`** همان اتاق؛ عکس فقط تا ۲ روز و صدا فقط تا ۱ روز (حتی قبل از پاک‌سازی فیزیکی، سیاست SELECT مانع خواندن فایل منقضی می‌شود). **عضو `pending` حتی یک فایل هم نمی‌بیند.**
   - حذف دستی فقط مدیر/مالک؛ UPDATE هیچ سیاستی ندارد (فایل تغییرناپذیر).
5. **pg_cron** — Database → Extensions → `pg_cron` (و برای job فایل‌ها `pg_net`) را روشن کنید.
   job `cleanup-expired-messages` هر ۱۵ دقیقه ردیف‌های `expires_at <= now()` را حذف می‌کند.
6. **پاک‌سازی فایل‌های Storage (اختیاری ولی توصیه‌شده)** — Edge Function بسازید:
   `supabase functions new cleanup-expired-media` و کد زیر را در `supabase/functions/cleanup-expired-media/index.ts` بگذارید، سپس `supabase functions deploy cleanup-expired-media` (بدون `--no-verify-jwt`؛ فقط با service_role صدا زده می‌شود):

   ```ts
   import { createClient } from 'npm:@supabase/supabase-js@2';

   Deno.serve(async (req) => {
     // فقط درخواست‌های دارای service_role (از pg_cron) مجازند
     const auth = req.headers.get('Authorization') ?? '';
     if (!auth.includes(Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!)) {
       return new Response('forbidden', { status: 403 });
     }
     const supabase = createClient(
       Deno.env.get('SUPABASE_URL')!,
       Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!,
     );

     // ۱) فایل‌های پیام‌های منقضی را از باکت خصوصی پاک کن
     const { data: rows } = await supabase
       .from('messages')
       .select('media_path')
       .not('media_path', 'is', null)
       .lte('expires_at', new Date().toISOString());
     const paths = (rows ?? []).map((r) => r.media_path).filter(Boolean);
     let removedFiles = 0;
     if (paths.length) {
       for (let i = 0; i < paths.length; i += 100) {
         const { data } = await supabase.storage.from('media').remove(paths.slice(i, i + 100));
         removedFiles += data?.length ?? 0;
       }
     }

     // ۲) ردیف‌های منقضی را حذف کن (همان تابع pg_cron)
     const { data: removedRows } = await supabase.rpc('cleanup_expired_messages');

     return new Response(JSON.stringify({ removedFiles, removedRows }), {
       headers: { 'Content-Type': 'application/json' },
     });
   });
   ```

   بعد دو راز را در Vault بگذارید و job را از انتهای `schema.sql` (بخش ۸، خطوط کامنت‌شده) فعال کنید:
   ```sql
   select vault.create_secret('https://<PROJECT_REF>.supabase.co', 'project_url');
   select vault.create_secret('<SERVICE_ROLE_KEY>', 'service_role_key');
   ```
7. **Realtime (اختیاری)** — در Database → Publications جدول `messages` را به `supabase_realtime` اضافه کنید تا پیام‌های جدید زنده برسند (RLS روی realtime هم اعمال می‌شود).

## جدول‌ها

| جدول | نکته |
|---|---|
| `rooms` | `room_type` (`group`/`dm`)، هش sha256 کد دعوت، `join_locked` (قفل عضویت جدید توسط ادمین)، `invite_rotated_at`، `pin_hash` (bcrypt برای قفل اختیاری اتاق)، `settings` (عمر پیام‌ها)؛ قید `rooms_v1_group_only` فعلاً فقط گروه را اجازه می‌دهد |
| `room_members` | `display_name`، **`username` یکتا در هر اتاق** (`unique (room_id, lower(username))` + check `^[a-z0-9_.]{3,20}$`)، `avatar_svg_id` (یکی از ۸ شخصیت انسانی) یا `avatar_url`، `role` (`owner`/`admin`/`member`)، **`status`** (`pending`/`approved`/`rejected`/`removed`)، **`pin_hash`** (bcrypt از pgcrypto — هرگز متن ساده)، **`failed_pin_attempts`**، **`pin_locked_until`** (قفل ۶۰ ثانیه‌ای بعد از ۵ تلاش اشتباه)، `requested_at`/`approved_at`/`pin_updated_at` |
| `messages` | `type` (`text`/`voice`/`image`)، `media_path`، `media_size_bytes`، `expires_at`، `reactions` jsonb، `conversation_id` (= `room_id`) |
| `push_subscriptions` | آمادگی Web Push: `member_id` (به `room_members.id`)، `endpoint` (یکتا)، `p256dh`، `auth`، `created_at`؛ RLS فقط به خود عضو **`approved`** اجازهٔ خواندن/افزودن/حذف اشتراک خودش را می‌دهد |

**عمر پیام‌ها (تریگر `messages_set_defaults`):**

| نوع | `expires_at` |
|---|---|
| `text` | `null` — دائمی |
| `voice` | `created_at + interval '1 day'` (۲۴ ساعت) |
| `image` | `created_at + interval '2 days'` (۴۸ ساعت) |

**`reactions`:** شکل `{ "😂": ["<user uuid>", ...] }` — فقط از طریق RPC `toggle_reaction(message_id, emoji)` تغییر می‌کند؛ فقط ایموجی‌های `reaction_palette()` (همان ۳۶ ایموجی غیرحیوانی اپ) پذیرفته می‌شوند.

## RPCهای اصلی (v2)

همه `security definer` با `search_path` ثابت‌اند و در ابتدای هرکدام نقش/وضعیت تأییدشده بررسی می‌شود.

| RPC | کار |
|---|---|
| `create_group_room(name, invite_code, pin?, display_name?, username?, avatar_svg_id?, member_pin?)` | ساخت گروه + عضویت مالک (`approved`) با `@username` و رمز شخصی |
| `request_join_room(invite_code, username, display_name, pin, avatar_svg_id?)` | درخواست عضویت با لینک دعوت فعال → رکورد **`pending`**؛ اگر `join_locked` باشد یا کد باطل باشد خطا؛ نام کاربری تکراری → خطای `23505`؛ رمز فقط با bcrypt ذخیره می‌شود |
| `verify_member_pin(room_id, username, pin)` | ورود با `@username` + رمز شخصی؛ خروجی jsonb (`ok`, `reason`, `attempts_left`, `retry_after_seconds`, `status`, ...). **بعد از ۵ تلاش اشتباه، `pin_locked_until = now() + 60s`** و تا پایان قفل `{ok:false, reason:'locked', retry_after_seconds}` برمی‌گرداند؛ رمز درست شمارنده را صفر می‌کند |
| `admin_approve_member(member_id)` | تأیید درخواست `pending` توسط ادمین/مالک تأییدشده (`status='approved'`) |
| `admin_reject_member(member_id)` | رد درخواست `pending` (`status='rejected'`) + حذف اشتراک‌های push |
| `admin_reset_member_pin(member_id, new_pin)` | تعیین رمز جدید ۴ تا ۶ رقمی توسط ادمین (فقط هش bcrypt ذخیره می‌شود؛ قفل و شمارنده صفر می‌شوند) |
| `admin_remove_member(member_id)` | حذف عضو (`status='removed'`)؛ مالک حذف نمی‌شود؛ اشتراک‌های push پاک می‌شوند |
| `admin_toggle_join_lock(room_id, locked)` | قفل/بازکردن عضویت جدید؛ وقتی قفل است لینک دعوت فعال هم پیام «عضویت جدید فعلاً توسط ادمین بسته شده است» می‌دهد |
| `rotate_invite_code(room_id, new_code)` | چرخاندن کد دعوت (فقط مدیر/مالک) — لینک قبلی فوراً باطل می‌شود |
| `toggle_reaction(message_id, emoji)` | افزودن/برداشتن واکنش (فقط عضو تأییدشدهٔ اتاق) |
| `cleanup_expired_messages()` | حذف ردیف‌های منقضی (فقط service_role/کرون) |

مثال فراخوانی از کلاینت (فقط با anon/publishable key؛ هرگز service_role در فرانت‌اند نیست):

```js
// ۱) درخواست عضویت (نام کاربری خودکار lower/trim می‌شود)
const { data: memberId, error } = await supabase.rpc('request_join_room', {
  p_invite_code: codeFromInviteLink,
  p_username: 'negar',
  p_display_name: 'نگار',
  p_pin: '1234',
  p_avatar_svg_id: 'cap',
});

// ۲) ورود با نام کاربری + رمز شخصی
const { data: res } = await supabase.rpc('verify_member_pin', {
  p_room_id: roomId,
  p_username: 'negar',
  p_pin: enteredPin,
});
if (!res.ok && res.reason === 'locked') showCooldown(res.retry_after_seconds); // ۶۰ ثانیه
```

## دسترسی‌ها (خلاصهٔ RLS)

- `anon`: هیچ دسترسی‌ای ندارد (همهٔ grantها و policyها فقط `authenticated` هستند).
- **فقط `status = 'approved'`** عضو واقعی حساب می‌شود: `is_room_member()` و `is_room_admin()` وضعیت را چک می‌کنند؛ پس `pending`/`rejected`/`removed` به `messages`، `storage.objects` و هیچ فایل media دسترسی ندارند.
- `rooms`: SELECT فقط اعضای تأییدشده؛ نوشتن فقط از RPC (هیچ grant نوشتنی مستقیمی نیست).
- `room_members`: SELECT برای اعضای تأییدشده فقط ردیف‌های `approved` را می‌بیند؛ ادمین ردیف‌های `pending` را هم می‌بیند؛ هر کاربر ردیف خودش را (حتی وقتی pending است) می‌بیند. INSERT/UPDATE/DELETE مستقیم وجود ندارد؛ همه از RPCها. تریگر `room_members_guard` تغییر نقش/وضعیت/نام کاربری/رمز توسط غیرادمین را مسدود می‌کند (به‌جز به‌روزرسانی درخواست خود در وضعیت‌های pending/rejected/removed).
- `messages`: SELECT فقط اعضای تأییدشده و پیام‌های منقضی‌نشده؛ INSERT فقط با `sender_id = auth.uid()` و نوع/حجم/مدت مجاز؛ **هیچ UPDATE مستقیمی ندارد**؛ DELETE فرستنده یا مدیر اتاق.
- `push_subscriptions`: هر عضو فقط اشتراک‌های push خودش را می‌بیند/اضافه/حذف می‌کند و فقط اگر `status='approved'` باشد.
- `storage.objects`: فقط اعضای تأییدشدهٔ اتاق، با محدودیت زمانی ۴۸ ساعت (img) / ۲۴ ساعت (voice).

## 🔔 اعلان‌های Web Push (آمادگی — v2)

در اپ، دکمهٔ **«🔔 اعلان پیام جدید»** در شیت گروه/تنظیمات اجازهٔ Notification را می‌گیرد و در حالت دمو یک نوتیفیکیشن آزمایشی محلی نشان می‌دهد. `sw.js` هندلرهای `push` و `notificationclick` دارد (با کلیک، اپ را باز/فوکوس می‌کند). برای ارسال واقعی در حالت بسته:

1. یک Edge Function کوچک بسازید (مثلاً `send-push`) با کتابخانهٔ `web-push` و کلیدهای **VAPID** (کلیدها فقط در Vault/Secrets سرور؛ هرگز در فرانت‌اند).
2. این تابع باید فقط برای پیام‌های جدول `messages` صدا زده شود (webhook/Database Webhook یا از کلاینت بعد از درج موفق) و **فقط** اشتراک‌های اعضای `status='approved'` همان اتاق را بخواند:
   ```sql
   select ps.endpoint, ps.p256dh, ps.auth
     from public.push_subscriptions ps
     join public.room_members m on m.id = ps.member_id
    where m.room_id = $1
      and m.status = 'approved';
   ```
3. payload را همان شکل مورد انتظار `sw.js` بفرستید:
   `{ "title": "واکی تاکی فان تایم 📻", "body": "سارا: سلام!", "url": "./", "tag": "msg-<id>" }`
4. در اپ، بعد از اجازهٔ کاربر، با `PushManager.subscribe({ applicationServerKey: <VAPID public key> })` اشتراک را در `push_subscriptions` ثبت کنید (RLS فقط عضو approved را می‌پذیرد).

**نکتهٔ صادقانه دربارهٔ صدا:** در پس‌زمینه (اپ بسته) اعلان با **صدای نوتیفیکیشن خود گوشی** نمایش داده می‌شود؛ صدای رادیویی **«کیششش!»** فقط وقتی اپ باز است و پیام صوتی پخش/ارسال می‌شود با Web Audio پخش می‌شود. روی iOS فقط وقتی اپ با **Add to Home Screen** نصب شده باشد Web Push کار می‌کند.

## چک‌لیست امنیتی

- [ ] **Allow new users to sign up = OFF** برای ایمیل/تلفن؛ فقط **Anonymous sign-ins** روشن باشد + rate limit/CAPTCHA.
- [ ] پروژهٔ Supabase **جدا** از `personal-accounting`؛ کلیدها هرگز بین دو پروژه رد و بدل نشوند.
- [ ] **هیچ رازی در فرانت‌اند نیست** (فایل‌های استاتیک مخزن عمومی): نه `service_role`، نه رمز دیتابیس، نه کلید Vault، نه کلید خصوصی VAPID. فقط `anon`/publishable key که امنیتش از RLS می‌آید.
- [ ] کد دعوت فقط به‌صورت sha256 ذخیره می‌شود؛ **رمز شخصی اعضا فقط bcrypt** (`gen_salt('bf', 10)`) — در کل دیتابیس هیچ رمز متن ساده‌ای نیست.
- [ ] قفل ضدحمله: بعد از ۵ تلاش اشتباه رمز، `pin_locked_until = now() + 60s`؛ `admin_reset_member_pin` قفل را صفر می‌کند.
- [ ] فقط `status='approved'` به پیام‌ها/media/Realtime دسترسی دارد؛ `pending` صفر دسترسی دارد.
- [ ] باکت `media` خصوصی است (`public = false`) و URL عمومی ندارد؛ برای نمایش از signed URL کوتاه‌عمر (مثلاً ۶۰ ثانیه) استفاده کنید.
- [ ] محدودیت‌ها در سه لایه: کلاینت (فشرده‌سازی/۲۴kbps) + policy/check (متن ≤ ۲۰۰۰ کاراکتر، عکس ≤ ۵MB، صدا ≤ ۲۵۶KB و ≤ ۶۰ ثانیه) + سقف باکت (۵MB).
- [ ] jobهای pg_cron فعال‌اند (پاک‌سازی ردیف‌ها + فایل‌ها).
- [ ] در صورت افزودن Edge Function، JWT را غیرفعال نکنید؛ `send-push` و `cleanup-expired-media` فقط با service_role صدا زده شوند و فقط برای اعضای approved push بفرستند.
- [ ] Realtime فقط روی `messages` و با RLS (نه روی `rooms`/`room_members` با داده‌های حساس).
- [ ] لاگ‌ها: هرگز مقادیر کد دعوت/PIN/توکن را log نکنید.

## فعال‌کردن چت خصوصی ۱به‌۱ (نسخهٔ بعد)

1. قید `rooms_v1_group_only` را حذف کنید.
2. قید `messages_v1_conversation` را حذف کنید و `conversation_id` را برای DM با id اتاقِ DM پر کنید (تریگر را اصلاح کنید).
3. policyهای SELECT/INSERT را برای `room_type = 'dm'` باز کنید (هر دو عضو اتاق DM) و `dm_enabled` را در UI فعال کنید.
