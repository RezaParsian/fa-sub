# fa-sub — زیرنویس فارسی آفلاین در یک فایل اجرایی

ساخت زیرنویس فارسی و فارسی+انگلیسی (`.srt`، `.vtt`، `.txt`) کاملاً محلی و سریع روی CPU با **TinyASR + Silero VAD**.
همه‌چیز ۱۰۰٪ روی سیستم خودت اجرا می‌شود؛ ویدیو و صدا جایی آپلود نمی‌شوند.

**بدون نیاز به نصب Python، Rust یا حتی FFmpeg!**
فقط یک فایل دانلود کن و اجرا کن — در اولین اجرا مدل (~۲۹ مگابایت) و در صورت نبودن، `FFmpeg` هم به‌صورت خودکار یک‌بار دانلود و ذخیره می‌شوند.

---

## شروع سریع (دانلود و اجرا)

آخرین نسخه را از صفحه‌ی **[Releases](https://github.com/RezaParsian/fa-sub/releases/latest)** متناسب با سیستم‌عاملت دانلود کن:

| سیستم‌عامل | فایل دانلودی |
| --- | --- |
| **ویندوز (64-bit)** | `fa-sub-windows-x86_64.exe` |
| **لینوکس (64-bit)** | `fa-sub-linux-x86_64` |
| **مک (Apple Silicon M1/M2/M3/M4)** | `fa-sub-macos-arm64` |
| **مک (Intel)** | `fa-sub-macos-x86_64` |

### ویندوز
ساده‌ترین راه: فایل ویدیو را با ماوس بکش و رها کن (**Drag & Drop**) روی `fa-sub-windows-x86_64.exe`!
یا از CMD / PowerShell اجرا کن:
```powershell
.\fa-sub-windows-x86_64.exe video.mp4
```

### لینوکس و مک
```bash
chmod +x fa-sub-linux-x86_64
./fa-sub-linux-x86_64 video.mp4
```
*(اگر می‌خواهی از هر پوشه‌ای فقط بنویسی `fa-sub video.mp4`، فایل را به `/usr/local/bin/fa-sub` منتقل کن.)*

خروجی به‌صورت خودکار کنار همان ویدیو با نام `video.srt` ساخته می‌شود.

---

## ویژگی‌های اصلی
- **یک فایل مستقل**: بدون نیاز به اسکریپت، Python یا نصب دستی FFmpeg.
- **فوق‌سریع و کم‌حجم**: مدل `en-fa` حدود ۲۹ مگابایت (یا `fa` حدود ۳۴ مگابایت) با سرعت ۳۰ تا ۷۰ برابر ریل‌تایم روی CPU.
- **تایم‌استمپ دقیق کلمه‌به‌کلمه + پاکسازی فارسی**: شکستن خط روی مرز کلمه، یکسان‌سازی `ي/ك` به `ی/ک`، اصلاح نیم‌فاصله و حذف تکرارها.
- **تکه‌بندی هوشمند و ادامه از محل قطع شدن (Resume)**: اگر وسط ویدیوی طولانی `Ctrl+C` زدی، در اجرای بعدی از آخرین بخش تمام‌شده ادامه می‌دهد.
- **خروجی چندگانه و دسته‌ای**: پشتیبانی از چند ویدیو هم‌زمان (`*.mp4`) و خروجی `.srt`، `.vtt` و `.txt`.
- **واژه‌نامه و بایاس اصطلاحات**: پشتیبانی از `--prompt` و فایل دلخواه `glossary.txt` (هر خط به شکل `غلط => درست`).

---

## پرچم‌های پرکاربرد

```bash
# زیرنویس کردن چند ویدیو در یک دستور
fa-sub video1.mp4 video2.mp4

# ساخت هم‌زمان SRT + WebVTT + متن ساده (مناسب کپشن/بلاگ)
fa-sub --vtt --txt video.mp4

# کمک به تشخیص اسم‌های خاص و کلمات فنی ویدیو
fa-sub --prompt "فول‌استک، لاراول، ری‌اکت، دیباگ، استادسلام" video.mp4

# زیرنویس دوخطی (مناسب یوتیوب)
fa-sub --max-lines 2 video.mp4

# تغییر مدل پیش‌فرض (بین en-fa و fa)
fa-sub --select-model

# استفاده از مدل فارسی خالص فقط برای همین اجرا
fa-sub -m fa video.mp4

# استفاده از واژه‌نامه اختصاصی (هر خط: غلط => درست)
fa-sub --glossary glossary.txt video.mp4

# افزودن کاراکتر راست‌به‌چپ (RTL) برای پلیرهای قدیمی
fa-sub --rtl video.mp4

# شروع مجدد بدون استفاده از کش قبلی
fa-sub --fresh video.mp4
```

### مدل‌ها (`-m` / `--model`)
| نام | حجم دانلود | کاربرد |
| --- | --- | --- |
| `en-fa` (پیشنهادی) | ~29 MB | فارسی + کلمات انگلیسی (سریع‌تر، مناسب ویدیوهای روزمره و فنی) |
| `fa` | ~34 MB | فارسی خالص |

---

## بیلد از سورس (برای برنامه‌نویسان)

اگر بخواهی خودت از سورس بیلد بگیری (نیاز به `git` و `cargo`):
```bash
git clone https://github.com/RezaParsian/fa-sub.git
cd fa-sub
REV=$(grep -m1 'TINYASR_REV' engine/src/main.rs | cut -d'"' -f2)
mkdir -p tinyasr && git -C tinyasr init -q
git -C tinyasr remote add origin https://github.com/dkaraush/tinyasr
git -C tinyasr sparse-checkout set src include
git -C tinyasr fetch -q --depth 1 --filter=blob:none origin "$REV"
git -C tinyasr -c advice.detachedHead=false checkout -q --force FETCH_HEAD
cargo build --release --manifest-path engine/Cargo.toml
./engine/target/release/fa-sub --help
```

## لایسنس
این پروژه تحت لایسنس **GPL-3.0-or-later** منتشر می‌شود ([LICENSE](LICENSE)).
