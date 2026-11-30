# App Manager — v1.0

SwiftUI-проект для iOS 26.0+ (включая iOS 27).

## Текущая функциональность

- Три вкладки: **Apps**, **Downgrade** и **Settings**.
- Системные заголовки и системные элементы списка; фиолетовый акцент `#DB38F2`.
- Pairing: импорт/удаление RPPairing plist, проверка ключей и UUID, системная галочка после успешного импорта.
- Account: вход Apple ID через перенесённый native ipatool bridge из PancakeStore LE, обработка 2FA, сохранение Anisette keychain-state/cookies и восстановление сессии.
- Email аккаунта отображается обычным текстом; во время screen recording/mirroring содержимое скрывается через SwiftUI `isSceneCaptured`. Публичного API для скрытия уже отображённого текста до создания обычного скриншота iOS не предоставляет.
- Apps: состояние LocalDevVPN, поиск, предварительная загрузка и постоянный кэш иконок.
- Список установленного ПО формируется из полного, не фильтрованного ответа InstallationProxy (аналогично StikDebug).
- В список входят `.app` из `/var/containers/Bundle/Application/<UUID>/` и непосредственные `.app` из `/Applications/`.
- Для каждой записи отображаются имя и Bundle ID. Размеры приложения не запрашиваются.
- Info: Bundle ID, Version, Minimum iOS (из InstallationProxy `MinimumOSVersion`), Data Path, Bundle Path, Owner и Group. Shared Groups отображается отдельно и может быть скрыт через Preferences → Show App Groups. POSIX Owner/Group определяются через `lstat`, `getpwuid` и `getgrgid`, с fallback-резолвингом UID/GID по системным базам и таблицам Erosion.
- Строки Info с отсутствующими значениями или `—` скрываются. У строки доступен системный context menu Copy.
- Нативное меню приложения: Copy (Bundle ID, Name, Icon), Open и Remove. Remove показывается для приложений внутри `/var/containers/Bundle/Application/`, кроме App Store apps, определяемых по InstallationProxy metadata (`ApplicationDSID`, `iTunesMetadata` и `ApplicationSINF`); для `/Applications/` пункта нет. Подтверждение не показывается: действие сразу вызывает настоящий `Uninstall` через MobileInstallation Proxy. После успеха экран закрывается, запись убирается из инвентаря и запускается повторное сканирование.
- Пункт Export .app и его реализация временно сохранены в исходниках, но скрыты из меню до следующего этапа.
- Экспорты выполняются общей последовательной очередью; прогресс и готовый результат живут в координаторе вкладок и не сбрасываются при закрытии экрана приложения.
- Toolbar Menu изолировано от частых публикаций `AppExportCoordinator`: `AppsView` и `AppDetailView` не подписываются на его прогресс, а результат/ошибки отслеживает отдельный дочерний observer. Это предотвращает лишние пересборки родительского NavigationStack во время обновления прогресса.
- Во время экспорта нет общего deadline/таймаута на весь `.app`; оставлены только короткие таймауты отдельных транспортных операций Airlift.

## Downgrade

- Над блоком **Apps** расположен блок **Downgrade App**: поле `URL` и кнопка `Downgrade Application`.
- Список **Apps** берётся из уже полученного ответа InstallationProxy: только `.app` из `/var/containers/Bundle/Application/`, без Bundle ID с префиксом `com.apple` и без приложений, у которых присутствует `ProfileValidated` (тот же признак sideloaded, который использует StikDebug). При открытии вкладки не запускаются Airlift file reads или чтение `iTunesMetadata.plist`.
- При нажатии на приложение App Store URL определяется обычным HTTPS-запросом к iTunes Lookup API по Bundle ID; при отсутствии результата выполняется Search API fallback с обязательной проверкой точного Bundle ID. Найденный `trackId` преобразуется в `https://apps.apple.com/app/id<trackId>` и автоматически подставляется в поле URL.
- Нажатие **Downgrade Application** использует native ipatool bridge и повторяет PancakeStore LE flow: получить список version IDs, выбрать **Manual** или **Server**, выбрать версию, скачать IPA через ipatool, затем открыть штатный iOS install handoff через локальный Telegraph-сервер и Palera manifest.
- Окна выбора источника и версии представлены центрированными системными `UIAlertController` с `.alert` стилем.
- Во время поиска/выбора/загрузки кнопка показывает неактивное `Processing…`; после показа Safari install handoff снова становится активной.
- Доступность App Store lookup/version lookup и внешнего Server history зависит от доступности Apple Store endpoints и `apis.bilin.eu.org`.

