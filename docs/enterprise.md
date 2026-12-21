# امکانات سازمانی

در تنظیمات یا صفحهٔ ورود، «سازمان» را باز کنید. گزارش هفتگی و وضعیت زندهٔ داخلی‌ها (BLF) بدون حساب سازمانی کار می‌کنند. برای تغییر نام سازمان و رنگ اصلی، در «اتصال و هویت سازمان» نام و رنگ هگز شش‌رقمی را ذخیره کنید. این تنظیمات روی رابط Flutter همین نصب اعمال می‌شوند. نام بسته و آیکون سیستم‌عامل تغییری نمی‌کنند.

گزارش، امروز و شش روز تقویمی پیش از آن را براساس ساعت محلی با هفت روز قبلی مقایسه می‌کند. پیکان‌ها بازه را تغییر می‌دهند. هر حساب حتی در صورت یکسان بودن نام‌ها جدا محاسبه می‌شود. تعداد تماس‌ها شامل همهٔ نتیجه‌هاست. سهم کیفیت ضعیف برابر تعداد مکالمه‌های دارای امتیاز ۱ در تاریخچه تقسیم بر تعداد مکالمه‌های دارای امتیاز معتبر است. میانگین افت بسته فقط از مکالمه‌های دارای مقدار افت معتبر به دست می‌آید. اختلاف برحسب واحد درصد است. خط تیره یعنی دادهٔ کافی وجود ندارد.

برای خدمات آنلاین، نشانی پایهٔ HTTPS و توکن اختصاصی کاربر را وارد کنید. توکن در مخزن امن سیستم‌عامل همراه نشانی نگهداری می‌شود. تغییر نشانی به توکن تازه نیاز دارد. برای قطع اتصال، «پاک کردن اتصال» و سپس «ذخیره» را بزنید. حساب‌های SIP واردشده مستقل‌اند و در بخش حساب‌ها مدیریت می‌شوند.

- در «دریافت حساب‌ها» مقصد، نوع اتصال و رمزگذاری را قبل از ذخیره بررسی کنید. دریافت مجدد برای همان نشانی SIP پس از تأیید، اطلاعات اتصال و رمزها را به‌روزرسانی می‌کند. تاریخچه و انتخاب خط پیش‌فرض حفظ می‌شوند.
- با لمس یک مخاطب سازمانی، مقصد و خط خروجی را تأیید کنید. دکمهٔ چشم کنار داخلی، آن را به فهرست پایش روی خط پیش‌فرض اضافه می‌کند. وضعیت زنده به پشتیبانی PBX از SIP SUBSCRIBE نیاز دارد.
- در تنظیمات اتصال، فقط خط‌های مجاز برای جست‌وجوی CRM را انتخاب کنید. کارت تماس Flutter هنگام نمایش، نشانی SIP خط و شمارهٔ تماس‌گیرنده را برای جست‌وجو می‌فرستد. نتیجه در حافظهٔ موقت می‌ماند. وقتی Flutter در حال اجراست، نتیجه برای همان تماس ورودی به صفحهٔ داخلی تماس اندروید و iOS ارسال می‌شود. اعلان‌های سیستم، CallKit و دفترچهٔ تلفن تغییر نمی‌کنند. برای تماس‌هایی که فقط در پس‌زمینه و بدون Flutter دریافت می‌شوند، جست‌وجوی CRM در دسترس نیست.
- در «وضعیت صف» روی تازه‌سازی همان خط بزنید. بعد از دریافت پاسخ می‌توانید وضعیت را تغییر دهید. وضعیت و زمان آخرین پاسخ نمایش داده می‌شوند. در خطای شبکه، وضعیت نامشخص می‌شود و فرمان تکرار نمی‌شود.
- بررسی خودکار نسخه اختیاری است و هنگام شروع برنامه و سپس روزانه در زمان اجرای آن انجام می‌شود. برای باز کردن صفحهٔ انتشار سازمان، روی «باز کردن» بزنید. نصب با فروشگاه سیستم‌عامل یا روش رسمی سازمان انجام می‌شود.

## Gateway contract

Deploy an authenticated adapter in front of the organization's CRM, directory, provisioning service and PBX. The repository contains no production credentials or provider-specific adapter. Base URLs may include a tenant prefix. All paths below are relative to it. All API requests use HTTPS and an `Authorization: Bearer <token>` header. Enforce authorization per tenant, user and SIP address on the server. Never log credentials, provisioning responses, numbers or query bodies. Protect the release page independently of API credentials.

Return HTTP 200 with JSON encoded as UTF-8 and `Content-Type: application/json`. Disable caching with `Cache-Control: no-store`. Redirects, other status codes, malformed responses, bodies above 2 MiB and requests exceeding ten seconds are treated as errors. Use 401/403 for access failures and 5xx when the source of truth is unavailable. Do not acknowledge an unconfirmed PBX change.

| Operation | Request JSON | Example response |
| --- | --- | --- |
| `GET directory` | none | `{"contacts":[{"name":"Sara","number":"202","company":"Support"}]}` |
| `POST crm/lookup` | `{"account":"201@pbx.invalid","number":"202"}` | `{"contact":{"name":"Sara","company":"Support"}}` or `{"contact":null}` |
| `GET accounts` | none | `{"accounts":[{"name":"Office","uri":"sip:201@pbx.invalid","password":"synthetic","transport":"tls","verify_tls":true}]}` |
| `POST queue/status` | `{"account":"201@pbx.invalid"}` | `{"account":"201@pbx.invalid","state":"ready"}` |
| `PUT queue/status` | `{"account":"201@pbx.invalid","state":"paused"}` | `{"account":"201@pbx.invalid","state":"paused"}` |
| `GET updates?platform=windows` | none | `{"version":"1.0.0+1"}` |

Use the complete SIP address of record, including a non-default explicit port when configured. Account objects follow the app's existing QR JSON format. Return each address once. Directory numbers support phone numbers, extensions and complete SIP addresses. For each account, map the user's relevant PBX queues to one agent status. `ready` and `paused` are members, `out` is logged out. PUT must be idempotent and return the state observed after the operation. Never implement it as an unconditional toggle.

The platform is `windows`, `linux`, `android` or `ios`. Compare stable versions numerically as `major.minor.patch+build`, with an omitted build treated as zero. Serve `GET releases/<platform>` as a browser page on the same trusted origin and path prefix. Link to the official store or your signed distribution there. No bearer token goes to the browser. The app ignores response-supplied URLs. It does not download, verify or run installers itself.

## Local contract fixture

Run `node --test test/enterprise_gateway.test.mjs` with Node 22 or newer. The test uses an ephemeral HTTP loopback listener and synthetic records. It needs no certificate or production access.

For manual desktop tests, set `MEDUT_TEST_CERT` and `MEDUT_TEST_KEY` to PEM files for a locally trusted TLS certificate covering `127.0.0.1`, and `MEDUT_TEST_TOKEN` to a disposable test token. Run `node scripts/enterprise_gateway.mjs`. Use `https://127.0.0.1:8443/` in the app. Certificate validation remains enabled. The fixture binds only to IPv4 loopback, simulates queue state in memory and offers no installer. The example SIP domain deliberately cannot register. Use synthetic calls only. Stop the process and clear the test connection when done.
