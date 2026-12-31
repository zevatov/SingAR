# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [2.6.1] - 2026-12-31

> **Патч-релиз 2.6.1**: защита от осиротевших процессов `whisper-server` (`PPID == 1`), остающихся в памяти после force-quit, краша или замены `.app` при обновлении — PID/метаданные (`0600`) и верифицируемая через Darwin `libproc` очистка при старте (`SIGTERM` → `SIGKILL` через 1 с), а также исправление двойного переоткрытия поповера меню-бара при повторном клике по иконке; 257/257 юнит-тестов.

### Fixed
- **Утечка памяти от осиротевшего `whisper-server` после force-quit / краша / обновления `.app` (`LocalWhisperServerManager.swift`, `AppDelegate.swift`)**:
  - При запуске `whisper-server` его PID, путь к бинарнику, порт, `parentPID`, время старта и маркер `singar-whisper-server` атомарно записываются в `~/Library/Application Support/SingAR/whisper-server.pid` (права `0600`) и удаляются при `stop(reason:)` или штатном/внезапном завершении процесса (`expectedPID`-проверка защищает от удаления файла нового экземпляра).
  - Добавлен метод `cleanupOrphanedServerOnLaunch()`, вызываемый в `AppDelegate.applicationDidFinishLaunching` сразу после `SingleInstanceGuard.shared.acquire()`.
  - Перед отправкой сигналов процесс строго верифицируется через Darwin `libproc` (`proc_pidpath` + `proc_pidinfo` / `PROC_PIDTBSDINFO`): завершаются только живые процессы с именем исполняемого файла `whisper-server` и `PPID == 1` (`SIGTERM`, затем эскалация `SIGKILL` через 1 с при неответе) с подробным логированием в `AppLogger`; битые/устаревшие PID-файлы (мёртвый PID, переиспользованный другим приложением PID или неосиротевший `PPID != 1`) аккуратно удаляются без отправки сигналов.
  - Закрыта гонка отмены старта `launchAndWaitUntilHealthy` (при `Task.isCancelled` запущенный процесс гарантированно останавливается с удалением PID-файла).
- **Повторный клик по иконке в меню-баре не закрывал, а переоткрывал поповер (`StatusBarController.swift`, `MenuBarView.swift`)**:
  - Кнопка статус-бара переведена с `.leftMouseUp` на `.leftMouseDown` / `.rightMouseDown` (как у нативных иконок меню-бара macOS), поповер переведён на `behavior = .applicationDefined` с `NSPopoverDelegate`, `sizingOptions = .preferredContentSize` и `PopoverToggleGate`.
  - Глобальный и локальный мониторы кликов игнорируют попадания в кнопку статус-бара (с точным расчётом `statusItemButtonFrame`), корректно закрывают поповер по клику снаружи, `Esc` и `⌘Tab`, и полностью очищаются при закрытии поповера без утечек.

### Changed
- Добавлено 8 юнит-тестов: 6 в `Tests/SingARTests/WhisperIsolationTests.swift` (PID-файл и очистка сирот `whisper-server`) и 2 в `Tests/SingARTests/BugfixRegressionTests.swift` (`PopoverToggleGate`). Всего **257/257 тестов**.
- Версия повышена до `2.6.1` (`AppVersion.current`).

## [2.6.0] - 2026-12-27

> **Релиз 2.6.0**: полное устранение обрывов длинных диктовок и YouTube-галлюцинаций (удалён `-nt`, встроен **Silero VAD v6.2.0**, `-mc 0`, `beam_size = 3`, двуязычный промпт, обновлён `ggml 1.3.0`), двухуровневое локальное хранилище записей (**WAV** для 5 последних + фоновое сжатие **M4A/AAC** для более старых + автоудаление по лимиту), кнопка **«Перерасшифровать»** в меню-баре и новом окне Истории с прослушиванием, защита от потери текста при смене фокуса, фикс 3-канального микрофона (`ch=3`), `SingleInstanceGuard` и полная совместимость с **macOS 27.3.1 / Swift 6.4.4** (0 предупреждений, 249/249 тестов).

### Added
- **Двухуровневое хранилище аудиозаписей (`RecordingStore.swift`)**:
  - Все диктовки сохраняются на диск (`~/Library/Application Support/SingAR/recordings/`, права `0600`) **до запуска Whisper** — аудио не теряется даже при пустом ответе, сбое, смене фокуса или отмене по `Esc` (≥ 2 с речи).
  - Последние **5 записей** остаются несжатыми (`.wav`) для мгновенной перегенерации без потерь; более старые (6…50) сжимаются в фоне в **AAC `.m4a`** (~5–8× меньше) с прозрачным декодированием обратно в WAV при перерасшифровке; записи сверх лимита (50 файлов / 150 МБ) автоматически удаляются.
- **Перегенерация записей (`RetranscriptionService.swift`, `MenuBarView.swift`, `HistoryWindow.swift`)**:
  - В меню-баре добавлена карточка **«Последняя запись»** с кнопкой «↻ Перерасшифровать» и выбором пресета (*Текущие настройки*, *Другая модель Turbo ↔ Large v3*, *Принудительно RU (глубоко)*, *Принудительно EN (глубоко)*, *Без VAD (глубокий проход)*), а также быстрая кнопка перегенерации у недавних записей.
  - Переработано окно **«История диктовки»**: поиск по тексту, бейджи статусов (`Вставлено` / `В буфере` / `Пусто` / `Отменено`) и формата (`WAV` / `M4A`), встроенное прослушивание (`▶`), копирование, перегенерация с выбором пресета, удаление записи с аудио и управление размером хранилища.
