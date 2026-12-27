<img src="assets/G3Mixer.png" width="128" alt="G3 Mixer">

# G3 Mixer для macOS

Неофициальный микшер для Maono G3 на Apple Silicon. Проект не связан с Maono. Управление устройством реализовано на Swift через IOKit HID, обработка звука работает через Core Audio.

**[Скачать G3Mixer.pkg](https://github.com/mainpatrul/G3Mixer/releases/latest/download/G3Mixer.pkg)** · [Все версии](https://github.com/mainpatrul/G3Mixer/releases)

В одном установщике идут G3 Mixer, G3 Router, G3 Chat, G3 Stream, хост VST3 и шумоподавление DeepFilterNet. Отдельно ставить BlackHole не нужно. Сборка экспериментальная, для Apple Silicon. Перед установкой закрой микшер, после установки перезагрузи Mac.

## Как устроен микшер

- На вкладках «Наушники», «Стрим» и «Чат» свои каналы и уровни. В наушниках слышен выбранный микс.
- Первые четыре карточки управляются физическими фейдерами и кнопками Mute. Перетащи карточку за название, чтобы поменять порядок.
- G3 Router распределяет приложения по шести стереопарам при 48 кГц. System получает неназначенные приложения. Без Router доступны Process Taps.
- В OBS выбери G3 Stream, для голосового ввода в Discord выбери G3 Chat. Чтобы избежать эха, исключи из микса «Чат» звук самого Discord.
- Доступны SoundPad, профили, эквалайзер, динамическая обработка XLR, VST3 и запись WAV.

## Сборка

Нужны macOS 14.4 или новее, Apple Silicon, актуальные Xcode Command Line Tools с SDK macOS 26 или новее, Git, CMake, Ninja и Python 3. Сборка выполняется из корня проекта. Для полного пакета с шумоподавлением понадобится также Rust и Cargo.

```sh
zsh tools/build-release.sh
```

Команда загружает зависимости на закреплённых ревизиях и создаёт `build/release/G3Mixer.pkg`. Исходники зависимостей доступны через адреса и идентификаторы коммитов в [tools/dependencies.sh](tools/dependencies.sh). Сборка шумоподавления использует готовые веса из дерева DeepFilterNet.

Для сборки без обязательного этапа DeepFilterNet выполни команды по отдельности.

```sh
zsh tools/dependencies.sh
G3_APP_DEST=build/console/G3Mixer.app zsh build-ui.sh
zsh tools/build-virtual.sh
zsh tools/build-router.sh
zsh tools/package-arena.sh
```

Скрипт зависимостей получает фиксированные версии JUCE, Steinberg VST3 interfaces и BlackHole в vendor. Для опционального шумоподавления перед сборкой укажи DFSOURCE с исходниками DeepFilterNet, лицензиями и собранной target/release/libdf.dylib, а также DFMODEL с путём к DeepFilterNet3_ll_onnx.tar.gz. Модель и сторонние библиотеки в репозиторий не входят. При распространении сборок учитывай условия лицензий зависимостей.

## Установка и запуск

Локальный пакет build/release/G3Mixer.pkg содержит приложение и три виртуальных драйвера. Он не нотарифицирован и заменяет одноимённые компоненты. После установки перезагрузи Mac. Для запуска без установки открой build/console/G3Mixer.app. Подключи G3 через PC-1 и нажми «Подключить».

В «Приложениях» можно включить G3 Router и временное переключение системного выхода. При остановке микшера вспомогательный процесс пытается вернуть прежний выход. Если звук пропал, выбери доступное физическое устройство в настройках звука macOS. Профили хранятся в ~/.config/g3d.

Для удаления пакетной установки закрой приложение, выбери физический выход и запусти tools/uninstall-arena.command из исходников. Скрипт удаляет приложение из «Программ» и все три драйвера G3. Профили сохраняются.

## Проверки без физической карты

```sh
zsh tools/test-router.sh
zsh tools/test-controls.sh
python3 tools/test-host-guard.py build/console/G3Mixer.app/Contents/MacOS/g3-host-guard
```

Чтение RGB и восстановление после сна требуют дополнительной проверки на устройстве. Энкодер пока не назначен.
