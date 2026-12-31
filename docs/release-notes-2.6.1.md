# SingAR 2.6.1 — Защита от осиротевших `whisper-server` и фикс поповера меню-бара

**Дата:** 31 декабря 2026  
**Версия:** `AppVersion.current` = 2.6.1  
**Тесты:** `swift test` — 257/257 passed, 0 failures

---

## Что исправлено в 2.6.1

1. **Автоматическая очистка осиротевших `whisper-server` (`LocalWhisperServerManager`, `AppDelegate`):**
   - При force-quit, краше или замене `.app` во время обновления `applicationWillTerminate` не успевает выполниться, из-за чего дочерний `whisper-server` осиротевал (`PPID == 1`) и продолжал удерживать `1.4+ ГБ` RAM/Swap.
   - Теперь при запуске `whisper-server` сохраняется защищённый (`0600`) PID-файл `~/Library/Application Support/SingAR/whisper-server.pid` с PID, путём к бинарнику, портом, `parentPID`, временем старта и маркером `singar-whisper-server`; файл удаляется при `stop(reason:)` и завершении процесса (с проверкой `expectedPID`).
   - При старте `SingAR` в `AppDelegate.applicationDidFinishLaunching` сразу после `SingleInstanceGuard.shared.acquire()` вызывается `LocalWhisperServerManager.shared.cleanupOrphanedServerOnLaunch()`:
     - Проверяет PID-файл и инспектирует живой процесс через Darwin `libproc` (`proc_pidpath` + `proc_pidinfo` / `PROC_PIDTBSDINFO`).
     - Завершает процесс **только** если он жив, это действительно `whisper-server` и его `PPID == 1` (`SIGTERM`, затем `SIGKILL` через 1 с при неответе) с логированием в `AppLogger`.
     - Устаревшие/битые PID-файлы (мёртвый PID, PID, переиспользованный другим процессом, или `PPID != 1`) безопасно удаляются без отправки сигналов.

2. **Фикс закрытия меню-бара по повторному клику (`StatusBarController`, `MenuBarView`):**
   - Устранена гонка между закрытием `NSPopover` на `.leftMouseDown` (`.transient` + global monitor) и повторным открытием на `.leftMouseUp` (`button.action`), из-за которой повторный клик по иконке в меню-баре пролагивал и переоткрывал меню.
   - Кнопка статус-бара переведена на `.leftMouseDown` / `.rightMouseDown`, `NSPopover` — на `.applicationDefined` + `NSPopoverDelegate` + `sizingOptions = .preferredContentSize` + `PopoverToggleGate`, с чистым снятием мониторов и поддержкой закрытия по клику снаружи, `Esc` и `⌘Tab`.

3. **Тестовое покрытие (`WhisperIsolationTests`, `BugfixRegressionTests`):**
   - Добавлено 6 тестов на PID-файл и очистку осиротевших `whisper-server` и 2 теста на `PopoverToggleGate` (всего **257/257**).