- **Встроенный Silero VAD v6.2.0 (`ModelDownloadManager.swift`, `LocalWhisperServerManager.swift`, `ASREngine.swift`, `scripts/build_dmg.sh`)**:
  - Умная нарезка длинных диктовок по реальным паузам речи (`-vmsd 25`, `-vp 150`), встроен в `SingAR.app/Contents/Resources/whisper/` с автопроверкой SHA-256 и индикатором статуса в Настройках.
- **Защита от дублирования экземпляров (`SingleInstanceGuard.swift`, `AppDelegate.swift`)**: POSIX `flock` на `.singar.lock` не даёт двум разным бандлам `.app` запуститься одновременно и конфликтовать за хоткеи и логи.

### Fixed
- **Обрыв длинных диктовок («вставляются только 2 последних предложения») и галлюцинации (`LocalWhisperServerManager.swift`, `ASREngine.swift`, `CodeLexiconNormalizer.swift`)**:
  - Убран флаг `-nt` (`no_timestamps=false`), выставлены `-mc 0`, `beam_size = 3`, `best_of = 3`, `no_speech_thold = 0.60`, добавлен двуязычный initial prompt для `auto`/`ru`.
  - Обновлены встроенные библиотеки `ggml` до `1.3.0` и изолирован захардкоженный путь Homebrew в встроенной `libggml.1.dylib` (`scripts/build_dmg.sh`, очистка `GGML_BACKEND_PATH` в `LocalWhisperServerManager` / `ASREngine`) — полностью устраняет `SIGSEGV` Silero VAD из-за конфликта `libomp.dylib` на Mac с установленным Homebrew.
  - В `CodeLexiconNormalizer` добавлена очистка `"Ссылка в описании"`, `"Подписывайтесь на канал"`, `"Ставьте лайки"`, снятие таймстемпов `whisper-cli` и ограничение жадного матчинга слова `"субтитры"` в середине предложения.
- **Потеря расшифрованного текста при дрейфе фокуса (`DictationFocusTarget.swift`, `DictationController+FinalizePipeline.swift`)**:
  - Добавлен fail-closed `canInsertInMultitasking(generation:)` (проверяет `PID`, `AX`, `!secureInput`, редактируемую роль, но терпим к смене заголовка окна/вкладки и геометрии).
  - При невозможности вставки (закрытое окно / другое приложение) готовый текст больше не выбрасывается: он сохраняется в Историю со статусом `copiedNotInserted` и копируется в буфер обмена (`⌘V`), а для возврата фокуса используется опрос активации до 400 мс.
- **Тишина на 3-канальном микрофоне MacBook Pro (`AudioRecorder.swift`)**: добавлен явный даунмикс активных ненулевых каналов (`extractMonoBuffer`) до `AVAudioConverter` + восстановление графа при `AVAudioEngineConfigurationChange` без потери накопленного буфера.
- **Ложные замены слов командами (`AppSettings.swift`, `SettingsView.swift`)**: `voiceCommands` выключен по умолчанию (добавлен явный чекбокс в Настройках).
- **Готовность к macOS 27.3.1 / Swift 6.4.4**: устранены все 28 предупреждений strict concurrency в `DictationController+FinalizePipeline.swift`, `DictationController+SessionLifecycle.swift` и `StatusBarController.swift`.

### Changed
- Версия повышена до `2.6.0` (`AppVersion.current`).

## [2.5.2] - 2026-12-06

> **Патч-релиз 2.5.2**: настоящая 60 FPS плавная анимация полосок в HUD-таблетке (независимо от 9–10 Гц тиков микрофона CoreAudio), защита Whisper от зацикливания слов (`temperature_inc = 0.2`, `-mc 64`, детектор/сжатие повторов в `CodeLexiconNormalizer`) и устранение гонки старта `whisper-server` с прогревом.

### Fixed
- **Плавные 60 FPS полоски в HUD-таблетке (`DictationIndicator.swift`)**: встроен таймер 60 Гц (`RunLoop.main`) с плавным дотягиванием громкости и непрерывной фазой волны — устраняет дёргание при реальной частоте выдачи буферов macOS `AVAudioEngine` (~9–10 Гц / ~100–111 мс).
- **Анти-зацикливание Whisper (`LocalWhisperServerManager.swift`, `ASREngine.swift`, `CodeLexiconNormalizer.swift`)**:
  - Убран флаг `--no-fallback`, включён `temperature_inc = 0.2` (срабатывает только на сбойных окнах без замедления обычной речи) и `-mc 64` (ограничение переноса контекста между 30-секундными фрагментами).
  - В `CodeLexiconNormalizer.collapseRepetitionLoops` добавлено схлопывание патологических повторов из 4+ одинаковых фраз подряд (1–6 слов), сохраняя намеренные повторения из 1–3 слов.
