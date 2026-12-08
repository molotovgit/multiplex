#!/bin/sh
# Pair a phone with this computer: shows a QR code that the Multiplex app
# scans. Nothing to type on the phone, no password over the network.
#
#   sh pair.sh
#
# How it works:
# 1. A one-time ed25519 key is made in a private temp folder.
# 2. Its public half goes into authorized_keys, locked down:
#      restrict,expiry-time="<5 min from now>",command="<finisher> <id> <file>"
#    so it works for five minutes, gets no shell, no forwarding, no pty, and
#    can only run the finisher.
# 3. The QR code carries where this computer is, its SSH host key (so the
#    phone can check it is talking to this computer, not someone in between)
#    and the one-time private key.
# 4. The phone logs in with the one-time key and sends its own public key.
#    The finisher checks it is exactly one plain public key, adds it, and
#    removes the one-time key. Used or not, the one-time key is removed when
#    this script ends.
#
# Where the full Multiplex program is installed (`multiplex`, from
# dist/arch), it pairs instead: its code also carries the Tailscale name and
# the network card for Wake-on-LAN, and the phone it pairs shows in
# `multiplex devices`. The app reads both kinds of code.
#
# Overrides (for tests): MULTIPLEX_AUTHORIZED_KEYS, MULTIPLEX_HOST_KEY,
# MULTIPLEX_PAIR_FINISH (where the finisher is installed), MULTIPLEX_PAIR_SECONDS,
# MULTIPLEX_PAIR_ADDRESSES (space separated), MULTIPLEX_SSH_PORT;
# MULTIPLEX_PAIR_PLAIN=1 pairs here even where `multiplex` is installed.
set -eu
umask 077

if [ "${MULTIPLEX_PAIR_PLAIN:-}" != 1 ] && command -v multiplex >/dev/null 2>&1; then
  exec multiplex pair
fi

AK=${MULTIPLEX_AUTHORIZED_KEYS:-$HOME/.ssh/authorized_keys}
HOST_KEY=${MULTIPLEX_HOST_KEY:-/etc/ssh/ssh_host_ed25519_key.pub}
FINISH=${MULTIPLEX_PAIR_FINISH:-$HOME/.local/share/multiplex/pair-finish}
SECONDS_VALID=${MULTIPLEX_PAIR_SECONDS:-300}

say() { printf '%s\n' "$*"; }
die() { printf 'pair: %s\n' "$*" >&2; exit 1; }

command -v ssh-keygen >/dev/null 2>&1 || die "ssh-keygen is missing (install openssh)"
case $SECONDS_VALID in ''|*[!0-9]*) die "MULTIPLEX_PAIR_SECONDS must be a number";; esac

