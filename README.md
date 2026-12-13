<p align="center">
  <img src="Resources/AppIcon.png" width="128" height="128" alt="Agent RTL Icon" />
</p>

<h1 align="center">Agent RTL</h1>

<p align="center">
  ابزار سبک و بومی macOS و Linux برای راست‌چین‌سازی (RTL) و اعمال فونت فارسی روی اپ‌های هوش مصنوعی<br/>
  <strong>Antigravity</strong> و <strong>Claude Desktop</strong>
</p>

---

## امکانات

- **پشتیبانی از macOS و Linux** با تشخیص خودکار وضعیت نصب و نمایش آیکون هر اپ
- **راست‌چین هوشمند (Smart RTL):**
  - تشخیص دقیق پاراگراف‌های فارسی حتی زمانی که جمله با کلمه انگلیسی شروع می‌شود (مثل `Bug Report: ...` یا `Smoke: ...`)
  - چپ‌چین نگه داشتن بلوک‌های کد (`pre`, `code`, `.monaco-editor`)
  - اصلاح جهت و موقعیت کرسر در کادرهای تایپ (`contenteditable` / `textarea`)
  - راست‌چین‌سازی عناوین فارسی در سایدبار
- **تنظیم جداگانه فونت و اندازه برای هر اپ** (وزیرمتن، ساحل، صمیم، شبنم، گندم — بدون نیاز به نصب فونت روی سیستم)
- **بررسی خودکار آپدیت (Auto-Updater):** اتصال به GitHub Releases برای اطلاع‌رسانی خودکار انتشار نسخه‌های جدید (`.dmg` روی مک، `.deb` / `.rpm` / `.AppImage` روی لینوکس)
- **بدون وابستگی pip یا خارجی اضافه:** نوشته‌شده با Swift/SwiftUI در macOS و Python + PyQt6 در لینوکس

## نصب سریع از Releases

از بخش [GitHub Releases](https://github.com/SajjadMohabati/agent-rtl/releases/latest) فایل متناسب با سیستم خود را دانلود کنید:

| سیستم‌عامل | فرمت بسته | پیش‌نیاز / دستور نصب |
| --- | --- | --- |
| **macOS** | `AgentRTL.dmg` | انتقال به `Applications` |
| **Ubuntu / Debian** | `agent-rtl_<version>_all.deb` | `sudo apt install ./agent-rtl_*.deb` |
| **Fedora / RHEL / openSUSE** | `agent-rtl-<version>-1.noarch.rpm` | `sudo dnf install ./agent-rtl-*.rpm` |
| **سایر توزیع‌های لینوکس** | `AgentRTL-<version>-x86_64.AppImage` | نیاز به `python3` و `PyQt6`، سپس `chmod +x` و اجرا |

> **نکته درباره Claude Desktop در لینوکس:** بیلد رسمی لینوکس Claude Desktop سوئیچ `--remote-debugging-port` را در خط فرمان مسدود می‌کند؛ بنابراین روی لینوکس تزریق خودکار روی **Antigravity** انجام می‌شود و در صورت اجرای Claude پیام مناسب نمایش داده خواهد شد.

## ساخت و اجرا از سورس

### macOS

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

### Linux

پیش‌نیاز روی اوبونتو/دبیان:
```bash
sudo apt install python3-pyqt6
```
(روی فدورا: `sudo dnf install python3-qt6`)

نصب مستقیم برای کاربر فعلی (همراه با آیکون System Tray و اجرای خودکار):
```bash
chmod +x linux/install.sh
./linux/install.sh
agent-rtl
```

ساخت بسته‌های توزیع در `dist/`:
```bash
chmod +x linux/build-deb.sh linux/build-rpm.sh linux/build-appimage.sh
./linux/build-deb.sh       # خروجی: dist/agent-rtl_<version>_all.deb
./linux/build-rpm.sh       # نیازمند rpmbuild — خروجی: dist/agent-rtl-<version>-1.noarch.rpm
./linux/build-appimage.sh  # خروجی: dist/AgentRTL-<version>-x86_64.AppImage
```

## انتشار نسخه جدید (GitHub Releases + Auto-Updater)

اپ به‌صورت خودکار آخرین Release منتشرشده در این ریپو را از طریق GitHub Releases API بررسی می‌کند. ورک‌فلو [release.yml](.github/workflows/release.yml) هنگام پوش شدن تگ `v*` به‌صورت خودکار هر ۴ خروجی (`AgentRTL.dmg`، `.deb`، `.rpm` و `.AppImage`) را روی Runnerهای macOS و Ubuntu می‌سازد و در یک Release منتشر می‌کند:

1. نسخه را در `Resources/Info.plist` (`CFBundleShortVersionString`) و `linux/agent_rtl/__init__.py` (`__version__`) هم‌زمان افزایش دهید (مثلاً `1.2.0`).
2. تغییرات را کامیت و تگ هم‌نام ایجاد کنید و به گیت‌هاب پوش کنید:
   ```bash
   git tag v1.2.0
   git push origin main --tags
   ```

## لایسنس

این پروژه تحت لایسنس [MIT](LICENSE) منتشر شده است. فونت‌های فارسی همراه برنامه تحت لایسنس [SIL Open Font License](Resources/fonts/OFL.txt) هستند.

---

<p align="center">
  ساخته شده توسط <a href="https://github.com/SajjadMohabati"><strong>SajjadMohabati</strong></a>
</p>
