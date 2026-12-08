#!/bin/sh
# Multiplex: while your phone can approve sudo, sudo skips the laptop's
# fingerprint reader and asks the phone at once, instead of after the
# reader's 30-second wait.
#
#   sudo sh root-pam.sh install     add the rule to /etc/pam.d/sudo
#   sudo sh root-pam.sh uninstall   take it out again
#   sh root-pam.sh check USER       exit 0 if USER's phone can approve now
#
# The rule only skips the reader: the password is still needed (the phone
# fills it in). If the check fails for any reason, sudo works as before.
set -eu

PAM_FILE=${MULTIPLEX_PAM_FILE:-/etc/pam.d/sudo}
CHECK=${MULTIPLEX_PAM_CHECK:-/usr/local/lib/multiplex/phone-ready}

check_script() {
	cat <<'EOF'
#!/bin/sh
# Added by Multiplex: succeeds while PAM_USER's phone can approve sudo,
# so sudo skips the laptop's fingerprint reader and asks the phone.
user=${PAM_USER:-${1:-}}
[ -n "$user" ] || exit 1
home=$(getent passwd "$user" | cut -d: -f6)
[ -n "$home" ] || exit 1
cfg="$home/.config/multiplex/agent.json"
grep -Eq '"root": *true' "$cfg" 2>/dev/null || exit 1
# Off, or only while the screen is locked: keep the reader.
grep -Eq '"relay": *"(off|locked)"' "$cfg" && exit 1
[ -n "$(find "$home/.local/state/multiplex/phone.seen" -newermt '-45 seconds' 2>/dev/null)" ]
EOF
}

uninstall() {
	if grep -qF "$CHECK" "$PAM_FILE"; then
		tmp=$(mktemp "$PAM_FILE.XXXXXX")
		grep -vF "$CHECK" "$PAM_FILE" >"$tmp"
		chmod 644 "$tmp"
		mv -f "$tmp" "$PAM_FILE"
	fi
	rm -f "$CHECK"
}

install() {
	uninstall
	mkdir -p "$(dirname "$CHECK")"
	check_script >"$CHECK"
	chmod 755 "$CHECK"
	# Before every other auth line: on success it skips the lines that
	# come before the password (Omarchy's lid check and the reader).
	skip=$(awk '/^[[:space:]]*auth[[:space:]]/ && !/include|substack/ {n++} /^[[:space:]]*auth[[:space:]].*(include|substack)/ {exit} END {print n+0}' "$PAM_FILE")
	[ "$skip" -gt 0 ] || { echo "Nothing to skip in $PAM_FILE: left as it is" >&2; rm -f "$CHECK"; return 0; }
	line="auth      [success=$skip default=ignore] pam_exec.so quiet $CHECK"
	tmp=$(mktemp "$PAM_FILE.XXXXXX")
	awk -v line="$line" '!done && /^[[:space:]]*auth[[:space:]]/ {print line; done=1} {print}' "$PAM_FILE" >"$tmp"
	chmod 644 "$tmp"
	mv -f "$tmp" "$PAM_FILE"
}

case "${1:-}" in
install) install ;;
uninstall) uninstall ;;
check) check_script | sh -s "${2:-$(id -un)}" ;;
*)
	echo "usage: $0 install|uninstall|check [USER]" >&2
	exit 2
	;;
esac
