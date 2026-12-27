#!/bin/zsh
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
root=/
if [[ ${1:-} == --test ]]; then
    root=${2:A}
    [[ "$root" == /private/var/folders/*/T/g3-test.*/Payload && $EUID -ne 0 ]] || exit 1
elif [[ $EUID -ne 0 ]]; then
    echo "Будут удалены G3 Mixer из Программ и драйверы G3 Chat, Stream, Router. Профили останутся."
    read "answer?Для удаления напиши G3 и нажми Enter: "
    [[ "$answer" == G3 ]] || exit 1
    exec /usr/bin/sudo /bin/zsh "${0:A}"
elif pgrep -x G3Mixer >/dev/null || pgrep -x g3-host-guard >/dev/null; then
    echo "Сначала заверши G3 Mixer через меню."; exit 1
fi
if [[ "$root" == / ]]; then
    pkgutil --pkg-info local.g3.arena.pkg >/dev/null || { echo "Пакет G3 Mixer не установлен."; exit 1; }
fi
items=(Applications/G3Mixer.app Library/Audio/Plug-Ins/HAL/G3{Chat,Stream,Router}.driver)
ids=(local.g3.mixer local.g3.Chat local.g3.Stream local.g3.Router)
for i in {1..4}; do
    item="$root/$items[$i]"
    [[ -e "$item" ]] || continue
    [[ ! -L "$item" && "${item:A}" == "${item:a}" ]] || exit 1
    [[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$item/Contents/Info.plist") == "$ids[$i]" ]] || exit 1
done
for item in $items; do /bin/rm -rf "$root/$item"; done
if [[ "$root" == / ]]; then
    pkgutil --forget local.g3.arena.pkg
    echo "Перезагрузи Mac для выгрузки драйверов."
fi
