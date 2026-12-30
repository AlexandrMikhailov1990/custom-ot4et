# DJI Live Bridge

iOS-приложение (iPhone/iPad, iOS 16+) для прямых эфиров с DJI-камер (Osmo Pocket 3, Osmo Action) и камеры iPhone на **Twitch, YouTube Live, VK Видео Live** и произвольные RTMP-серверы — включая **мультистрим на до 3 платформ одновременно** с кодированием видео один раз.

Реализация ТЗ «DJI Live Bridge» (v1.0): SwiftUI + VideoToolbox + собственный RTMP/RTMPS-клиент на Network.framework. Камера DJI подключается **без DJI Mobile SDK и регистрации разработчика** — по реверс-инжиниринговому BLE-протоколу DUML (см. раздел ниже).

---

## Что реализовано

| Возможность ТЗ | Статус | Где |
|---|---|---|
| F-01 Обнаружение DJI по BLE/Wi-Fi | ✅ Реализовано без SDK | `Capture/DJIBLEProtocol.swift` + `DJICameraBridge.swift` (DUML поверх BLE), онбординг запрашивает Bluetooth |
| F-02 Захват видео | ✅ Вариант B: камера iPhone / Mock; Вариант A: прямой RTMP с камеры при подключённом SDK | `Capture/*`, `StreamSession.startDirectMode` |
| F-03 Превью ≤500 мс | ✅ | `UI/LiveView`, `Components.CapturePreviewView`, `StreamSession.previewImage` |
| F-04 Назначения, до 3, ручной ввод + OAuth | ✅ вручную; OAuth — Twitch/YouTube при заданных Client ID | `UI/DestinationEditView`, `Platforms/PlatformService` |
| F-05 Twitch/YouTube/VK/кастомный RTMP, RTMPS | ✅ (RTMPS — собственный TLS на Network.framework) | `Streaming/RTMPClient`, `Models/StreamModels` |
| F-06 Пресеты качества, GOP 2 с, адаптивный битрейт | ✅ | `QualityPreset`, `AdaptiveBitrateController`, thermal-state |
| F-07 Мультистрим: encode once + fan-out, независимые переподключения | ✅ | `StreamSession`, `RTMPClient` (backoff до 5 попыток, 1→15 с) |
| F-08 Двухшаговый старт, статусы по назначениям, пауза одного назначения | ✅ | `UI/HomeView`, `UI/LiveView` |
| F-09/F-10 Аудио: камера / микрофон iPhone / микс, mute | ✅ (микрофон iPhone; аудио камеры — при подключённом SDK) | `Capture/MicCapture`, `Encoding/AudioEncoder`, микшер в `StreamSession` |
| F-11 Экраны: онбординг, главный, назначение, эфир, настройки | ✅ | `UI/*` |
| F-12 Цветовая индикация, предупреждения (заряд/перегрев/переподключение) | ✅ | `Components.StatusDot`, `StreamSession.refreshWarnings` |
| F-13 Локальная запись эфира | ❌ Phase 2 | — |
| F-14 Единый чат всех площадок + оверлей | ✅ Twitch IRC, YouTube Live Chat API, VK polling, custom JSON; оверлей поверх превью, отправка во все чаты | `Core/UnifiedChatCenter`, `Platforms/TwitchChatProvider`, `Platforms/PollingChatProviders`, `UI/UnifiedChatView` |
| Озвучка сообщений чата голосом (вкл/выкл) | ✅ AVSpeechSynthesizer, очередь, имя автора, скорость/голос, пропуск команд и backlog | `Core/ChatSpeechAnnouncer` |
| F-15 Внешние микрофоны USB-C/Lightning | ✅ через AVAudioEngine (системный аудиомаршрут) | `Capture/MicCapture` |
| 5.3 Stream key только в Keychain, без логирования | ✅ | `Core/KeychainService` (`AfterFirstUnlockThisDeviceOnly`), маскирование URL в логах |
| 5.5 Локализация RU+EN | ✅ String Catalog (43 строки) | `Resources/Localizable.xcstrings` |