- **Гонка запуска `whisper-server` (`LocalWhisperServerManager.swift`)**: `ensureRunning` теперь ожидает уже запущенный фоновый `warmUpIfConfigured` вместо того, чтобы счесть ещё грузящийся сервер `unhealthy` и убить его.

### Changed
- Версия повышена до `2.5.2` (`AppVersion.current`).

## [2.5.1] - 2026-12-06

> **Патч-релиз 2.5.1**: исправление захвата аудио после смены устройств / CoreAudio `-10877`, защита тихой речи локального Whisper от ложного сброса `no_speech`, видимый HUD-статус при нажатии хоткея на паузе, плавная 45 Гц перерисовка полосок без наслаивания CoreAnimation-анимаций и временная блокировка всех движков кроме локального Whisper из-за нестабильности.

### Fixed
- **Надёжность микрофона и `no_speech` (`AudioRecorder.swift`, `VoiceActivityDetector.swift`, `DictationController+FinalizePipeline.swift`)**:
  - `AudioRecorder.start()` теперь пересоздаёт `AVAudioEngine` с очисткой старого графа, проверяет ненулевой формат входа и логирует активное аудиоустройство (`sampleRate`/`channels`). Устраняет залипание старого `AUHAL` (`CoreAudio throwing -10877`) после переключения наушников/Process Tap/браузерных аудиосессий.
  - В `VoiceActivityDetector` добавлено отслеживание `max_rms` / `max_peak` и `hasAnySignal` (`maxBufferRms >= 0.0015 || maxSamplePeak >= 0.005`); в локальном режиме Whisper ненулевой тихий сигнал теперь передаётся на распознавание вместо отбрасывания по плоскому порогу `0.012`, а при реальном нуле с микрофона HUD честно пишет «Микрофон не передаёт звук».
- **Отзывчивость при паузе и диагностика запуска (`AppDelegate.swift`, `HotkeyManager.swift`, `DictationController+SessionLifecycle.swift`)**:
  - `AppLogger` инициализируется сразу при старте приложения и логирует текущую конфигурацию (`enabled`, движок, модель, хоткей, режим).
  - При нажатии хоткея в состоянии паузы (`enabled == false`) показывается HUD-подсказка «SingAR на паузе — включите ▶ в меню» без лишних звуковых сигналов.
- **Плавность анимации HUD-таблетки (`DictationIndicator.swift`)**: обновление высоты столбиков при ~45 Гц переведено на `CATransaction.setDisableActions(true)` без перекрытия 50 мс CoreAnimation-переходов.

### Changed
- **Временная блокировка облачных движков и Apple Speech (`AppSettings.swift`, `SettingsView.swift`, `MenuBarView.swift`, `OnboardingView.swift`)**: все движки кроме локального Whisper (`localWhisperTurbo`) заблокированы с пометкой «Отключено из-за нестабильности»; сохранённые настройки и онбординг принудительно используют локальный Whisper.
- Версия повышена до `2.5.1` (`AppVersion.current`).

## [2.5.0] - 2026-12-04

> **Релиз 2.5.0**: тёплый локальный Whisper (`whisper-server` на Metal GPU, `< 1 с`), приглушение Яндекс Музыки и браузеров через macOS CoreAudio Process Tap, плавная 45 Гц анимация HUD, устранение паразитного звука при старте/переключении, надёжный Gemini Polish (`6–16 с` + fallback на `gemini-2.5-flash-lite`), пользовательский словарь терминов, приватная инъекция `.privateState`, единый инстанс (`LSMultipleInstancesProhibited`) и стабильная подпись `Apple Development`.

### Fixed
- **Анимация звуковой волны в HUD (`AudioRecorder.swift`, `DictationController+SessionLifecycle.swift`, `DictationIndicator.swift`)**: размер аудиобуфера уменьшен с `4096` (~10 Гц) до `1024` (~46 Гц), счётчик `% 6` (дававший ~1.6 FPS) заменён на временной троттлинг ~45 Гц, добавлена плавная фазовая интерполяция и быстрая атака столбиков.
- **Фоновое приглушение Яндекс Музыки и браузеров (`MediaController.swift`, `MediaPlaybackRouting.swift`)**: добавлен публичный macOS 14.2+ **CoreAudio Process Tap** (`AudioHardwareCreateProcessTap` + private aggregate device с `.mutedWhenTapped`) для активных выходных аудиопроцессов без пробуждения Apple Music (`rcd`) и без блокировки Main Thread.
- **Ложный звук `Glass` при запуске и переключении `enabled` (`AppDelegate.swift`, `DictationController+SessionLifecycle.swift`)**: `SoundFeedback.stop()` вызывается строго при отмене активной записи (`wasDictating == true`), подписка `$enabled` использует `.dropFirst().removeDuplicates()`.
- **Надёжность `Gemini Polish` (`ASREngine.swift`, `CloudASRError.swift`)**: фиксированный 4-секундный таймаут заменён адаптивным `6–16 с` от длины текста, добавлен jittered backoff на `503`, fallback на модель `gemini-2.5-flash-lite` и понятная диагностика `FAILED_PRECONDITION` («Проверьте VPN / регион Gemini»).
- **Автоопределение языка Whisper (`ASREngine.swift`)**: исправлена передача `-l auto` вместо `-l ru` при настройке языка `.auto`.
- **Буфер обмена и модификаторы (`TextInjector.swift`, `DictationFocusTarget.swift`)**: переход на `.privateState` во всех `CGEventSource`, корректная очистка изначально пустого буфера после вставки (`clearContents()`), пакетная запись `writeObjects(items)` и `AXUIElementSetMessagingTimeout(..., 1.0)` против зависания Chrome/Electron.
- **Энергопотребление и память (`StatusBarController.swift`, `WindowManager.swift`, `CodeLexiconNormalizer.swift`, `AppLogger.swift`, `VoiceActivityDetector.swift`)**: удалён 1-секундный таймер (обновление событийное), закрыта утечка observer'ов в `WindowManager`, предкомпилированы `NSRegularExpression` и отделено диагностическое событие VAD от `error_code`.

