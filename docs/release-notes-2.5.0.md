# SingAR 2.5.0 — Тёплый Whisper, CoreAudio Process Tap, плавный HUD и надёжный Polish

**Дата:** 4 декабря 2026  
**Версия:** `AppVersion.current` = 2.5.0  
**Сборка:** `SingAR.dmg` (подпись `Apple Development` / hardened runtime, встроенные `whisper-cli` + `whisper-server` + Metal/CPU бэкенды)

---

## 🎯 Что нового и исправлено в 2.5.0

### 1. Исправлены открытые проблемы UX и звука
- **Плавная анимация HUD (~45 Гц вместо ~1.6 FPS):** уменьшен размер буфера захвата (`4096 → 1024`), троттлинг переведён на реальное время (`~45 Гц`) и добавлено плавное затухание/фазовая волна в `DictationIndicator`.
- **Фоновое приглушение Яндекс Музыки и браузеров (`CoreAudio Process Tap`):** при записи речи SingAR теперь использует публичный macOS 14.2+ `AudioHardwareCreateProcessTap` (`.mutedWhenTapped`) для активных аудиопотоков (Яндекс Музыка, Chrome, Safari, Firefox, Telegram, VLC) с мгновенным восстановлением по завершении диктовки — без блокировки главного потока и без запуска Apple Music.
- **Убран лишний звук `Glass` при запуске и переключении в меню:** `SoundFeedback.stop()` вызывается только при отмене активной диктовки.

### 2. Скорость и надёжность распознавания
- **Тёплый `whisper-server` (`LocalWhisperServerManager`):** локальная нейросеть Whisper держится разогретой на Metal GPU на `127.0.0.1` и выгружается через 5 минут простоя или при сне Mac — сокращая задержку финализации с ~4.6 с до ~0.5–1.0 с (с автоматическим fallback на `whisper-cli`).
- **Надёжный `Gemini Polish`:** адаптивный таймаут `6–16 с` вместо жёстких 4 с, jittered backoff при `HTTP 503`, fallback на модель `gemini-2.5-flash-lite` и понятная подсказка в капсуле при `FAILED_PRECONDITION`.
- **Исправлен флаг `-l auto` для Whisper:** в режиме «Авто (RU / EN)» теперь корректно передаётся `-l auto`.
- **Личный словарь терминов:** настройка пользовательских имён проектов/брендов (`SingAR, ReTypeR, M-tovik, ...`), передаваемая в Whisper `--prompt`, Gemini Polish и `CodeLexiconNormalizer`.

### 3. Системная надёжность и упаковка
- **`TextInjector` и AX-гварды:** переведён на `CGEventSource(.privateState)`, пустой буфер обмена корректно очищается после вставки (`clearContents()`), элементы буфера восстанавливаются одним `writeObjects(items)`, установлен `AXUIElementSetMessagingTimeout(..., 1.0)`.
- **Нулевое фоновое потребление CPU:** удалён 1-секундный таймер `StatusBarController` (переход на системные уведомления Accessibility/темы/сна), закрыты утечки observer'ов в `WindowManager`, предкомпилированы regex и очищен формат диагностических записей VAD в логе.
- **Защита от дублирования экземпляров и стабильные TCC-права:** добавлен `LSMultipleInstancesProhibited = true`, `NSAudioCaptureUsageDescription` и подпись `Apple Development`.