Полный RTMP publish-цикл реализован с нуля: handshake (C0/C1–S0/S1/S2–C2), AMF0-команды `connect/createStream/publish` с ожиданием статусов сервера, чанкинг fmt0/fmt3 с extended timestamp, парсинг входящих сообщений (Set Chunk Size, статусы), переподключения с экспоненциальной задержкой. Кодирование — аппаратный H.264 (VideoToolbox, high profile, без B-frames для низкой задержки) и AAC-LC (AudioConverter) строго по требованиям Twitch/VK (ключевой кадр каждые 2 с).

## Единый чат всех площадок и голосовая озвучка

Чат стрима теперь собирается в **одну ленту** со всех включённых назначений: на экране эфира — панель «Единый чат» с бейджами площадок (Twitch — фиолетовый, YouTube — красный, VK — синий), фильтром Все/Twitch/YouTube/VK и оверлеем последних сообщений поверх превью. Отдельно по каждой площадке виден статус подключения (подключён / переподключение / нужна настройка).

**Озвучка (вкл/выкл)** — большой зелёный переключатель прямо в панели чата, плюс те же опции на главном экране и в Настройках: произносить ли имя автора, скорость речи, женский/мужской голос, пропускать ли бот-команды `!…`, озвучивать ли только в эфире. При включении каждое новое (не «историческое» на момент подключения) сообщение произносится голосом через AVSpeechSynthesizer локально на iPhone — стример слышит чат, не глядя в экран; в аудиопоток эфира TTS не подмешивается. Донаты (SuperChat) идут в начало очереди, есть кнопка «Пропустить» и проверка голоса тестовой фразой.

Как читается каждая площадка:

| Площадка | Чтение | Отправка из приложения |
|---|---|---|
| Twitch | IRC WebSocket `wss://irc-ws.chat.twitch.tv:443`, анонимный вход `justinfan…` — токен не нужен, нужен только логин канала в назначении. Обрабатываются рейды/подписки (USERNOTICE), удаления (CLEARMSG/CLEARCHAT) | Да, если сделан OAuth с правами `chat:read/chat:edit` (токен в Keychain, обновляется по refresh) |
| YouTube | Официальный Live Chat API: `liveChatId` находится автоматически (`liveBroadcasts?mine=true`), сообщения — polling по `nextPageToken` с паузой `pollingIntervalMillis`. Нужен OAuth-доступ (как для ключа стрима) | Да (`liveChat/messages.insert`, scope `youtube.force-ssl`) |
| VK Видео Live | Публичный polling `api.live.vkvideo.ru/v1/blog/<ник>/public_video_stream/chat` (~2,5 с), анонимно. В назначении укажите ник канала или ссылку `live.vkvideo.ru/ник` | Нет (только чтение): публичного способа писать от имени канала нет |
| Custom/Restream | Polling GET JSON-эндпоинта из назначения (`[{"id":"1","author":"A","text":"hi"}]` или `{"messages":[...]}`) | Нет |

Настройка канала чата — в редакторе каждого назначения (секция «Единый чат этой площадки»: логин Twitch, ник VK, опционально Live Chat ID YouTube, URL JSON для custom). После OAuth Twitch/YouTube идентификатор и токены подставляются/сохраняются автоматически. Для проверки без настоящих аккаунтов есть **демо-сообщения** (тумблер в секции чата на главном экране и кнопка тестового сообщения).

## Архитектура

```
┌─────────────────┐   ┌──────────────────┐   ┌──────────────────┐
│ DJI Camera      │──▶│ Capture Layer    │──▶│ Encoder (1×)     │
│ (Wi-Fi/BLE)     │   │ DJI MSDK /       │   │ VideoToolbox H.264│
│ или iPhone/Mock │   │ AVFoundation     │   │ AudioConverter AAC│
└─────────────────┘   └──────────────────┘   └────────┬─────────┘
                                                      │ FLV-теги
                              ┌───────────────────────┘
                              ▼
                    ┌──────────────────┐
                    │ RTMPMuxer fan-out│  StreamSession: один кодер,
                    │ (по клиенту на   │  отдельный RTMPClient на каждое
                    │  назначение)     │  назначение, свой backoff
                    └────────┬─────────┘
              ┌──────────────┼──────────────┐
              ▼              ▼              ▼
           Twitch        YouTube        VK / свой сервер
        (rtmp/rtmps)   (rtmps:443)      (rtmp:1935)
```

