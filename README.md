<p align="center">
  <img src="assets/G3Mixer.png" width="104" alt="">
</p>
<h1 align="center">G3 Mixer</h1>
<p align="center">Неофициальный микшер для Maono G3 на Mac с Apple Silicon</p>
<p align="center">
  <a href="CHANGELOG.md"><img src="assets/badges/version.svg" alt="release v0.2.1"></a>
  <a href="#установка"><img src="assets/badges/macos.svg" alt="macOS 14.4+"></a>
  <a href="#сборка"><img src="assets/badges/chip.svg" alt="Apple Silicon arm64"></a>
  <a href="THIRD_PARTY_NOTICES.md"><img src="assets/badges/license.svg" alt="license GPLv3 + AGPLv3"></a>
</p>
<p align="center">
  <strong><a href="https://github.com/mainpatrul/G3Mixer/releases/latest/download/G3Mixer.pkg">Скачать G3Mixer.pkg</a></strong> ·
  <a href="#установка">Установка</a> ·
  <a href="#сборка">Сборка</a> ·
  <a href="https://github.com/mainpatrul/G3Mixer/releases">Все версии</a>
</p>

[![Микшер с тремя миксами и пятью каналами, первые четыре назначены на F1–F4](assets/screenshots/mixer.png)](assets/screenshots/mixer.png)

У «Наушников», «Стрима» и «Чата» свои каналы и уровни. В наушниках слышен выбранный микс. Перетащи канал за название в первую четвёрку, чтобы управлять им с G3. Позиция задаёт физический фейдер и кнопку Mute под ним. Пятый и следующие каналы регулируются на экране.

## Интерфейс

На снимках показан демопрофиль «Стрим». Нажми на любой снимок, чтобы рассмотреть детали.

| Приложения | SoundPad |
| :--- | :--- |
| [![Назначение приложений на каналы и уровни входа](assets/screenshots/apps.png)](assets/screenshots/apps.png) | [![Четыре пэда с горячими клавишами и выбором миксов](assets/screenshots/soundpad.png)](assets/screenshots/soundpad.png) |
| Объединяй приложения в группы и настраивай громкость каждого источника. | Выбирай для каждого пэда режим воспроизведения, громкость и миксы, в которых он прозвучит. |
| **Микрофон XLR** | **Подсветка G3** |
| [![Обработка голоса и десятиполосный эквалайзер](assets/screenshots/microphone.png)](assets/screenshots/microphone.png) | [![Яркость, световое кольцо и палитра кнопок G3](assets/screenshots/lighting.png)](assets/screenshots/lighting.png) |
| Настраивай шумовой порог, эквалайзер и динамическую обработку голоса. | Выбирай цвета миксов, кнопок Mute и пэдов, регулируй яркость кольца. |

## Установка

Экспериментальная сборка для **macOS 14.4 и новее на Apple Silicon**. Пакет не нотарифицирован и заменяет одноимённые компоненты. В него входят G3 Mixer, три виртуальных драйвера, хост VST3 и шумоподавление DeepFilterNet. Отдельно ставить BlackHole не нужно.

1. Скачай [G3Mixer.pkg](https://github.com/mainpatrul/G3Mixer/releases/latest/download/G3Mixer.pkg).
2. Открой скачанный файл, установи пакет и перезагрузи Mac.
3. Подключи Maono G3 к Mac через порт **PC-1** на карте.
4. Открой G3 Mixer из папки «Программы» и нажми **«Подключить»**.

**При обновлении** перед запуском установщика закрой G3 Mixer через ⌘Q, если приложение открыто.

### Маршрутизация звука

| Устройство | Где использовать |
| --- | --- |
| **G3 Router** | В разделе «Приложения» включи Router и временное переключение системного выхода. Шесть стереопар работают на частоте 48 кГц. Неназначенные приложения попадают в System. Без Router доступны Process Taps. |
| **G3 Stream** | В OBS выбери этот источник для передачи микса «Стрим». |
| **G3 Chat** | В Discord выбери этот вход для микса «Чат». Чтобы избежать эха, исключи из микса звук самого Discord. |

Микшер поддерживает профили, эффекты VST3 и запись WAV. Профили хранятся в `~/.config/g3d`.

<details>
<summary>Восстановление звука и удаление</summary>

При остановке микшера вспомогательный процесс пытается вернуть прежний выход. Если звук пропал, выбери доступное физическое устройство в настройках звука macOS.

Для удаления закрой приложение, выбери физический выход и запусти [tools/uninstall-arena.command](tools/uninstall-arena.command) из исходников. Скрипт удаляет приложение из «Программ» и все три драйвера G3. Профили сохраняются.

</details>

## Сборка

Проект не связан с Maono. Управление устройством реализовано на Swift через IOKit HID, обработка звука работает через Core Audio.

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

После полной сборки приложение находится в `build/dist/G3Mixer.app`, после пошаговой — в `build/console/G3Mixer.app`. Его можно запустить без установки пакета. Для работы виртуальных устройств нужны установленные драйверы.

## Проверки без физической карты

Сначала собери приложение одним из способов выше. Если есть обе сборки, тесты используют `build/dist`.

```sh
zsh tools/test-router.sh
zsh tools/test-controls.sh
python3 tools/test-host-guard.py
python3 tools/test-vst.py
```

Чтение RGB и восстановление после сна требуют дополнительной проверки на устройстве. Энкодер пока не назначен.

## Документы и лицензии

[История версий](CHANGELOG.md) · [Как помочь](CONTRIBUTING.md) · [Безопасность](SECURITY.md) · [Сторонние компоненты](THIRD_PARTY_NOTICES.md)

Основной код G3 Mixer распространяется по [GPLv3](LICENSE). Хост эффектов на JUCE и тестовый плагин используют [AGPLv3](LICENSES/AGPL-3.0-only.txt). Для исходников адаптера G3 Router действует GPLv3 или более поздняя версия. Подробности и исключения собраны в [уведомлениях](THIRD_PARTY_NOTICES.md).