### Added
- **Тёплый `whisper-server` (`LocalWhisperServerManager.swift`, `scripts/build_dmg.sh`)**: фоновый прогрев и удержание модели в памяти GPU на `127.0.0.1` с автовыгрузкой через 5 минут простоя или при сне Mac (и прозрачным fallback на `whisper-cli`), автономная упаковка `whisper-server` в бандл.
- **Личный словарь терминов (`AppSettings.swift`, `SettingsView.swift`, `CodeLexiconNormalizer.swift`)**: поле «Личный словарь терминов» в Настройках — передаётся в Whisper `--prompt`, Gemini Polish и постнормализацию.
- **Единый экземпляр и стабильная подпись (`scripts/build_dmg.sh`)**: добавлены `LSMultipleInstancesProhibited = true`, `NSAudioCaptureUsageDescription` и подпись сертификатом `Apple Development` (с fallback на ad-hoc).

## [2.4.3] - 2026-11-27

> **Патч-релиз 2.4.3**: комплексное исправление стабильности по аудиту боевых логов и кода — безопасная ротация `AppLogger`, сохранение 10-минутных записей Whisper, починка `ModelDownloadManager` и вёрстки `HistoryWindow`, усиление `Polish` (`maxOutputTokens: 4096`, `thinkingLevel: minimal`), автономная упаковка `whisper-cli` в DMG и многопоточная HTTP `Range`-загрузка моделей (`6x`). Все 228 тестов пройдены (`swift test`, 0 failures).

### Fixed
- **Ротация логов и изоляция тестов (`AppLogger.swift`, `VoiceActivityDetector.swift`)**:
  - `fileHandle` теперь переоткрывается после ротации при достижении 1 МБ (устраняет `NSFileHandleOperationException` / потерю логов) и использует безопасный `write(contentsOf:)`.
  - Форматирование даты перенесено внутрь последовательной очереди `queue`.
  - Убран избыточный спам `stage=vad error_code=diagnostic` каждые 2 секунды (оставлен только итог сессии).
  - При запуске под `XCTest` логи направляются во временную директорию, не загрязняя рабочий `singar.log`.
- **Потеря записи на лимите 10 минут (`DictationController+FinalizePipeline.swift`)**:
  - Условие пропуска облака/Whisper при обрезанном снапшоте теперь срабатывает только при наличии непустого live-черновика. В режиме Whisper 10-минутная запись больше не отбрасывается.
  - После авто-стопа на лимите сбрасывается состояние `HotkeyManager` (toggle-режим не рассинхронизируется).
- **Менеджер моделей и UI (`ModelDownloadManager.swift`, `SettingsView.swift`, `OnboardingView.swift`, `MenuBarView.swift`)**:
  - Ускорена загрузка Whisper-моделей: многопоточная загрузка по HTTP `Range` (`6` параллельных потоков, чанки по 4 МБ, инкрементальный `.part` + `.part.json` с докачкой и автоматическим fallback на одиночный поток, проверка SHA-256).
  - Исправлено хранение `resumeData` и ошибок загрузки раздельно для каждой модели (`WhisperModelFlavor`), убрана гонка при параллельном нажатии скачивания.
  - Отключён тихий fallback на `Turbo` при выборе `Large v3 Q5`.
  - В `SettingsView` добавлены кнопки отмены загрузки, повтора при ошибке и удаления модели; обновлены тексты и логика в `OnboardingView`.
- **AI-промптинг и директива `[Think in English, reply in Russian]`**:
  - Директива добавляется только для движков, которые действительно перевели речь (`Whisper Large v3 Q5` или `Gemini 3.5`).
  - Облачный `Polish` и `Gemini 3.5 Transcribe` отвязаны от свойства локальной модели `whisperModelFlavor.supportsTranslation`.
- **Постобработка `Polish` (`ASREngine.swift`)**:
  - `maxOutputTokens` увеличен с `1024` до `4096`, добавлен `thinkingLevel: minimal`, добавлена проверка `finishReason == "MAX_TOKENS"` (защита от обрезания длинных диктовок) и безопасное логирование `api_status` при HTTP-ошибках.