Ключевые модули: `Capture/CameraBridge.swift` (протокол источника видео), `Encoding/VideoEncoder.swift` (+ Annex B→AVCC парсер), `Encoding/AudioEncoder.swift`, `Streaming/RTMPClient.swift` (RTMP+RTMPS), `Streaming/StreamSession.swift` (оркестрация, мониторинг, адаптация битрейта и thermal), `Core/` (AMF0, Keychain, backoff, хранилище назначений), `Platforms/PlatformService.swift` (OAuth Twitch/YouTube, проверка доступности endpoint).

**Гибрид (ТЗ §6.3):** для «DJI + одно назначение» при подключённом SDK используется прямой RTMP с камеры через `DJILiveStreamManager` (iPhone — только пульт, нулевая нагрузка кодера). Для мультистрима и RTMPS — локальный захват и собственный кодер с веерной рассылкой готового потока.

## Сборка и запуск

**Требования:** macOS, Xcode 16+, iOS 16+ (рекомендуется 17+).

1. Откройте `DJILiveBridge.xcodeproj`.
2. Выберите таргет **DJILiveBridge → Signing & Capabilities** и укажите свою команду (Team).
3. Запустите на симуляторе или устройстве.

### Быстрая проверка без камер и платформ (Mock + локальный RTMP)

1. Поднимите локальный RTMP-сервер, например nginx-rtmp:
   ```bash
   docker run -d -p 1935:1935 -p 8080:80 --name rtmplive alfg/nginx-rtmp
   ```
   или ffmpeg в режиме листенера:
   ```bash
   ffmpeg -f flv -listen 1 -i rtmp://0.0.0.0:1935/live/key -c copy out.flv
   ```
2. В приложении: источник видео — **Mock**, аудио — **Микрофон iPhone** (или «Без звука» в симуляторе), назначение «Другой RTMP-сервер» с URL `rtmp://<IP-вашего-mac>/live` и любым ключом (в симуляторе — `rtmp://127.0.0.1/live`).
   Кнопка «Проверить соединение» делает TCP-проверку хоста.
3. «В эфир» → подтвердить. В логе сервера должны пойти пакеты; картинка — анимированный градиент Mock-камеры.
4. Юнит-тесты: ⌘U (AMF0, backoff, пресеты, URL назначений, Annex B→AVCC, адаптивный битрейт, FLV-теги).

## Скачивание и обновление без потери настроек

### Публичная ссылка (GitHub Releases)

Каждая сборка по тегу `v*` публикуется как GitHub Release с неподписанным IPA:

- страница релизов: `https://github.com/AlexandrMikhailov1990/custom-ot4et/releases`
- прямой файл (v0.1.0): `https://github.com/AlexandrMikhailov1990/custom-ot4et/releases/download/v0.1.0/DJILiveBridge.ipa`
- собирается автоматически при каждом push и по тегам `v*` (CI зелёный с v0.1.0)

CI (`.github/workflows/build-ipa.yml`, macOS-раннер GitHub) собирает IPA при каждом push и публикует релиз по тегам `v*`. IPA неподписанный: установите его любым сайдлоадером (AltStore / SideStore / Sideloadly) — он подпишет приложение вашим Apple ID (подписка на 7 дней у бесплатного аккаунта продлевается автоматически тем же сайдлоадером).

### Обновление приложения без переустановки и потери настроек

Настройки переживают обновление «поверх», если соблюдены три условия — все уже выполнены в проекте:

1. **bundle ID не меняется** (`com.djilivebridge.app` в `project.pbxproj`) — iOS считает новую версию тем же приложением;
2. **подписывающий team тот же** (тот же Apple ID в сайдлоадере / тот же разработчик в TestFlight);
3. приложение перед обновлением **не удалять** (удаление сносит данные).

