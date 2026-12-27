#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
for bus in Stream Chat; do
  test -d "build/virtual/G3${bus}.driver"
  if test -e "/Library/Audio/Plug-Ins/HAL/G3${bus}.driver"; then
    echo "Already exists: G3${bus}.driver. Stop to preserve it."
    exit 1
  fi
done
sudo /usr/bin/ditto build/virtual/G3Stream.driver /Library/Audio/Plug-Ins/HAL/G3Stream.driver
sudo /usr/bin/ditto build/virtual/G3Chat.driver /Library/Audio/Plug-Ins/HAL/G3Chat.driver
sudo /usr/sbin/chown -R root:wheel /Library/Audio/Plug-Ins/HAL/G3Stream.driver /Library/Audio/Plug-Ins/HAL/G3Chat.driver
echo 'Installed G3 Stream and G3 Chat. Reboot macOS, then launch G3 Matrix.'
