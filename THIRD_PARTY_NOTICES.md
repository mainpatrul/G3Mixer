# Лицензии G3 Mixer и сторонних компонентов

Copyright © 2026 G3 Mixer contributors. Исходный код проекта распространяется на условиях [GNU GPL версии 3](LICENSE) (GPL-3.0-only), кроме перечисленных ниже исключений. Программа поставляется без гарантий в пределах, допускаемых законом.

- Код хоста эффектов в `tools/host/` и тестового плагина в `tools/fixture/` распространяется на условиях [GNU AGPL версии 3](LICENSES/AGPL-3.0-only.txt) (AGPL-3.0-only).
- У адаптера в `src/router/` сохраняется GPL-3.0-or-later. При сборке с BlackHole используется GPLv3.
- Для сочетания частей GPLv3 и AGPLv3 см. раздел 13 обеих лицензий, включая условия сетевого взаимодействия. Сторонние материалы сохраняют свои лицензии. Права на чужие товарные знаки и значки приложений на снимках экрана не передаются.

## Компоненты установщика

| Компонент | Условия и применение |
| --- | --- |
| [BlackHole · fd80bb0](https://github.com/ExistentialAudio/BlackHole/blob/fd80bb03a7e64de91f95698acff67168d28ab195/LICENSE) | GPLv3, © 2019–2026 Existential Audio Inc. Из исходников собираются G3 Chat и G3 Stream с двумя каналами. В G3 Router добавлены 12 каналов и маршрутизация по клиентам. Изменения конфигурации и адаптер G3 датированы декабрём 2026. Официальные бинарники и оформление BlackHole не входят в пакет. |
| [JUCE 8 · 51a8a6d](https://github.com/juce-framework/JUCE/blob/51a8a6d7aeae7326956d747737ccf1575e61e209/LICENSE.md) | Для g3-fx и тестового плагина выбран вариант AGPLv3. Встроенный [VST3 SDK](https://github.com/juce-framework/JUCE/blob/51a8a6d7aeae7326956d747737ccf1575e61e209/modules/juce_audio_processors/format_types/VST3_SDK/LICENSE.txt) используется по GPLv3 с учётом отдельных уведомлений в файлах. |
| [VST3 PlugInterfaces · 4f547e8](https://github.com/steinbergmedia/vst3_pluginterfaces/blob/4f547e8e102b47de4a8b8aaf343c73b700786372/LICENSE.txt) | MIT, © 2026 Steinberg Media Technologies GmbH. Отдельная зависимость g3-vst-host. |
| [DeepFilterNet · 7b14b89](https://github.com/Rikorose/DeepFilterNet/tree/7b14b895fe7fc42cab72b4a4c1e49c982bd6404b#license) | MIT или Apache-2.0 на выбор, © 2021 Hendrik Schröter. Для libdf и весов DeepFilterNet3_ll_onnx используется MIT. Оба текста включены. |

This software is based in part on the work of the Independent JPEG Group.

Дополнительные уведомления для HarfBuzz, SheenBidi, JPEG, PNG, zlib и VST3 SDK копируются из JUCE в Resources/Licenses/JUCE. Полный перечень зависимостей фреймворка приведён в его LICENSE.md. В [списке Rust](LICENSES/Rust.txt) перечислены обычные зависимости deep_filter для arm64 с функцией capi, включая процедурные макросы. Для crunchy 0.2.2 и realfft 3.3.0 архивы crates.io содержат указание MIT без отдельного файла лицензии. В список включены имена авторов из Cargo.toml и стандартные условия MIT.

## Доступ к исходникам

[Репозиторий G3 Mixer](https://github.com/mainpatrul/G3Mixer) содержит инструкции по сборке. Выбери тег скачанной версии. Ревизии исходников зафиксированы в tools/dependencies.sh, зависимости Rust в tools/DeepFilterNet.lock.

При передаче бинарников предоставь получателям доступ к соответствующим исходникам, включая изменения, зависимости, скрипты сборки и установки. Для скачивания размести их рядом с пакетом с тем же уровнем доступа и без дополнительной платы. Ссылка на закрытый репозиторий не поможет получателю без доступа. Сохрани тексты лицензий и уведомления об авторстве.

## Sparkle 2.11.1

The macOS application embeds the [Sparkle update framework](https://github.com/sparkle-project/Sparkle/releases/tag/2.11.1). Its license and bundled third-party notices are reproduced in [LICENSES/Sparkle.txt](LICENSES/Sparkle.txt).