Что сохраняется: назначения и все настройки (UserDefaults), stream keys и OAuth-токены (Keychain, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`), пароль Wi-Fi камеры DJI (Keychain). Версия бампается тегом (`v0.2.0` → MARKETING_VERSION), номер сборки растёт автоматически (run number CI).

### Альтернатива без сайдлоадеров: TestFlight

Если у вас платный аккаунт Apple Developer Program ($99/год), правильная «публичная ссылка» — TestFlight: ссылку можно отправить кому угодно, обновления прилетают в TestFlight одним тапом поверх, настройки сохраняются. Для этого нужна подписанная дистрибутивная сборка — собирается из этого же проекта в Xcode (Archive → App Store Connect) и загружается в App Store Connect; секреты/сертификаты в репозиторий не кладутся.

## Веб-версия (PWA) — без установки на телефон

Папка `pwa/` — полноценное веб-приложение: камера телефона, эфир по WebRTC (WHIP), запись в файл и объединённый чат с озвучкой. Открывается по публичной ссылке, на iPhone добавляется на экран «Домой» через Safari → «Поделиться» → «На экран „Домой“» — без AltStore, подписей и 7‑дневных сроков.

- **Сейчас работает (CDN jsDelivr, версия по коммиту):** `https://cdn.jsdelivr.net/gh/AlexandrMikhailov1990/custom-ot4et@3b0142b01a684c2789112d71f75db879b4c9927f/pwa/index.html`
- **Постоянный адрес (GitHub Pages):** `https://alexandrmikhailov1990.github.io/custom-ot4et/` — деплой настроен workflow `deploy-pwa.yml`, но сайт Pages нужно один раз включить в Settings репозитория → Pages → Source: **GitHub Actions** (токен CI не имеет прав создавать сайт). После включения следующий push в `pwa/**` опубликует сайт автоматически.

Честные ограничения браузера (важно): прямой RTMP на Twitch/YouTube/VK из браузера невозможен — эфир идёт по WHIP на сервер-посредник (например, бесплатный MediaMTX одной docker-командой, дальше он пересылает поток на площадки по RTMP) либо записывается в файл на телефон. Камера DJI по Bluetooth в мобильном браузере недоступна (нет Web Bluetooth на iOS). Ключи/токены веб-версия хранит в localStorage браузера — не используйте её на чужих устройствах. Полный сценарий (мультистрим, DJI, Keychain) — нативное приложение выше.

## Подключение DJI-камеры без регистрации разработчика (F-01/F-02, Вариант A)

DJI Mobile SDK **не используется и не требуется**: регистрация приложения в DJI, App Key и framework не нужны. Камера управляется по BLE-протоколу DUML — той же открытой реверс-инжиниринговой спецификации, которой пользуются проекты сообщества (KevinCowleys/osmo-live на Go, yigitkonur/lib-osmo-ble). Swift-реализация фрейминга (CRC8/CRC16, команды) — в `Capture/DJIBLEProtocol.swift`, стейт-машина сопряжения и стрима — в `Capture/DJICameraBridge.swift` (`DJIBLESession`). Контрольные векторы пакетов в тестах `DJIBLETests` сверены байт-в-байт с Go-реализацией.

Как это работает:

1. На главном экране выберите источником «Камера DJI» → «Найти камеры DJI» → выберите камеру (Osmo Pocket 3, Osmo Action 3/4/5 Pro/6 определяются по BLE advertisement) → подтвердите сопряжение на экране камеры.
2. Укажите **SSID и пароль Wi-Fi**: после команды камера сама выходит в эту сеть (сеть должна иметь доступ в интернет до RTMP-сервера).
3. «В эфир» → команда старта RTMP прямо камере: камера сама кодирует видео и шлёт `rtmp://` на выбранное назначение. iPhone остаётся только пультом сопряжения/старта и экраном состояния (батарея камеры читается из BLE push-телеметрии).

Ограничения прямого пути камеры:

- **Одно назначение.** Камера шлёт один RTMP-поток сама. Мультистрим на 2–3 площадки — только камерой iPhone (или USB-камерой на iPad, см. ниже): приложение при выборе DJI + нескольких назначений сразу покажет объясняющую ошибку.
- Только `rtmp://` (не RTMPS) — ограничение прошивки камеры.
- USB UVC-веб-камера (Pocket 3 в режиме веб-камеры) как источник кадров поддерживается **только на iPad с iOS 17+** — на iPhone Apple не даёт доступ к внешним камерам в AVFoundation. На iPhone для DJI используйте BLE-путь выше.
- Протокол неофициальный: новые прошивки DJI могут менять поведение; при таймауте шага мост повторяет команду до 3 раз и честно показывает ошибку.

> На реальном железе путь пока не проверялся (в песочнице нет ни Xcode, ни камеры) — проверьте на своём устройстве: сопряжение с подтверждением на экране камеры, выход камеры в Wi-Fi, старт стрима и картинку на сервере.

## Интеграции платформ (F-04/F-05)

- **Ручной ввод** работает всегда: Twitch ingest, YouTube (`rtmps://a.rtmp.youtube.com/live2` + ключ — подставляется по умолчанию), VK (URL и ключ из Студии VK Видео Live), любой `rtmp://`/`rtmps://` сервер (Restream и т.п.).
- **OAuth Twitch**: создается authorize URL (scopes `channel:read:stream_key channel:manage:broadcast` + чат), после входа ключ получается через `GET /helix/streams/key`. Нужен `TWITCH_CLIENT_ID` в Info.plist.
- **Как получить Twitch Client ID/Secret (локально, не для публикации)**: на [dev.twitch.tv/console/apps](https://dev.twitch.tv/console/apps) включите 2FA на Twitch-аккаунте, зарегистрируйте своё приложение (имя должно быть уникально во всём Twitch — при необходимости добавьте суффикс), в **OAuth Redirect URLs** укажите ровно `https://cdn.jsdelivr.net/gh/AlexandrMikhailov1990/custom-ot4et@46ba33485488c101f02559e6fbb781b30e5e638d/pwa/oauth-callback.html` и нажмите Add, выберите категорию, создайте приложение. На странице Manage скопируйте **Client ID**, нажмите **New Secret** и сохраните секрет как пароль. В скачанном локально проекте впишите их в `DJILiveBridge/Resources/Info.plist` (`TWITCH_CLIENT_ID` / `TWITCH_CLIENT_SECRET`) и пересоберите приложение в Xcode (Cmd+R). Twitch не принимает кастомную схему `djilivebridge://` в консоли, поэтому redirect URI ведёт на статичную страницу-мост `pwa/oauth-callback.html`: она перенаправляет код авторизации обратно в приложение по схеме `djilivebridge://`, которую перехватывает ASWebAuthenticationSession. Секрет нельзя коммитить/публиковать (репозиторий публичный) — он должен остаться только в вашей локальной копии проекта; при скачивании нового ZIP значения в Info.plist снова пустые, их нужно вписать заново.
- **Настройки трансляции Twitch**: в редакторе Twitch-назначения рядом с RTMP можно задать название трансляции (до 140 символов), категорию (поиск по Helix Search Categories), язык и теги (до 10 штук, до 25 символов, только буквы/цифры без пробелов и спецсимволов). Доступны загрузка текущих значений с канала (`GET /helix/channels`), применение сейчас (`PATCH /helix/channels`) и необязательное автоматическое применение перед стартом эфира. Требуется вход через Twitch; после обновления приложения пользователям, вошедшим раньше, может понадобиться войти ещё раз для нового scope `channel:manage:broadcast`. Пустые поля на Twitch не меняются.
- **OAuth YouTube**: authorize URL Google (scope `youtube.live`), ingest — через `liveStreams?mine=true` (`ingestionAddress` + `streamName`). Нужен `GOOGLE_CLIENT_ID`.
- **Секрет OAuth**: обмен `code`→токен требует client secret. В коде есть прямой обмен только для PoC (ключи `TWITCH_CLIENT_SECRET`/`GOOGLE_CLIENT_SECRET` в Info.plist, по умолчанию пустые). **В продакшене секрет нельзя держать в приложении** — обмен нужно делать на вашем бэкенде, приложение будет получать готовые токены/ключи.
- Callback приложения: `djilivebridge://oauth-callback` (зарегистрирован в Info.plist), возврат — через `ASWebAuthenticationSession` с проверкой `state`.

## Пресеты качества (F-06)

| Пресет | Разрешение | FPS | Видео | Аудио | Ключевой кадр |
|---|---|---|---|---|---|
| Экономия | 1280×720 | 30 | 2,5 Мбит/с | 96 кбит/с | 2 с |
| Баланс | 1920×1080 | 30 | 4,5 Мбит/с | 128 кбит/с | 2 с |
| Максимум | 1920×1080 | 30 | 6,0 Мбит/с | 160 кбит/с | 2 с |
| Ручной | 720p/1080p | 24/25/30/50/60 | 0,8–8 Мбит/с | 128 кбит/с | 2 с |

Адаптация: при падении исходящей пропускной способности битрейт кодера ступенчато снижается (пол 0,8 Мбит/с), при перегреве (`ProcessInfo.thermalState`) — агрессивнее; при стабильной сети медленно возвращается к пресету.

## Безопасность (5.3)

- Stream key каждого назначения и (в перспективе) OAuth-токены — только Keychain, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.
- В UserDefaults лежат лишь метаданные назначений (имена, хосты).
- URL в логах маскируются (`AppLogger.redacted`), ключи не логируются даже в DEBUG.
- Все API-запросы — HTTPS (ATS по умолчанию не ослаблен).

## Ограничения и известные риски (ТЗ §1.3, §6.4, §8)

- **Фоновый режим**: iOS не даёт камере/кодеру работать в фоне; основной сценарий — приложение на экране (в UI есть постоянное предупреждение). PiP/VoIP-режим для iOS 18+ — Phase 2, требует отдельного entitlements и проверки на устройствах.
- **RTMPS у DJI нет** — для YouTube/кастомных RTMPS-endpoint используется собственный TLS-транспорт (Network.framework), локальный кодер.
- **Нагрузка**: 3 назначения × 6 Мбит/с = 18 Мбит/с исходящего трафика; кодер при этом один. Приложение мониторит egress и thermal и снижает битрейт.
- **DJI-кадры в мультистриме** зависят от подключённого SDK (см. выше); до его подключения мультистрим работает с камерой iPhone/Mock.
- Не реализовано (Phase 2): локальная запись эфира (F-13).
- Чат VK — только чтение (публичный API не даёт отправки); отправка «во все чаты» работает для Twitch/YouTube по OAuth и честно отчитывается по каждой площадке.
- Озвучка чата локальна (iPhone): если телефон с динамиком у микрофона камеры, TTS может частично попадать в эфир — используйте наушники.

## Структура проекта

```
DJILiveBridge/
  DJILiveBridgeApp.swift        Точка входа
  ContentView.swift             Онбординг ⇄ главная
  Models/StreamModels.swift     Платформы, пресеты, назначения, статусы
  Core/                         AMF0, KeychainService, Backoff, AdaptiveBitrateController, DestinationStore, AppLogger
  Capture/                      CameraBridge (протокол+Mock), DJICameraBridge (MSDK), IPhoneCameraCapture, MicCapture
  Encoding/                     VideoEncoder (VT H.264 + AnnexB), AudioEncoder (AAC), FLVMuxer
  Streaming/                    RTMPClient (RTMP/RTMPS publish), StreamSession (оркестрация/мониторинг)
  Platforms/PlatformService.swift  OAuth Twitch/YouTube, проверка endpoint
  UI/                           Onboarding, Home, DestinationEdit, Live, Settings, Components
  Resources/                    Info.plist, Assets.xcassets, Localizable.xcstrings
DJILiveBridgeTests/             Юнит-тесты чистой логики
```

## Критерии приёмки (ТЗ §10) — статус в коде

- [x] Назначения до 3, ключ — в Keychain, статусы с цветовой индикацией, двухшаговый старт, пауза одного назначения.
- [x] Переподключение упавшего назначения (≤5 попыток, 1→15 с) без остановки остальных.
- [x] RTMP и RTMPS, пресеты и адаптация битрейта, thermal-мониторинг, предупреждения о заряде.
- [x] Превью iPhone-камеры через AVCaptureVideoPreviewLayer; для Mock/DJI — кадры через CIImage (~10 fps).
- [ ] На устройстве: обнаружение Osmo Pocket 3 за ≤10 с — требует подключённого DJI SDK (PoC).
- [ ] На устройстве: 10 минут стабильного эфира Twitch/мультистрима, CPU ≤60% на iPhone 13 — замеряется на реальном железе и сети; в симуляторе проверяется весь программный тракт до локального RTMP (Mock-источник).
- [ ] Холодный старт ≤2 с — проверить на устройстве (Trace/замер запуска).