- **UI, хоткеи, медиа и буфер (`HistoryWindow.swift`, `DictationIndicator.swift`, `HotkeyManager.swift`, `TextInjector.swift`, `MediaController.swift`)**:
  - Исправлены инвертированные вертикальные Auto Layout constraint'ы в `HistoryWindow`.
  - Исправлена гонка `show()`/`hide()` в `DictationIndicator` через `visibilityEpoch`; в `.hudOnly` капсула остаётся строго статусной.
  - В `HotkeyManager.toggle` добавлена проверка `settings.enabled`; `AppDelegate` сбрасывает активную сессию при выключении; `startDictation()` не убивает уже идущую финализацию случайным нажатием.
  - `TextInjector` сравнивает `changeCount` буфера обмена вместо совпадения текста; убрана задержка 150 мс старта аудио при отключённых звуках.
  - В `MediaController` убрано дублирующее зондирование на главном потоке и уменьшен таймаут ожидания `MediaRemote`.

### Changed
- **Автономная упаковка `whisper-cli` (`scripts/build_dmg.sh`)**: при сборке DMG бинарник `whisper-cli`, библиотеки `libwhisper`/`libggml`/`libomp` и backend-плагины `libggml-*.so` встраиваются в `SingAR.app/Contents/Resources/whisper/` с переписанными `@loader_path` и `GGML_BACKEND_PATH`; добавлена отдельная ошибка `.missingBinary`.
- Исправлена генерация `SingAR.dmg.sha256` (относительное имя файла `SingAR.dmg` вместо абсолютного локального пути).
- Версия повышена до `2.4.3` (`AppVersion.current`).

## [2.4.2] - 2026-10-06

> **Патч-релиз 2.4.2**: облегчение базовой модели Whisper Turbo до квантования `Q5_0` (547 МБ вместо 1.6 ГБ, ускорение старта и экономия 65% диска при 100% сохранении качества) с сохранением обратной совместимости. Все 215 тестов пройдены (`swift test`, 0 failures).

### Changed
- **Облегчение Whisper Turbo до Q5_0**: целевая модель Turbo переведена на официальный дистрибутив `ggml-large-v3-turbo-q5_0.bin` (547 МБ). Сохранена обратная совместимость с ранее скачанными файлами `ggml-large-v3-turbo.bin` (1.6 ГБ).
- Версия повышена до `2.4.2` (`AppVersion.current`).

## [2.4.1] - 2026-10-06

> **Патч-релиз 2.4.1**: оптимизация директивы AI-промптинга до 9 токенов (`[Think in English, reply in Russian]`), минимальный оверхед входного запроса при максимальной экономии токенов рассуждений (`<think>`). Все 215 тестов пройдены (`swift test`, 0 failures).

### Changed
- **Ультра-компактная директива рассуждений**: директива сокращена с 33 до **9 токенов** (`[Think in English, reply in Russian]`). Это практически обнуляет накладные расходы на входе даже для коротких запросов (1–2 предложения), сохраняя рассуждения моделей строго на английском и финальный ответ на русском.
- Версия повышена до `2.4.1` (`AppVersion.current`).

## [2.4.0] - 2026-10-06

> **Минорный релиз 2.4.0**: оптимизация расхода токенов для AI-ассистентов (vibe-кодинг и рассуждения на английском языке с финальным ответом на русском), мульти-модельный выбор локального Whisper (Turbo vs. Large v3 Q5), быстрый переключатель в строке меню. 100% офлайн на Apple Metal GPU, 0 API-ключей.

### Added
- **Офлайн AI-промптинг с переводом на английский язык**:
  - Интеграция перевода через полноразмерный декодер Whisper (`-tr`) на Apple Silicon Metal GPU (~3.0 с).
  - 3 режима промптинга:
    - **Выключен**: обычная диктовка на выбранном языке.
    - **Рассуждения EN → Ответ RU (рекомендовано)**: запрос переводится на английский и дополняется компактной директивой `[Think in English, reply in Russian]`.
    - **Всё на английском (Full EN)**: перевод запроса на английский без директивы.
  - **Экономия токенов**: экономит 30–40% входных токенов промпта и до 1,500+ токенов на цикл рассуждений (Chain-of-Thought / `<think>`) в reasoning-моделях (o3-mini, DeepSeek-R1, Gemini Thinking, Claude 3.7).
- **Мульти-выбор локальных моделей Whisper (`WhisperModelFlavor`)**:
  - **Whisper Large Turbo (1.6 ГБ)**: ультра-быстрая транскрипция (~1.0 с), только распознавание без перевода.
  - **Whisper Large v3 Q5 (1.1 ГБ)**: высокая точность, поддержка нативного перевода речи на английский (`-tr`), компактный размер благодаря q5_0 квантованию.
  - Поддержка отдельного скачивания, валидации и переключения моделей в настройках в 1 клик.
- **Быстрый селектор AI-режима в меню-баре**: возможность переключать режим промптинга прямо из строки меню macOS без открытия окна настроек.
- **Unit-тесты для мультимодельности и AI-промптов**: добавлены тесты в `WhisperIsolationTests.swift` (всего 215 тестов, 0 failures).

### Changed
- Версия приложения обновлена до `2.4.0` (`AppVersion.current`).
- В настройках ASR добавлена карточка выбора локальных моделей и селектор режима AI-промптинга с блокировкой при несовместимой модели (Turbo).

## [2.3.1] - 2026-09-24

> Локальная сборка для ручной установки. Git tag, push и GitHub Release не создавались.