## Settings и временные IPA

- Блок **Connection** в Settings скрыт из интерфейса; проверка Pairing/LocalDevVPN для работы Apps остаётся в корневой логике приложения.
- В **Preferences** доступны `Auto-Clean .ipa's` (по умолчанию выключен), `Hide Account` (по умолчанию выключен) и `Show App Groups` (по умолчанию включен). Hide Account скрывает только секцию Account, не удаляя сохранённую сессию.
- При включённом Auto-Clean временные IPA очищаются при запуске/возврате приложения на передний план и при переходе в фон. Если в этот момент IPA ещё используется загрузкой, установочным сервером или системным окном экспорта, очистка откладывается до безопасного момента.
- **Data → Export Last Downgraded** копирует последний успешно загруженный IPA во временную папку экспорта и открывает системный `UIActivityViewController`, как в PancakeStore LE. Кнопка отключена, если IPA больше недоступен.
- **Data → Clean .ipa's** немедленно очищает только временную область App Manager, предназначенную для downgrade IPA, и сбрасывает запись о последнем IPA.
- **Data → Sign Out** удаляет зашифрованную запись Apple Account и соответствующий Secure Enclave private key; Go ipatool bridge хранит cookies/keychain-state в передаваемом Swift-ом памяти, а не в отдельной постоянной папке.
- В Info строка **Installed** показывается, когда файловая система предоставляет время создания `.app` каталога (`st_birthtimespec`). Это файловая дата-кандидат, а не гарантированное серверное время установки; при отсутствии валидного значения строка скрывается.

## Airlift

В проект включены Rust FFI исходники Airlift, Grappa Rust-модуль и Objective-C `GrappaHelper.m/.h`. Objective-C helper экспортирует `ALGetGrappaToken`, который Rust-часть находит через `dlsym`.

**Export .app** повторяет последовательность Prepare из Erosion:

1. Читает полный `.app` каталог через `al_exploit_read_folder`.
2. Отдельно перечитывает `Info.plist` и получает `CFBundleExecutable`.
3. Запрашивает исполняемый файл, `Assets.car` и `PkgInfo`.
4. Дополнительно пытается перечитать `Frameworks` и `PlugIns`; если отдельное чтение не удалось, сохраняет копию из полного снимка.
5. Восстанавливает executable permissions по `CFBundleExecutable` во вложенных `Info.plist` и `.dylib`.
6. Выдаёт обычную папку `Имя.app` через системный документ-пикер. `Payload` и `.ipa` не создаются.

Чтение папок использует Airlift/AirTraffic механизм из Rust FFI и его штатное восстановление исходного удалённого объекта. Локальная распаковка ZIP проверяет безопасные пути и восстанавливает Unix mode; ошибка извлечения больше не маскируется успешным кодом.

## Сборка AirliftFFI

В исходном ZIP бинарный `libairlift_ffi.a` был Git LFS pointer-файлом, а не библиотекой. Поэтому в проект включены Rust-исходники и скрипт сборки настоящего `AirliftFFI.xcframework`:

```bash
bash ./build-airlift.sh
```

Нужны macOS, Xcode Command Line Tools, Rust (`rustup`) и доступ к Cargo dependencies. После сборки можно открыть `AppManager.xcodeproj` и собрать target `AppManager`.

## GitHub Actions

`.github/workflows/build.yml` запускается через `workflow_dispatch`, собирает AirliftFFI и Go/Unicorn C-archives для Apple ID bridge, выполняет `xcodebuild` и загружает unsigned IPA как artifact `AppManager-1.0-unsigned`.

## Ограничения

Swift parsing, `project.pbxproj`, plist/JSON и shell-синтаксис проверены. Полную компиляцию Xcode/Cargo и выполнение на физическом устройстве необходимо подтвердить через GitHub Actions и проверить на устройстве с валидным Pairing File и включённым LocalDevVPN. В среде подготовки исходников Xcode и Cargo недоступны.
