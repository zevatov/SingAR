# SingAR 2.6.1 — Защита от осиротевших процессов `whisper-server`

**Дата:** 31 декабря 2026  
**Версия:** `AppVersion.current` = 2.6.1  
**Тесты:** `swift test` — 255/255 passed, 0 failures

---

## Что исправлено в 2.6.1

1. **Автоматическая очистка осиротевших `whisper-server` (`LocalWhisperServerManager`, `AppDelegate`):**
   - При force-quit, краше или замене `.app` во время обновления `applicationWillTerminate` не успевает выполниться, из-за чего дочерний `whisper-server` осиротевал (`PPID == 1`) и продолжал удерживать `1.4+ ГБ` RAM/Swap.
   - Теперь при запуске `whisper-server` сохраняется защищённый (`0600`) PID-файл `~/Library/Application Support/SingAR/whisper-server.pid` с PID, путём к бинарнику, портом, `parentPID`, временем старта и маркером `singar-whisper-server`; файл удаляется при `stop(reason:)` и завершении процесса (с проверкой `expectedPID`).
   - При старте `SingAR` в `AppDelegate.applicationDidFinishLaunching` сразу после `SingleInstanceGuard.shared.acquire()` вызывается `LocalWhisperServerManager.shared.cleanupOrphanedServerOnLaunch()`:
     - Проверяет PID-файл и инспектирует живой процесс через Darwin `libproc` (`proc_pidpath` + `proc_pidinfo` / `PROC_PIDTBSDINFO`).
     - Завершает процесс **только** если он жив, это действительно `whisper-server` и его `PPID == 1` (`SIGTERM`, затем `SIGKILL` через 1 с при неответе) с логированием в `AppLogger`.
     - Устаревшие/битые PID-файлы (мёртвый PID, PID, переиспользованный другим процессом, или `PPID != 1`) безопасно удаляются без отправки сигналов.

2. **Тестовое покрытие (`WhisperIsolationTests`):**
   - Добавлено 6 новых юнит-тестов на round-trip и валидацию PID-файла (`0600`), защиту `expectedPID`, очистку corrupt/stale/recycled/non-orphan PID-файлов, эскалацию `SIGTERM` → `SIGKILL` и smoke-проверку Darwin `libproc`.