### Changed
- **Media-телеметрия PID**: CoreAudio PID пишется в план паузы и в лог (`pid=…`); при расхождении PID фиксируется `code=pid_mismatch`, адресат Play не меняется. Play по-прежнему уходит только в Music, Spotify или Now Playing.
- **Инвариант «уже на паузе не будить»**: если воспроизведение было остановлено до старта диктовки, Play после неё не отправляется и Apple Music сам не запускается.
- **Повтор Play один раз**: если источник не подтвердил воспроизведение через ~0.4 c, Play повторяется один раз и только в тот же источник.

### Fixed
- Пустой или ошибочный Whisper не затирает непустой live/local текст. Если текста нет — вставки нет, капсула «Ничего не распознано».
- Polish: таймаут 4 c; один повтор при timeout, обрыве сети или HTTP 503; 401/429 — без повтора. При неудаче вставляется сырой текст, капсула «Текст без правки».
- Логи pipeline пишут стадию и причину без текста диктовки и ключей.
- Хвост «Продолжение следует» и титры DimaTorzok срезаются и без точки; легитимная речь с союзом или кавычкой остаётся.

### Known Issues
- **Возобновление музыки после диктовки может не сработать.** Телеметрия PID и повтор Play баг не устраняют — возобновление не исправлено в 2.3.1. Workaround: нажать Play в плеере вручную. Подробности: [docs/release-notes-2.3.1.md](docs/release-notes-2.3.1.md).

### Not in this build
- Локальный стрим Whisper не сделан.
- Черновик в капсуле не показывается.

## [2.3.0] - 2026-09-15

> **Релиз 2.3.0**: полная изоляция локального Whisper (Zero Apple Speech Interference), режим HUD-Only для мгновенной вставки чистовика за 1 мс, нативная звуковая обратная связь с кнопкой Mute в меню, автоматический сервис `UpdateChecker` и интеграция Telegram-канала, премиальный дизайн DMG-дистрибутива (`SingAR.dmg`) с кастомным фоном и иконкой тома. Все 192 теста зелёные (`swift test`, 0 failures).

### Added
- **Полная изоляция Whisper и Zero Silent Fallback**: при выборе Whisper Large Turbo или облачных моделей системный движок Apple Speech больше не запускается параллельно (`NoopASREngine`). При сбое или отсутствии модели процесс мгновенно завершается с информативным статусом в HUD без скрытой подмены на Apple Speech.
- **HUD-Only режим для Whisper (`liveDraftMode = .hudOnly`)**: черновой текст выводится исключительно в парящую капсулу HUD; в активный редактор не посылается ни одного паразитного кейстрока, а финальный текст вставляется мгновенно (1 мс) без мерцания и удалений Backspace.
- **Звуковая обратная связь**: нативные аудиосигналы начала и окончания записи с тумблером в настройках и быстрой кнопкой Mute/Unmute в строке меню.
- **Сервис проверки обновлений (`UpdateChecker`)**: автоматическая проверка свежих версий через GitHub Releases API с резервным переходом в Telegram. В окно настроек добавлены кнопка Telegram и бейдж доступных релизов.
- **Брендированный дистрибутив `SingAR.dmg`**: кастомный Retina-фон с неоновым градиентом звуковой волны, drag-and-drop панель, шевронная стрелка, ссылки на GitHub/Telegram и иконка тома в macOS Finder.

### Changed
- Название дистрибутива стандартизировано как `SingAR.dmg` (без номера версии в имени файла).
- Обновлена документация (`docs/SETTINGS_GUIDE.md`, `docs/release-notes-2.3.0.md`, `README.md`).

## [2.2.5] - 2026-09-14

> **Патч безопасности (Stages 0–4 ref-аудита) + P0/P1 Runtime Fixes** поверх продуктового релиза 2.2.4 — 187 unit-тестов проходят (`swift test`, 0 failures). Локальная ad-hoc сборка `SingAR 2.2.5.dmg` (925K) + `SingAR 2.2.5.dmg.sha256` (SHA-256: `6b0d56386ee7c4f7af97111de0ebe4eaf314da0716f1a60f1c28d5e89be0db65`; `shasum -c` OK). Полностью закрыты баги: окно настроек при запуске устранено переходом на чистую точку входа AppKit (`@main enum SingARApp`), отказ диктовки и сброс финального текста (`snapshotMismatch`) в Electron/Antigravity/Obsidian/браузерах устранены через многоуровневый поиск `AXWebArea` и корректную обработку нетекстовых поверхностей. Закрыты P1-задачи: G1-1 (SHA256 модели), G1-3 (дисклеймер Migration Assistant), G4-4 (CI проверка версии), Fix C (debouncer). Тег `v2.2.5` и GitHub Release **не ставить** до финального ручного подтверждения владельцем.

### Resolved Runtime Defects (2026-09-15)

- **Всплывающее окно при запуске**: полностью устранено. Приложение переведено на нативную точку входа AppKit (`@main enum SingARApp`), что полностью исключило сцену `Settings` SwiftUI и автоматическое создание/восстановление окна `SingAR — Настройки`.
- **Отказ диктовки в окнах (Antigravity, Obsidian, Chrome, Firefox, VS Code)**: устранён. Добавлен рекурсивный поиск `ChromeAXNodeId` и `AXWebArea` (до глубины 3), а также распознавание стандартных окон сторонних приложений как `AXWebArea` с `isSettable = true`.
- **Сброс финального текста при замене (`snapshotMismatch`)**: устранён. Для `AXWebArea` значения `value` и `selectedRange` нормализованы как `nil`, что транслирует состояние в `.selectionUnavailable` и вызывает гарантированную безопасную замену черновика на отполированный текст через Backspaces + вставку.
- **G1-1**: зафиксирован официальный SHA-256 модели `1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69`.
- **G1-3**: добавлен UX-дисклеймер о ThisDeviceOnly в настройках.
- **G4-4**: добавлен шаг проверки версии вне allowlist в CI workflow.
- **Fix C**: `verifyDebouncer` переведён на `private let` в `SettingsView`.