# sshd's forced command is run by the login shell, so these paths go into it
# unquoted: only plain characters are allowed.
for p in "$AK" "$FINISH"; do
  case $p in /*) ;; *) die "not an absolute path: $p";; esac
  case $p in *[!A-Za-z0-9_./-]*) die "this path has characters pairing cannot use safely: $p";; esac
done

# ---------------------------------------------------------------- checks
[ -r "$HOST_KEY" ] || die "cannot read the SSH host key $HOST_KEY (is openssh installed and sshd set up?)"
host_key=$(awk 'NR == 1 { print $1, $2 }' "$HOST_KEY")
case $host_key in
  "ssh-ed25519 "*) ;;
  *) die "$HOST_KEY is not an ed25519 host key";;
esac
case ${host_key#ssh-ed25519 } in ''|*[!A-Za-z0-9+/=]*) die "$HOST_KEY looks damaged";; esac

if command -v pgrep >/dev/null 2>&1 && ! pgrep -x sshd >/dev/null 2>&1; then
  say "Warning: the SSH server (sshd) does not seem to be running, so the phone cannot reach this computer."
  if command -v systemctl >/dev/null 2>&1; then
    say "  Start it with: sudo systemctl enable --now sshd   (on Debian/Ubuntu: sudo systemctl enable --now ssh)"
  fi
fi

user=$(id -un)
case $user in ''|*[!A-Za-z0-9._-]*) die "the user name '$user' has characters pairing does not support";; esac
name=$(uname -n | tr -cd 'A-Za-z0-9._-' | cut -c1-63)
[ -n "$name" ] || name=computer

# The SSH port: sshd -T when we may read it, else the config, else 22.
port=${MULTIPLEX_SSH_PORT:-}
if [ -z "$port" ]; then
  port=$(sshd -T 2>/dev/null | awk '$1 == "port" { print $2; exit }') || port=
fi
if [ -z "$port" ]; then
  port=$(cat /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null \
    | awk 'tolower($1) == "port" { print $2; exit }') || port=
fi
case $port in ''|*[!0-9]*) port=22;; esac

# Addresses, best first: home network, then Tailscale.
if [ -n "${MULTIPLEX_PAIR_ADDRESSES:-}" ]; then
  addresses=$MULTIPLEX_PAIR_ADDRESSES
else
  lan=$(ip -4 -o addr show scope global 2>/dev/null | awk '
    { split($4, a, "/"); dev = $2 }
    dev ~ /^(tailscale|docker|br-|veth|virbr|lxc|lxd|podman|cni|flannel|vboxnet|vmnet)/ { next }
    { print a[1] }') || lan=
  [ -n "$lan" ] || lan=$(hostname -I 2>/dev/null) || lan=
  ts=
  if command -v tailscale >/dev/null 2>&1; then ts=$(tailscale ip -4 2>/dev/null | head -n 1) || ts=; fi
  [ -n "$ts" ] || ts=$(ip -4 -o addr show dev tailscale0 2>/dev/null | awk '{ split($4, a, "/"); print a[1]; exit }') || ts=
  addresses="$lan $ts"
fi
addr_json=
seen=' '
for a in $addresses; do
  case $a in ''|*[!0-9a-zA-Z.:_-]*) continue;; esac
  case $seen in *" $a "*) continue;; esac
  seen="$seen$a "
  addr_json="$addr_json${addr_json:+,}\"$a\""
done
[ -n "$addr_json" ] || die "this computer has no network address the phone could reach"

# ---------------------------------------------------------------- finisher
# Installed fresh every time; sshd runs it as the one-time key's command.
mkdir -p "$(dirname "$FINISH")"
chmod 700 "$(dirname "$FINISH")"
cat > "$FINISH.new" <<'FINISHER'
#!/bin/sh
# Multiplex pairing finisher. sshd runs this as the forced command of a
# one-time pairing key:  pair-finish <pairing id> <authorized_keys file>
# It takes ONE public key line (the ssh command line, or else standard
# input), checks it strictly, adds it to authorized_keys and removes the
# one-time key. Nothing it reads is ever run or evaluated.
set -u
umask 077
PATH=/usr/local/bin:/usr/bin:/bin
export PATH
LC_ALL=C
export LC_ALL

fail() { printf 'pair-finish: %s\n' "$1" >&2; exit 1; }

id=${1-}
ak=${2-}
case $id in *[!0-9a-f]*|'') fail "bad pairing id";; esac
[ "${#id}" -eq 32 ] || fail "bad pairing id"
case $ak in /*) ;; *) fail "bad authorized_keys path";; esac
case $ak in *[!A-Za-z0-9_./-]*) fail "bad authorized_keys path";; esac
[ -f "$ak" ] || fail "no authorized_keys file"
marker=" multiplex-pair-$id"

nl='
'
cr=$(printf '\r')
if [ -n "${SSH_ORIGINAL_COMMAND-}" ]; then
  line=$SSH_ORIGINAL_COMMAND
else
  # At most 8 KiB; the x keeps trailing newlines from being dropped.
  line=$(head -c 8193; printf x)
  line=${line%x}
  line=${line%"$nl"}
fi
[ "${#line}" -le 8192 ] || fail "too long"
case $line in *"$nl"*|*"$cr"*) fail "expected one line";; esac

# Exactly: <type> <base64> [comment]. No options, so the type must come first.
set -f
# shellcheck disable=SC2086
set -- $line
set +f
[ "$#" -ge 2 ] && [ "$#" -le 6 ] || fail "not a public key"
type=$1
blob=$2
shift 2
# A comment is dropped anyway, but anything odd in it means this is not a
# plain key line.
for word in "$@"; do
  case $word in *[!A-Za-z0-9@._+:=/-]*) fail "not a plain public key line";; esac
done
case $type in
  ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|ssh-rsa) ;;
  *) fail "not a supported public key type";;
esac
case $blob in *[!A-Za-z0-9+/=]*|'') fail "not a public key";; esac
[ "${#blob}" -ge 68 ] || fail "not a public key"

# The key's own type, inside the blob, must agree with the line.
inner=$(printf '%s' "$blob" | base64 -d 2>/dev/null | head -c $((4 + ${#type})) | tail -c "${#type}")
[ "$inner" = "$type" ] || fail "the key does not match its type"

tmpkey=$(mktemp) || fail "no temp file"
trap 'rm -f "$tmpkey"' EXIT
printf '%s %s\n' "$type" "$blob" > "$tmpkey"
bits=$(ssh-keygen -l -f "$tmpkey" 2>/dev/null | awk 'NR == 1 { print $1 }')
case $bits in ''|*[!0-9]*) fail "not a public key";; esac
if [ "$type" = ssh-rsa ] && [ "$bits" -lt 2048 ]; then fail "RSA key too short"; fi

# One pairing at a time touches the file.
lock=$ak.multiplex-lock
tries=0
until mkdir "$lock" 2>/dev/null; do
  tries=$((tries + 1))
  [ "$tries" -lt 20 ] || fail "authorized_keys is busy"
  sleep 1
done
trap 'rm -f "$tmpkey"; rmdir "$lock" 2>/dev/null' EXIT

grep -qF -- "$marker" "$ak" || fail "this pairing code was already used or has expired"
new=$(mktemp "$ak.XXXXXX") || fail "cannot write next to authorized_keys"
grep -vF -- "$marker" "$ak" > "$new"
[ "$?" -le 1 ] || { rm -f "$new"; fail "cannot read authorized_keys"; }
if ! awk -v t="$type" -v b="$blob" '$1 == t && $2 == b { found = 1 } END { exit !found }' "$new"; then
  printf '%s %s multiplex-phone-%s\n' "$type" "$blob" "$id" >> "$new"
fi
chmod 600 "$new"
mv -f "$new" "$ak" || { rm -f "$new"; fail "cannot update authorized_keys"; }
echo paired
FINISHER
chmod 700 "$FINISH.new"
mv -f "$FINISH.new" "$FINISH"

# ---------------------------------------------------------------- one-time key
id=$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')
[ "${#id}" -eq 32 ] || die "could not make a pairing id"
marker=" multiplex-pair-$id"
tmp=$(mktemp -d)
chmod 700 "$tmp"
lock=$AK.multiplex-lock

with_lock() {
  tries=0
  until mkdir "$lock" 2>/dev/null; do
    tries=$((tries + 1))
    if [ "$tries" -ge 20 ]; then
      # A lock left behind by a killed run.
      rmdir "$lock" 2>/dev/null || true
    fi
    sleep 1
  done
  "$@"
  status=$?
  rmdir "$lock" 2>/dev/null || true
  return $status
}

remove_line() {
  [ -f "$AK" ] || return 0
  grep -qF -- "$marker" "$AK" || return 0
  new=$(mktemp "$AK.XXXXXX") || return 1
  grep -vF -- "$marker" "$AK" > "$new" || true
  chmod 600 "$new"
  mv -f "$new" "$AK"
}

cleanup() {
  with_lock remove_line || true
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

ssh-keygen -q -t ed25519 -N '' -C "multiplex-pair-$id" -f "$tmp/key" >/dev/null
now=$(date +%s)
exp=$((now + SECONDS_VALID))
expiry=$(date -u -d "@$exp" +%Y%m%d%H%M%SZ)
pub=$(awk '{ print $1, $2 }' "$tmp/key.pub")

append_line() {
  mkdir -p "$(dirname "$AK")"
  chmod 700 "$(dirname "$AK")"
  [ -f "$AK" ] || : > "$AK"
  chmod 600 "$AK"
  # A file without a final newline would glue our line onto its last one.
  if [ -s "$AK" ] && [ "$(tail -c 1 "$AK" | od -An -c | tr -d ' ')" != '\n' ]; then
    echo >> "$AK"
  fi
  printf 'restrict,expiry-time="%s",command="%s %s %s" %s%s\n' "$expiry" "$FINISH" "$id" "$AK" "$pub" "$marker" >> "$AK"
}
with_lock append_line

private=$(awk '{ printf "%s\\n", $0 }' "$tmp/key")
json=$(printf '{"v":1,"id":"%s","name":"%s","user":"%s","addresses":[%s],"port":%s,"hostKey":"%s","key":"%s","exp":%s}' \
  "$id" "$name" "$user" "$addr_json" "$port" "$host_key" "$private" "$exp")
code="MPX1.$(printf '%s' "$json" | base64 | tr -d '\n=' | tr '+/' '-_')"

say ""
say "Pair your phone with $name"
say "In Multiplex on the phone: AI > Pair a computer, then scan this code."
say ""
if command -v qrencode >/dev/null 2>&1; then
  qrencode -t ANSIUTF8 -l L -m 2 "$code"
else
  say "(qrencode is not installed, so there is no QR code. Install it with"
  say "   sudo pacman -S qrencode      or      sudo apt install qrencode"
  say " and run this again, or paste the code below into the app.)"
fi
say ""
say "No camera? Paste this code into the app:"
say "$code"
say ""
say "Addresses: $(printf '%s' "$addr_json" | tr -d '"' | tr ',' ' ')  port $port  user $user"
say "The code works once, for $((SECONDS_VALID / 60)) min $((SECONDS_VALID % 60)) s. Waiting for the phone..."

while [ "$(date +%s)" -lt "$exp" ]; do
  if ! grep -qF -- "$marker" "$AK" 2>/dev/null; then
    say "Paired. The phone can now log in as $user."
    exit 0
  fi
  sleep 1
done
say "The code expired before a phone used it. Run this again for a new one."
exit 1
