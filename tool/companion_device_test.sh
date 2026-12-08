#!/usr/bin/env bash
# Runs integration_test/companion_device_test.dart on a connected Android
# phone or emulator. Two user-space sshd servers on this computer play the
# memory hub and the Omarchy desktop. A phone reaches them over USB through
# adb reverse at 127.0.0.1, the same address the desktop's git uses for the
# hub. On a phone, touch the sensor when the fingerprint prompt shows; on an
# emulator with an enrolled fingerprint it is touched for you.
#
#   tool/companion_device_test.sh [device-id]
set -euo pipefail
cd "$(dirname "$0")/.."

device=${1:-$(adb devices | awk 'NR > 1 && $2 == "device" { print $1; exit }')}
[ -n "$device" ] || { echo "no Android device connected" >&2; exit 1; }
address=127.0.0.1
root=$(mktemp -d /tmp/mx-device-XXXXXX)
pids=()
cleanup() {
  local status=${1:-$?}
  if [ "$status" != 0 ]; then
    for log in "$root"/*/log; do [ -f "$log" ] && { echo "== ${log%/log}"; tail -20 "$log"; }; done
  fi
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done
  rm -rf "$root"
}
trap cleanup EXIT

ssh-keygen -q -t ed25519 -N '' -C phone -f "$root/phone"
base=$((30000 + $$ % 20000))
start_machine() { # name port [trust]: with "trust" the phone's key may log in already
  local m=$root/$1
  mkdir -p "$m/home/.ssh"
  if [ "${3:-}" = trust ]; then cp "$root/phone.pub" "$m/home/.ssh/authorized_keys"; else : > "$m/home/.ssh/authorized_keys"; fi
  ssh-keygen -q -t ed25519 -N '' -f "$m/hostkey"
  cat > "$m/sshd_config" <<EOF
Port $2
ListenAddress $address
HostKey $m/hostkey
PidFile $m/sshd.pid
AuthorizedKeysFile $m/home/.ssh/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
SetEnv HOME=$m/home MULTIPLEX_SUDO=false MULTIPLEX_PAM_FILE=$m/pam-sudo MULTIPLEX_PAM_CHECK=$m/phone-ready
Subsystem sftp internal-sftp -d $m/home
EOF
  /usr/bin/sshd -D -f "$m/sshd_config" -E "$m/log" &
  pids+=($!)
}
start_machine hub "$base" trust
start_machine desktop "$((base + 1))"
mkdir -p "$root/desktop/home/.claude" && echo "# Memory from the desktop" > "$root/desktop/home/.claude/CLAUDE.md"

# The desktop shows a pairing code, as its owner would with companion/pair.sh;
# the app pairs with it (the test types the code, an emulator has no camera).
d=$root/desktop
HOME=$d/home MULTIPLEX_AUTHORIZED_KEYS=$d/home/.ssh/authorized_keys MULTIPLEX_HOST_KEY=$d/hostkey.pub \
  MULTIPLEX_PAIR_FINISH=$d/home/.local/share/multiplex/pair-finish MULTIPLEX_PAIR_SECONDS=1200 MULTIPLEX_PAIR_PLAIN=1 \
  MULTIPLEX_PAIR_ADDRESSES=$address MULTIPLEX_SSH_PORT=$((base + 1)) sh companion/pair.sh > "$root/pair.out" 2>&1 &
pids+=($!)
for _ in $(seq 50); do grep -q '^MPX1\.' "$root/pair.out" && break; sleep 0.2; done
code=$(grep -m1 '^MPX1\.' "$root/pair.out") || { cat "$root/pair.out"; exit 1; }
for port in "$base" "$((base + 1))"; do adb -s "$device" reverse "tcp:$port" "tcp:$port" >/dev/null; done
trap 'status=$?; for port in "$base" "$((base + 1))"; do adb -s "$device" reverse --remove "tcp:$port" >/dev/null 2>&1 || true; done; cleanup $status' EXIT

if [[ $device != emulator-* ]]; then
  # Keep the screen on while the test drives the app; back to normal after.
  adb -s "$device" shell svc power stayon usb  # restore with: adb shell svc power stayon false
  # MX_KEEP_AWAKE=1 leaves the screen on afterwards, for several runs in a row.
  trap 'status=$?; [ "${MX_KEEP_AWAKE:-}" = 1 ] || adb -s "$device" shell svc power stayon false; for port in "$base" "$((base + 1))"; do adb -s "$device" reverse --remove "tcp:$port" >/dev/null 2>&1 || true; done; cleanup $status' EXIT
  adb -s "$device" shell input keyevent KEYCODE_WAKEUP
  echo "On the phone: unlock it, and touch the fingerprint sensor when Multiplex asks."
fi
if [[ $device == emulator-* ]]; then
  # Unlock the screen as the owner would (MX_PIN, the emulator's PIN).
  adb -s "$device" shell input keyevent KEYCODE_WAKEUP
  adb -s "$device" shell wm dismiss-keyguard
  sleep 1
  adb -s "$device" shell input text "${MX_PIN:-1234}"
  adb -s "$device" shell input keyevent KEYCODE_ENTER
  (
    while sleep 1; do
      if adb -s "$device" shell dumpsys window 2>/dev/null | grep -q 'mCurrentFocus=.*BiometricPrompt\|mCurrentFocus=.*biometrics'; then
        echo "fingerprint prompt is up: touching the sensor"
        adb -s "$device" emu finger touch 1 >/dev/null
        sleep 1
        adb -s "$device" emu finger remove 1 >/dev/null
      fi
    done
  ) &
  pids+=($!)
fi

# A leftover test build can make the installer report "Activity class does not
# exist"; only the test build (.debug) is removed, never the installed app.
adb -s "$device" uninstall io.github.molotovgit.multiplex.debug >/dev/null 2>&1 || true

flutter test integration_test/companion_device_test.dart -d "$device" \
  --dart-define=MX_ADDRESS="$address" \
  --dart-define=MX_USER="$USER" \
  --dart-define=MX_HUB_PORT="$base" \
  --dart-define=MX_DESKTOP_PORT="$((base + 1))" \
  --dart-define=MX_KEY="$(base64 -w0 "$root/phone")" \
  --dart-define=MX_PAIR_CODE="$code"