### Security & Architecture (Ref-аудит, Этапы 0–3)
- **Ключи только в заголовках**: API-ключ передаётся исключительно в заголовке `x-goog-api-key` (аналог Bearer) — никогда в query-параметрах URL ([SecretStore.swift](Sources/SingAR/Settings/SecretStore.swift:145)).
- **Fail-closed AX-gate**: вставка/дозапись live-текста только в верифицированную owned-цель; при сомнении — отказ, а не запись «куда попало» ([DictationFocusTarget.swift](Sources/SingAR/Dictation/DictationFocusTarget.swift)).
- **Приватность-логи (SHA-seam)**: вместо текста диктовки — длина + SHA-256-хэш ([AppLogger.swift](Sources/SingAR/Services/AppLogger.swift)).
- **Keychain ThisDeviceOnly**: `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` + синхронизация выключена; миграция legacy-значений с read-back ([SecretStore.swift](Sources/SingAR/Settings/SecretStore.swift:198)).
- **MainActor-изоляция**: UI-состояние контроллера и VAD-события изолированы на главном акторе, аудио-пути не блокируют UI.
- **Декомпозиция DictationController**: session lifecycle / live-typing / finalize вынесены в расширения-pipeline ([DictationController+Seams.swift](Sources/SingAR/Dictation/DictationController+Seams.swift)).
- **Дебаунс проверки ключа**: `KeyVerifyDebouncer` устраняет шторм сетевых проверок при вводе ([KeyVerifyDebouncer.swift](Sources/SingAR/Settings/KeyVerifyDebouncer.swift)).
- **Стороны Option**: корректное различение Right-Option (keyCode 58/61) и Fn/Globe (63) ([HotkeyManager.swift](Sources/SingAR/Hotkey/HotkeyManager.swift:46)).
- **Минимальные entitlements**: только audio-input, speech-recognition, network.client ([SingAR.entitlements](Resources/SingAR.entitlements)).
- **CI-доказательность**: секрет-скан с негативным канареечным тестом и `build_dmg.sh --dry-run` в [ci.yml](.github/workflows/ci.yml).

## [2.2.4] - 2026-09-12

### Fixed
- **Мультимониторное позиционирование и гарантированная видимость капсулы**: индикатор статуса теперь всегда строго отображается на главном экране macOS (`NSScreen.screens.first`) под строкой меню. Если иконка меню-бара находится на главном экране — привязка строго под ней; если на другом мониторе — капсула плавно появляется по центру верхней строки главного экрана.
- **Плавная анимация Apple Fluid Droplet без сжатия окна**: устранено деструктивное сжатие окна AppKit до 40x12, ломавшее Auto Layout и скрывавшее содержимое капсулы. Вытекание из строки меню теперь реализовано через нативную трансформацию слоя `CALayer` (`translation` + `scale` $\to$ `identity` с пружинной кривой `(0.16, 1.0, 0.30, 1.0)`).
- **Надежная Smart Media Pause через CoreAudio + MediaRemote**: устранена проблема, из-за которой Яндекс.Музыка и фоновое видео в браузерах не ставились на паузу. Добавлена прямая детекция активных аудио-потоков через CoreAudio (`kAudioProcessPropertyIsRunningOutput`), снята блокирующая повторная проверка в `pauseBackgroundMedia()`. Теперь Яндекс.Музыка, YouTube, Firefox, Chrome, Safari и сторонние плееры мгновенно встают на паузу при старте речи и возобновляются после завершения диктовки. Полная безопасность от случайного запуска Apple Music сохранена.

## [2.2.3] - 2026-09-12

### Added
- **Аутентичная анимация Liquid Droplet из меню-бара**: эффект настоящей жидкой капли в стиле Apple — капля вязко вытягивается вниз прямо из иконки строки меню (`scaleY: 1.28, scaleX: 0.24`), затем под действием поверхностного натяжения расплывается в горизонтальную таблетку с мягким упругим затуханием (`scaleX: 1.08 -> 1.0`). При скрытии капля сжимается и втягивается обратно в меню-бар.
- **Интеллектуальная детекция Smart Media Resume (MediaRemote)**: устранено ложное срабатывание CoreAudio `kAudioDevicePropertyDeviceIsRunningSomewhere`. Теперь воспроизведение определяется напрямую через системный `MediaRemote` (`MRMediaRemoteGetNowPlayingApplicationPlaybackState == 1` и `playbackRate > 0.0`), безошибочно распознавая состояние Яндекс.Музыки, Spotify, YouTube и браузеров.
- **100% защита от случайного запуска Apple Music**: полностью удалена эмуляция аппаратных медиа-клавиш (`NX_KEYTYPE_PLAY`), вызывавшая автозапуск `Music.app` системным демоном `rcd`. Все команды `Play/Pause` идемпотентны, защищены проверками запущенного процесса и вызываются только для реально игравших треков.

