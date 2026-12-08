<p align="center">
  <img src="Resources/AppIcon.png" width="128" height="128" alt="Agent RTL Icon" />
</p>

<h1 align="center">Agent RTL</h1>

<p align="center">
  ابزار سبک و بومی macOS برای راست‌چین‌سازی (RTL) و اعمال فونت فارسی روی اپ‌های هوش مصنوعی<br/>
  <strong>Antigravity</strong> و <strong>Claude Desktop</strong>
</p>

---

## امکانات

- **پشتیبانی تخصصی از Antigravity و Claude Desktop** با تشخیص خودکار وضعیت نصب و نمایش آیکون هر اپ
- **راست‌چین هوشمند (Smart RTL):**
  - تشخیص دقیق پاراگراف‌های فارسی حتی زمانی که جمله با کلمه انگلیسی شروع می‌شود (مثل `Bug Report: ...` یا `Smoke: ...`)
  - چپ‌چین نگه داشتن بلوک‌های کد (`pre`, `code`, `.monaco-editor`)
  - اصلاح جهت و موقعیت کرسر در کادرهای تایپ (`contenteditable` / `textarea`)
  - راست‌چین‌سازی عناوین فارسی در سایدبار هر دو اپ
- **تنظیم جداگانه فونت و اندازه برای هر اپ** (وزیرمتن، ساحل، صمیم، شبنم، گندم — بدون نیاز به نصب فونت روی سیستم)
- **بررسی خودکار آپدیت (Auto-Updater):** اتصال به GitHub Releases برای اطلاع‌رسانی خودکار انتشار نسخه‌های جدید
- **بدون وابستگی خارجی:** نوشته‌شده با Swift و SwiftUI خالص

## ساخت و اجرا (Build from Source)

نیاز به Xcode نیست؛ فقط Command Line Tools مک کافی است:

```bash
chmod +x build.sh
./build.sh
```

خروجی‌ها:
- `build/Agent RTL.app`
- `dist/AgentRTL.dmg`

برای نصب مستقیم:
```bash
cp -R "build/Agent RTL.app" "/Applications/Agent RTL.app"
open -a "/Applications/Agent RTL.app"
```

## انتشار نسخه جدید (Auto-Updater)

اپ به‌صورت خودکار آخرین Release منتشرشده در این ریپو را از طریق GitHub Releases API بررسی می‌کند. برای انتشار نسخه جدید:

1. مقدار `CFBundleShortVersionString` را در `Resources/Info.plist` افزایش دهید (مثلاً به `1.1.0`).
2. `./build.sh` را اجرا کنید.
3. یک GitHub Release با تگ هم‌نام (مثلاً `v1.1.0`) بسازید و فایل `dist/AgentRTL.dmg` را به آن پیوست کنید.

## لایسنس

این پروژه تحت لایسنس [MIT](LICENSE) منتشر شده است. فونت‌های فارسی همراه برنامه تحت لایسنس [SIL Open Font License](Resources/fonts/OFL.txt) هستند.

---

<p align="center">
  ساخته شده توسط <a href="https://github.com/SajjadMohabati"><strong>SajjadMohabati</strong></a>
</p>
