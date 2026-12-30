/* واکی تاکی فان تایم — Service Worker آفلاین‌اول (بدون هیچ CDN خارجی) */
const CACHE_NAME = 'funtime-walkie-v5';
const APP_SHELL = [
  './',
  './index.html',
  './manifest.json',
  './icon.svg',
  './icon-192.png',
  './icon-512.png',
  './icon-512-maskable.png',
  './apple-touch-icon.png',
  './assets/fonts/Vazirmatn-wght.woff2',
];

self.addEventListener('install', (event) => {
  event.waitUntil(
    caches.open(CACHE_NAME)
      .then((cache) => cache.addAll(APP_SHELL).catch(() => {}))
      .then(() => self.skipWaiting())
  );
});

self.addEventListener('activate', (event) => {
  event.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(keys.filter((k) => k !== CACHE_NAME).map((k) => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', (event) => {
  const req = event.request;
  if (req.method !== 'GET') return;

  let url;
  try { url = new URL(req.url); } catch (e) { return; }
  // درخواست‌های Supabase و هر مبدأ خارجی هرگز کش نمی‌شوند
  if (url.origin !== self.location.origin) return;

  // صفحه‌ها: اول شبکه (تازه‌ترین نسخه)، اگر آفلاین بود کش
  if (req.mode === 'navigate') {
    event.respondWith(
      fetch(req)
        .then((res) => {
          if (res && res.ok) {
            const copy = res.clone();
            caches.open(CACHE_NAME).then((cache) => cache.put('./index.html', copy)).catch(() => {});
          }
          return res;
        })
        .catch(() => caches.match('./index.html').then((r) => r || caches.match('./')))
    );
    return;
  }

  // دارایی‌های ثابت: از کش، در پس‌زمینه تازه‌سازی
  event.respondWith(
    caches.match(req).then((cached) => {
      const network = fetch(req)
        .then((res) => {
          if (res && res.ok) {
            const copy = res.clone();
            caches.open(CACHE_NAME).then((cache) => cache.put(req, copy)).catch(() => {});
          }
          return res;
        })
        .catch(() => cached);
      return cached || network;
    })
  );
});

/* ============ Web Push (آمادگی برای اعلان پیام جدید) ============
   payload پیشنهادی (از Edge Function با VAPID):
   { "title": "واکی تاکی فان تایم 📻", "body": "سارا: سلام!", "url": "./?from=push", "tag": "msg-123" }
   فقط اعضای status='approved' در بک‌اند به این اشتراک‌ها push می‌فرستند. */
self.addEventListener('push', (event) => {
  let data = {};
  try {
    if (event.data) {
      try { data = event.data.json(); } catch (e) { data = { body: event.data.text() }; }
    }
  } catch (e) { data = {}; }
  const title = (data && data.title) || 'واکی تاکی فان تایم 📻';
  const body = (data && data.body) || 'پیام جدیدی رسید!';
  const url = (data && data.url) || './';
  const tag = (data && data.tag) || 'wt-message';
  event.waitUntil(
    self.registration.showNotification(title, {
      body,
      icon: './icon-192.png',
      badge: './icon-192.png',
      dir: 'rtl',
      lang: 'fa',
      tag,
      renotify: true,
      data: { url },
    })
  );
});

self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  const targetUrl = (event.notification.data && event.notification.data.url) || './';
  event.waitUntil((async () => {
    try {
      const all = await clients.matchAll({ type: 'window', includeUncontrolled: true });
      for (const c of all) {
        if ('focus' in c) {
          await c.focus();
          if ('navigate' in c) {
            try { await c.navigate(targetUrl); } catch (e) {}
          }
          return;
        }
      }
      if (clients.openWindow) await clients.openWindow(targetUrl);
    } catch (e) {
      if (clients.openWindow) {
        try { await clients.openWindow(targetUrl); } catch (x) {}
      }
    }
  })());
});