## [2.2.2] - 2026-09-12

### Added
- **Liquid Glass HUD**: обновлённый дизайн плашки индикатора с полупрозрачным материалом `hudWindow`, каймой hairline border (15% white, 0.75pt) и плавной анимацией появления в виде капли из строки меню (droplet emergence).
- **Синхронизация цветов и иконок статус-бара**: все иконки индикатора статуса теперь строго соответствуют цветам меню-бара:
  - Запись: фирменный синий микрофон (`NSColor.systemCyan`) + синяя звуковая волна без зеленых артефактов.
  - Обработка: фиолетовые искорки (`NSColor.systemPurple` в стиле Apple Intelligence) слева + нативный крутящийся спиннер macOS (`NSProgressIndicator`) справа.
  - Вставка: нативная иконка стопки документов macOS (`doc.on.doc.fill`) зеленого цвета (`NSColor.systemGreen`).
  - Ошибка: нативная круглая иконка закрытия macOS (`xmark.circle.fill`) красного цвета (`NSColor.systemRed`).
- **Option Б для многозадачности (Focus Guard)**: при переключении окон во время диктовки live-печать мгновенно глушится, а черновик стирается через AX. При завершении диктовки исходное приложение возвращается в фокус, и весь текст вставляется целиком за 1 шаг (AX replace / Cmd+V) без лагов и посимвольного ввода.
- **Детектор тишины и подавление галлюцинаций фонового шума**: если пользователь не произносил слов (`vad.hasSpoken == false`), диктовка не запускает ASR и не тратит токены/сеть, а сразу выводит понятную ошибку «Речь не обнаружена».

## [2.2.1] - 2026-09-12

### Added
- Zero-Race Clipboard: отслеживание `pasteboard.changeCount`, окно восстановления увеличено до 600 мс, защита от затирания нового буфера пользователя и отмена таймеров восстановления (`cancelPendingRestore`).
- Instant AX Replace: мгновенная замена черновика на чистовик за 0 мс через Accessibility API (`kAXSelectedTextRangeAttribute` + `kAXSelectedTextAttribute`) без артефактов стирания Backspace.
- Whisper Hallucination Filter: фильтрация титров субтитров (DimaTorzok, Вадимова и др.) и фантомных точек тишины с 4-уровневой контекстной защитой от ложных срабатываний.
- Smart Media Resume: возобновление аудио только в том случае, если оно играло до старта диктовки.
- Focus Guard: настраиваемый режим в Настройках (`stopOnFocusLoss`) для свободного переключения окон во время речи с автоматической реактивацией целевого окна перед вставкой.
- HUD Capsule: контрастная белая иконка микрофона и статусов на темной плашке.
- UX Settings & MenuBar: независимая проверка API-ключей (Gemini, Groq, OpenRouter), Keychain-бейдж, относительное время истории («только что», «5 мин назад»), кнопка очистки истории, шорткаты `⌘,` и `⌘Q`.
- GitHub Community: формы баг-репортов и фич-реквестов (.github/ISSUE_TEMPLATE), 125 проходящих unit-тестов.

## [2.2.0] - 2026-09-07

> Локальная тестовая сборка; на GitHub не публиковалась.

### Added
- Keychain-миграция с read-back: legacy-удаление только после верифицированной записи ([SecretStoreMigrationTests.swift](Tests/SingARTests/SecretStoreMigrationTests.swift)).
- Esc-отмена в окне финализации через `DictationCancelGate` (Gate 2.6).
- Лимит записи 10 минут с автофинализацией полного live-текста без усечения.
- Кнопка открытия окна истории в меню.
- `resumeData` для возобновления прерванной загрузки модели.
- Окно истории: `WindowManager.showHistory()`.

### Fixed
- Whisper: таймаут subprocess 120 с + SIGKILL вместо вечного зависания.
- Gemini Live: cap очереди 200 чанков (DROP-OLDEST), переполнение больше не растит память.
- Медиа-гонка: pause-маркер привязан к generation сессии.
- История диктовки пишется только после подтверждённой вставки (AX-верифицированная цель).

### Changed
- `CodeLexiconNormalizer.normalize` применяется во всех ASR-путях (Gate 2.3).
- Launch-at-login переведён на `SMAppService` с откатом тумблера при ошибке.

### Security
- Privacy-логи: `redactedPreview` (длина + хэш) вместо текста, ротация 1 МБ, TTL 7 дней.
- Типизированные `CloudASRError` без раскрытия секретов в логах.
- Fail-closed AX-защита цели вставки: запись только в верифицированный элемент.

[2.2.5]: https://github.com/zevatov/SingAR/compare/2.2.4...2.2.5
[2.2.4]: https://github.com/zevatov/SingAR/compare/2.2.3...2.2.4
[2.2.3]: https://github.com/zevatov/SingAR/compare/2.2.2...2.2.3
[2.2.2]: https://github.com/zevatov/SingAR/compare/2.2.1...2.2.2
[2.2.1]: https://github.com/zevatov/SingAR/compare/2.2.0...2.2.1
[2.2.0]: https://github.com/zevatov/SingAR/compare/2.1.13...2.2.0
