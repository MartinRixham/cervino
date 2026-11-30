#!/usr/bin/env bash

set -u

PASS=0
FAIL=0
SKIP=0

# FORCE_COLOR: colour even when not writing to a terminal
if [[ -t 1 || -n ${FORCE_COLOR:-} ]]; then
	C_PASS=$'\e[32m' C_FAIL=$'\e[31m' C_SKIP=$'\e[33m' C_OFF=$'\e[0m'
else
	C_PASS='' C_FAIL='' C_SKIP='' C_OFF=''
fi

run_test() {
	local desc=$1 fn=$2 reason rc
	reason=$("$fn" 2>/dev/null)
	rc=$?
	case $rc in
		0) PASS=$((PASS + 1)); printf '%s[PASS]%s %s\n' "$C_PASS" "$C_OFF" "$desc" ;;
		2) SKIP=$((SKIP + 1)); printf '%s[SKIP]%s %s\n' "$C_SKIP" "$C_OFF" "$desc" ;;
		*) FAIL=$((FAIL + 1)); printf '%s[FAIL]%s %s\n' "$C_FAIL" "$C_OFF" "$desc" ;;
	esac
	[[ -n $reason ]] && printf '       %s\n' "$reason"
	return 0
}

have() { command -v "$1" >/dev/null 2>&1; }

first_have() {
	local c
	for c; do have "$c" && { echo "$c"; return 0; }; done
	return 1
}

proc_running() {
	local f comm p
	for f in /proc/[0-9]*/comm; do
		read -r comm <"$f" 2>/dev/null || continue
		for p; do
			[[ $comm == "${p:0:15}" ]] && return 0
		done
	done
	return 1
}

service_enabled() {
	local s=$1 d
	if have systemctl && [[ -d /run/systemd/system ]]; then
		systemctl is-enabled "$s" >/dev/null 2>&1 && return 0
	fi
	if have rc-update; then
		rc-update show 2>/dev/null | grep -Eq "^[[:space:]]*${s}[[:space:]]*\|" && return 0
	fi
	for d in /var/service /etc/service /etc/runit/runsvdir/default \
		/etc/s6/adminsv/default/contents.d /etc/dinit.d/boot.d; do
		[[ -e $d/$s ]] && return 0
	done
	return 1
}

dbus_name_available() {
	local bus=$1 name=$2 m
	have gdbus || return 1
	for m in ListNames ListActivatableNames; do
		gdbus call "$bus" --dest org.freedesktop.DBus \
			--object-path /org/freedesktop/DBus \
			--method "org.freedesktop.DBus.$m" 2>/dev/null |
			grep -q "'$name'" && return 0
	done
	return 1
}

login_shell() { getent passwd "$(id -un)" | cut -d: -f7; }

# Runs a command as root without asking for a password: directly when root,
# else through doas or sudo if they let the user in without one.
as_root() {
	((EUID == 0)) && { "$@"; return; }
	local tool
	tool=$(first_have doas sudo) || return 1
	"$tool" -n "$@"
}

# The periodic jobs cron runs (root's own crontab is only readable by root)
scheduled_job_files() {
	local f
	for f in /etc/periodic/*/* /etc/cron.hourly/* /etc/cron.daily/* /etc/cron.weekly/* \
				/etc/cron.monthly/* /etc/cron.d/* /etc/crontab; do
		[[ -f $f && -r $f ]] && printf '%s\n' "$f"
	done
}

# --------------------------------------------------------------------------
# Shell and command-line environment
# --------------------------------------------------------------------------

t_interactive_shell() {
	local shell
	shell=$(login_shell)
	case ${shell##*/} in
		bash | zsh | fish | ksh | mksh | oksh | tcsh | nu | elvish | xonsh) return 0 ;;
	esac
	echo "login shell is $shell (a minimal POSIX shell)"
	return 1
}

t_privilege_escalation() {
	local tool
	tool=$(first_have sudo doas run0 sudo-rs) || { echo "no sudo, doas or run0"; return 1; }
	id -nG | tr ' ' '\n' | grep -Eqx 'wheel|sudo|admin' ||
		{ echo "$tool present but user is not in an admin group"; return 1; }
}

# Other users must not be able to look into the home directory (its group
# is the user's own).
t_private_home() {
	local mode
	mode=$(stat -c %a "$HOME") || { echo "cannot stat $HOME"; return 1; }
	(( (8#$mode & 8#007) == 0 )) && return 0
	echo "$HOME has mode $mode: other users can access it"
	return 1
}

# Rootless containers (podman, toolbox, distrobox) need subordinate IDs for
# the user, and /dev/net/tun for their network; with podman installed, a
# rootless container must map more than the user's own.
t_rootless_containers() {
	local user n
	[[ -c /dev/net/tun ]] || { echo "no /dev/net/tun (tun not loaded)"; return 1; }
	user=$(id -un)
	grep -qe "^$user:" -e "^$(id -u):" /etc/subuid 2>/dev/null &&
		grep -qe "^$user:" -e "^$(id -g):" /etc/subgid 2>/dev/null ||
		{ echo "$user has no range in /etc/subuid and /etc/subgid"; return 1; }
	have podman || return 0
	n=$(podman unshare cat /proc/self/uid_map 2>/dev/null | wc -l)
	((n > 1)) || { echo "podman unshare maps only $user"; return 1; }
}

# Admin users get root through sudo/doas, so root itself should not be able
# to log in with a password. /etc/shadow is only readable by root, so a user
# asks AccountsService (which reads it as root) instead; it only counts a
# hash starting with "!" as locked, not "*".
t_root_locked() {
	local hash obj
	if [[ -r /etc/shadow ]]; then
		hash=$(awk -F: '$1 == "root" { print $2 }' /etc/shadow)
		case $hash in
			'!'* | '*'*) return 0 ;;
			'') echo "root has an empty password" ;;
			*) echo "root has a password" ;;
		esac
		return 1
	fi
	have gdbus || {
		echo "cannot read /etc/shadow and no gdbus to ask AccountsService"
		return 1
	}
	obj=$(gdbus call --system --dest org.freedesktop.Accounts \
		--object-path /org/freedesktop/Accounts \
		--method org.freedesktop.Accounts.FindUserByName root 2>/dev/null) ||
		{ echo "cannot read /etc/shadow and AccountsService does not answer"; return 1; }
	obj=${obj#*\'} obj=${obj%%\'*}
	gdbus call --system --dest org.freedesktop.Accounts --object-path "$obj" \
		--method org.freedesktop.DBus.Properties.Get \
		org.freedesktop.Accounts.User Locked 2>/dev/null |
		grep -q true && return 0
	case $(gdbus call --system --dest org.freedesktop.Accounts --object-path "$obj" \
		--method org.freedesktop.DBus.Properties.Get \
		org.freedesktop.Accounts.User PasswordMode 2>/dev/null) in
		*' 2>'*) echo "root has an empty password" ;;
		*) echo "root's password is not locked" ;;
	esac
	return 1
}

t_cli_tools() {
	local missing=()
	have file                          || missing+=("file")
	have xz                            || missing+=("xz")
	have zstd                          || missing+=("zstd")
	have lspci                         || missing+=("lspci")
	first_have dmidecode lshw inxi hwinfo >/dev/null || missing+=("hardware info (dmidecode/lshw/inxi)")
	first_have ss netstat >/dev/null   || missing+=("socket stats (ss/netstat)")
	have rsync                         || missing+=("rsync")
	first_have less most >/dev/null    || missing+=("pager (less/most)")
	((${#missing[@]} == 0)) || { echo "missing: ${missing[*]}"; return 1; }
}

# Most programs distributed outside the distribution are built for glibc
# and need its dynamic loader; on musl systems gcompat provides one.
t_glibc_programs() {
	local loader d
	case $(uname -m) in
		x86_64) loader=ld-linux-x86-64.so.2 ;;
		aarch64) loader=ld-linux-aarch64.so.1 ;;
		*) echo "unknown glibc loader name for $(uname -m)"; return 2 ;;
	esac
	for d in /lib64 /lib /usr/lib64 /usr/lib; do
		[[ -e $d/$loader ]] && return 0
	done
	echo "no $loader (glibc, or gcompat on musl)"
	return 1
}

t_man_pages() {
	have man || { echo "no man command (man-db or mandoc)"; return 1; }
	man -w man >/dev/null 2>&1 || { echo "no man page for man"; return 1; }
}

t_command_not_found() {
	local shell
	shell=$(login_shell)
	case ${shell##*/} in
		zsh)  zsh -ic 'whence -w command_not_found_handler' >/dev/null 2>&1 ;;
		fish) fish -ic 'functions -q fish_command_not_found' >/dev/null 2>&1 ;;
		*)    bash -ic 'declare -F command_not_found_handle' >/dev/null 2>&1 ;;
	esac || { echo "no command-not-found handler in interactive ${shell##*/}"; return 1; }
}

t_update_alpine_completion() {
	local out
	out=$(bash -ic 'COMP_WORDS=(update-alpine ""); COMP_CWORD=1
		_comp_load -- update-alpine 2>/dev/null || __load_completion update-alpine
		_update_alpine; echo "${COMPREPLY[*]}"' 2>/dev/null)
	[[ " $out " == *" add "* && " $out " == *" del "* ]] ||
		{ echo "bash does not complete update-alpine's commands (got: $out)"; return 1; }
}

t_default_editor() {
	local shell ed
	shell=$(login_shell)
	ed=$("$shell" -l -c 'echo "${VISUAL:-$EDITOR}"' 2>/dev/null </dev/null)
	[[ -n $ed ]] || { echo "neither EDITOR nor VISUAL set in a login shell"; return 1; }
}

t_local_bin_first_in_path() {
	local shell path first
	shell=$(login_shell)
	path=$("$shell" -l -c 'printenv PATH' 2>/dev/null </dev/null)
	first=${path%%:*}
	[[ ${first%/} == "$HOME/.local/bin" ]] || {
		echo "first PATH entry in a login shell is '${first:-unset}'"
		return 1
	}
}

# --------------------------------------------------------------------------
# Localisation
# --------------------------------------------------------------------------

t_utf8_locale() {
	local ctype=${LC_ALL:-${LC_CTYPE:-${LANG:-}}}
	[[ $ctype =~ [Uu][Tt][Ff]-?8 ]] || { echo "session locale is '${ctype:-unset}'"; return 1; }
}

t_spell_dictionary() {
	local p
	for p in /usr/share/hunspell/en_*.dic /usr/share/myspell/en_*.dic \
				/usr/share/myspell/dicts/en_*.dic /usr/lib*/aspell*/en*.multi \
				/usr/share/nuspell/en_*.dic; do
		[[ -e $p ]] && return 0
	done
	echo "no English hunspell/aspell dictionary"
	return 1
}

t_fonts_emoji() {
	have fc-list || { echo "fontconfig missing"; return 1; }
	[[ -n $(fc-list ':charset=1f600' family) ]] || { echo "no font covers U+1F600"; return 1; }
}

t_fonts_cjk() {
	have fc-list || { echo "fontconfig missing"; return 1; }
	[[ -n $(fc-list ':lang=ja' family) ]] || { echo "no Japanese-capable font"; return 1; }
	[[ -n $(fc-list ':lang=zh-cn' family) ]] || { echo "no Simplified Chinese font"; return 1; }
}

# --------------------------------------------------------------------------
# System services
# --------------------------------------------------------------------------

t_network_manager() {
	if proc_running NetworkManager; then
		have nmcli && nmcli -t -f RUNNING general 2>/dev/null | grep -qx running && return 0
		echo "NetworkManager running but nmcli cannot talk to it"
		return 1
	fi
	proc_running connmand systemd-networkd && return 0
	echo "no network management daemon (NetworkManager/ConnMan/systemd-networkd)"
	return 1
}

t_split_dns() {
	# With several name servers in resolv.conf, musl asks them all at once
	# and takes the first answer, so names only a VPN's server knows resolve
	# some of the time. A local server that sends each connection's domains
	# to that connection's servers (NetworkManager's dnsmasq,
	# systemd-resolved) must be the only one listed.
	local ns mode
	ns=$(awk '$1 == "nameserver" { print $2 }' /etc/resolv.conf 2>/dev/null)
	[[ -n $ns ]] || { echo "no name server in /etc/resolv.conf"; return 1; }
	if grep -qvE '^(127\.|::1$)' <<<"$ns"; then
		# shellcheck disable=SC2086
		echo "/etc/resolv.conf lists name servers other than a local one:" $ns
		return 1
	fi
	if proc_running NetworkManager && have gdbus; then
		mode=$(gdbus call --system --dest org.freedesktop.NetworkManager \
			--object-path /org/freedesktop/NetworkManager/DnsManager \
			--method org.freedesktop.DBus.Properties.Get \
			org.freedesktop.NetworkManager.DnsManager Mode 2>/dev/null)
		case $mode in
			*"'dnsmasq'"*)
				proc_running dnsmasq || {
					echo "NetworkManager's DNS mode is dnsmasq, but dnsmasq is not running"
					return 1
				} ;;
			*"'systemd-resolved'"*) ;;
			*)
				echo "NetworkManager's DNS mode is ${mode:-unknown}," \
					"not dnsmasq or systemd-resolved"
				return 1 ;;
		esac
	fi
	have getent || return 0
	timeout 15 getent hosts dl-cdn.alpinelinux.org >/dev/null 2>&1 || {
		echo "dl-cdn.alpinelinux.org does not resolve through the local server"
		return 1
	}
}

t_time_sync() {
	# Two clients fight over the clock (setup-alpine's NTP step adds
	# busybox ntpd unless told otherwise)
	local d running=()
	for d in chronyd systemd-timesyncd ntpd openntpd ntpsec; do
		proc_running "$d" && running+=("$d")
	done
	((${#running[@]} == 1)) && return 0
	((${#running[@]})) || { echo "no NTP client running"; return 1; }
	echo "more than one NTP client running: ${running[*]}"
	return 1
}

t_settings_dbus_services() {
	# Desktop settings panels use these for device name, time/timezone and
	# system language (systemd, openrc-settingsd and others provide them)
	local n missing=()
	for n in org.freedesktop.hostname1 org.freedesktop.timedate1 org.freedesktop.locale1; do
		dbus_name_available --system "$n" || missing+=("$n")
	done
	((${#missing[@]} == 0)) || { echo "missing D-Bus services: ${missing[*]}"; return 1; }
}

t_bluetooth() {
	proc_running bluetoothd && return 0
	service_enabled bluetooth || service_enabled bluetoothd ||
		{ echo "bluetooth service neither running nor enabled at boot"; return 1; }
}

t_printing() {
	have lpstat || { echo "no print system client (lpstat)"; return 1; }
	lpstat -r 2>/dev/null | grep -q 'scheduler is running' ||
		{ echo "print scheduler not running"; return 1; }
}

t_mdns() {
	local name
	name=$(hostname -s 2>/dev/null || hostname)
	[[ $name == localhost ]] && { echo "hostname is still localhost"; return 1; }
	getent hosts "$name.local" >/dev/null 2>&1 && return 0
	if have avahi-resolve; then
		timeout 5 avahi-resolve -n "$name.local" >/dev/null 2>&1 && return 0
	fi
	if have resolvectl; then
		timeout 5 resolvectl query -p mdns "$name.local" >/dev/null 2>&1 && return 0
	fi
	echo "$name.local not published by an mDNS responder (Avahi/resolved)"
	return 1
}

t_firewall() {
	proc_running firewalld && return 0
	grep -qs '^ENABLED=yes' /etc/ufw/ufw.conf && return 0
	local s
	for s in nftables iptables ip6tables awall shorewall ferm; do
		service_enabled "$s" && return 0
	done
	[[ -s /proc/net/ip_tables_names ]] && return 0
	echo "no firewall service active (firewalld/ufw/nftables/iptables)"
	return 1
}

# Containers (Docker, Podman) and VMs (libvirt) on a NAT bridge reach the
# network through the host's forward hook, and a packet has to get past
# every base chain on it: a chain that drops forwarded traffic cuts them off,
# whatever rules the runtimes add in their own tables. Such a chain has to
# accept traffic coming in from their bridges and the replies going back.
# A chain that jumps to others (Docker's own FORWARD chain does) is taken to
# accept them there. Reading the ruleset needs root, so the test is skipped
# when the user cannot get it without a password.
t_firewall_forwarding() {
	local ruleset blocked
	proc_running firewalld && return 0
	ruleset=$(as_root nft list ruleset 2>/dev/null) ||
		{ echo "cannot read the nftables ruleset without root"; return 2; }
	blocked=$(awk -v bridges='(virbr|docker|podman|cni-|br-|lxcbr|lxdbr|incusbr)' '
		/^[ \t]*table / { table = $2 " " $3 }
		/^[ \t]*chain / { inchain = 1; name = $2; drop = out = back = 0; next }
		!inchain { next }
		/hook forward/ && /policy drop/ { drop = 1; next }
		/^[ \t]*}/ {
			if (drop && !(out && back)) print table " " name
			inchain = 0
			next
		}
		/(^|[ \t])(jump|goto)[ \t]/ { out = back = 1 }
		/(^|[ \t])accept([ \t]|$)/ {
			if ($0 ~ /^[ \t]*accept[ \t]*$/) out = back = 1
			if ($0 ~ /iifname/ && $0 ~ bridges) out = 1
			if ($0 ~ /established/ || ($0 ~ /oifname/ && $0 ~ bridges)) back = 1
		}' <<<"$ruleset")
	[[ -z $blocked ]] && return 0
	# shellcheck disable=SC2086,SC2116
	echo "forwarded traffic of container/VM bridges dropped by: $(echo $blocked)"
	return 1
}

# Run as root by t_ipv6_rpfilter: sets up a network namespace joined to the
# host by a veth pair, sends a TCP SYN to port 22 (open in the firewall) at
# the host from an address it has a route back to and at another of its
# addresses from one it has none back to (2001:db8:dead::/64 is
# unreachable), and prints for each "in" or "out": whether it got past
# every input chain, which a counter in a chain of its own that runs after
# every other shows. Needs iproute2's ip (busybox ip has no netns).
rpfilter_probe() {
	local ns=rpftest c v=
	cleanup() {
		ip netns del "$ns" 2>/dev/null
		ip -6 route del unreachable 2001:db8:dead::/64 2>/dev/null
		nft delete table inet rpftest 2>/dev/null
	}
	cleanup
	trap cleanup EXIT
	(
		set -e
		ip netns add "$ns"
		ip link add rpf-host type veth peer name eth0 netns "$ns"
		nmcli device set rpf-host managed no 2>/dev/null || true
		ip addr add fd18::1/64 dev rpf-host nodad
		ip addr add fd18::3/128 dev rpf-host nodad
		ip link set rpf-host up
		ip -n "$ns" addr add fd18::2/64 dev eth0 nodad
		ip -n "$ns" addr add 2001:db8:dead::2/128 dev eth0 nodad
		ip -n "$ns" link set eth0 up
		ip -n "$ns" -6 route add fd18::3/128 dev eth0 src 2001:db8:dead::2
		ip -6 route add unreachable 2001:db8:dead::/64
		nft -f - <<'EOF'
table inet rpftest {
	counter arrived {}
	chain input {
		type filter hook input priority 2147483647; policy accept;
		iifname "rpf-host" tcp dport 22 counter name "arrived"
	}
}
EOF
	) >/dev/null || return 1
	for c in fd18::1 fd18::3; do
		nft reset counter inet rpftest arrived >/dev/null
		ip netns exec "$ns" timeout 2 bash -c 'exec 3<>"/dev/tcp/$1/22"' _ "$c" 2>/dev/null
		nft list counter inet rpftest arrived | grep -Eq 'packets [1-9]' && v+=" in" || v+=" out"
	done
	# shellcheck disable=SC2086
	echo $v
}

# Drop IPv6 packets from source addresses the host has no route back to, which
# are spoofed. IPv4 has the kernel's rp_filter. Needs root, so the test is
# skipped when the user cannot get it without a password.
t_ipv6_rpfilter() {
	local out
	as_root true 2>/dev/null || { echo "cannot set up a test network without root"; return 2; }
	out=$(as_root bash -c "$(declare -f rpfilter_probe); rpfilter_probe" 2>/dev/null) ||
		{ echo "cannot set up a test network (needs iproute2's ip and nft)"; return 1; }
	case $out in
		"in out") return 0 ;;
		"in in") echo "a packet from 2001:db8:dead::2, which has no route back, got in" ;;
		*) echo "cannot tell: a packet to SSH (port 22) from fd18::2 did not get in either" ;;
	esac
	return 1
}

regdom_probe() {
	local tz hwsim= v=
	reg() {
		iw reg get 2>/dev/null |
			awk '/^global/ { g = 1 } g && /^country/ { sub(/:$/, "", $2); print $2; exit }'
	}
	set_tz() {
		gdbus call --system --dest org.freedesktop.timedate1 \
			--object-path /org/freedesktop/timedate1 \
			--method org.freedesktop.timedate1.SetTimezone "$1" false >/dev/null
	}
	# wait_reg COUNTRY: prints the region once it is COUNTRY, or after 10 s
	wait_reg() {
		local i r
		for i in $(seq 20); do
			r=$(reg)
			[[ $r == "$1" ]] && break
			sleep 0.5
		done
		echo "${r:-none}"
	}
	tz=$(gdbus call --system --dest org.freedesktop.timedate1 \
		--object-path /org/freedesktop/timedate1 \
		--method org.freedesktop.DBus.Properties.Get org.freedesktop.timedate1 Timezone \
		2>/dev/null |
		sed -n "s/^(<'\(.*\)'>,)$/\1/p")
	[[ -n $tz ]] || return 1
	cleanup() {
		set_tz "$tz"
		[[ -z $hwsim ]] || modprobe -r mac80211_hwsim
	}
	trap cleanup EXIT
	set_tz Europe/Oslo || return 1
	# A radio appears (a simulated one, unless the machine has Wi-Fi)
	if [[ ! -d /sys/module/mac80211_hwsim ]]; then
		modprobe mac80211_hwsim radios=1 || return 1
		hwsim=1
	fi
	v+=" $(wait_reg NO)"
	# The time zone changes
	set_tz Europe/Berlin || return 1
	v+=" $(wait_reg DE)"
	set_tz UTC || return 1
	v+=" $(wait_reg 00)"
	# shellcheck disable=SC2086
	echo $v
}

# The Wi-Fi region (allowed channels and power, and whether the computer may
# start transmitting on a channel, as a hotspot does) is the time zone's
# country, as it changes. Needs root and mac80211_hwsim for a simulated radio,
# so the test is skipped when the user cannot get root without a password.
t_wifi_region() {
	local out
	as_root true 2>/dev/null || { echo "cannot load a simulated radio without root"; return 2; }
	have iw || { echo "iw is not installed"; return 1; }
	out=$(as_root bash -c "$(declare -f regdom_probe); regdom_probe" 2>/dev/null) || {
		echo "cannot set up a simulated radio (mac80211_hwsim) or set the time zone (timedate1)"
		return 1
	}
	local hotplug changed reset why=()
	read -r hotplug changed reset <<<"$out"
	[[ $hotplug == NO ]] ||
		why+=("a radio appeared with the time zone Europe/Oslo, but the region is $hotplug, not NO")
	[[ $changed == DE ]] ||
		why+=("the time zone changed to Europe/Berlin, but the region is $changed, not DE")
	[[ $reset == 00 ]] ||
		why+=("the time zone changed to UTC, but the region is $reset, not 00 (world)")
	((${#why[@]} == 0)) && return 0
	(IFS=';'; echo "${why[*]}")
	return 1
}

# A network service nobody asked for is something more to attack: sshd is
# installed, but should only run once the user turns it on.
t_sshd_disabled() {
	[ -x /usr/sbin/sshd ] || { echo "sshd is not installed"; return 1; }
	command -v ssh > /dev/null || { echo "ssh is not installed"; return 1; }
	service_enabled sshd && { echo "sshd is enabled"; return 1; }
	proc_running sshd && { echo "sshd is running"; return 1; }
	return 0
}

# The system log should go back days, not minutes, so that it still covers
# a problem when you look into it, and the file system it is on needs the
# room. journald (by default up to 10% of the file system) and syslog
# daemons, whose files logrotate rotates, keep that much; busybox syslogd
# rotates by itself, by default at 200 KiB (-s) with one old file (-b).
t_log_retention() {
	local min_kib=32768 f comm pid= args size=200 old=1 avail
	for f in /proc/[0-9]*/comm; do
		read -r comm <"$f" 2>/dev/null || continue
		[[ $comm == syslogd ]] && pid=${f%/comm}
	done
	if [[ -n $pid &&
		$(readlink -f "$(tr '\0' '\n' <"$pid/cmdline" | head -n1)") == */busybox ]]; then
		mapfile -d '' args <"$pid/cmdline"
		set -- "${args[@]:1}"
		while (($#)); do
			case $1 in
				-s) size=$2; shift ;;
				-s*) size=${1#-s} ;;
				-b) old=$2; shift ;;
				-b*) old=${1#-b} ;;
				-C*) echo "busybox syslogd keeps the log in memory only (-C)"; return 1 ;;
			esac
			shift
		done
		((size == 0 || size * (old + 1) >= min_kib)) || {
			echo "busybox syslogd keeps at most $((size * (old + 1))) KiB of log (-s $size -b $old)"
			return 1
		}
	elif ! proc_running systemd-journald rsyslogd syslog-ng metalog socklog syslogd; then
		echo "no system logger running"
		return 1
	fi
	avail=$(df -Pk /var/log 2>/dev/null | awk 'NR == 2 { print $4 }')
	((${avail:-0} >= min_kib)) || { echo "only ${avail:-0} KiB free for /var/log"; return 1; }
}

# Core dumps are as big as the crashed process's memory, and hold what it
# had in it, so they should not be kept forever. systemd-coredump, apport
# and ABRT remove old ones themselves; another collector needs the handler
# or a periodic job to delete dumps by age (find ... -mtime/-mmin).
t_coredump_cleanup() {
	local pat handler f
	pat=$(cat /proc/sys/kernel/core_pattern)
	[[ $pat == '|'* ]] || { echo "no crash collector"; return 2; }
	handler=${pat#|}
	handler=${handler%% *}
	case ${handler##*/} in
		systemd-coredump | apport | abrt-hook-ccpp) return 0 ;;
	esac
	while read -r f; do
		grep -Eq 'find .*core.*-m(time|min)|find .*-m(time|min).*core' "$f" 2>/dev/null && return 0
	done < <(printf '%s\n' "$handler"; scheduled_job_files)
	echo "nothing deletes old core dumps of $handler by age"
	return 1
}

# SSDs slow down unless the file system tells them which blocks are free,
# either as it frees them (the discard mount option) or now and then
# (fstrim run by a timer or cron job). A device-mapper device (dm-crypt,
# LVM) on an SSD must pass discards through, or neither reaches it.
discards() {
	local sys
	sys=$(readlink -f "$1") || return 1
	[[ -e $sys/partition ]] && sys=${sys%/*}
	(($(cat "$sys/queue/discard_max_bytes" 2>/dev/null || echo 0) > 0))
}

# Whether a block device that drops discards sits on one that takes them.
blocks_discards() {
	local slave
	for slave in "$1"/slaves/*; do
		[[ -e $slave ]] || continue
		discards "$slave" || blocks_discards "$(readlink -f "$slave")" && return 0
	done
	return 1
}

t_ssd_trim() {
	local src mnt fs opts maj min sys need=() blocked=() trims=0
	while read -r src mnt fs opts _; do
		[[ $src == /dev/* ]] || continue
		case $fs in
			ext2 | ext3 | ext4 | xfs | btrfs | f2fs | jfs | vfat | exfat) ;;
			*) continue ;;
		esac
		# By device number: /dev/mapper/* may be nodes, not links to dm-*.
		read -r maj min < <(stat -Lc '%t %T' "$src" 2>/dev/null) || continue
		sys=/sys/dev/block/$((16#$maj)):$((16#$min))
		if ! discards "$sys"; then
			blocks_discards "$(readlink -f "$sys")" && blocked+=("$mnt")
			continue
		fi
		trims=1
		[[ ,$opts, == *,discard[,=]* ]] || need+=("$mnt")
	done </proc/mounts
	((${#blocked[@]} == 0)) ||
		{ echo "device-mapper drops TRIM before the SSD for: ${blocked[*]}"; return 1; }
	((trims)) || { echo "no file system on a device that supports TRIM"; return 2; }
	((${#need[@]} == 0)) && return 0
	if have systemctl && [[ -d /run/systemd/system ]]; then
		systemctl is-enabled fstrim.timer >/dev/null 2>&1 && return 0
	fi
	service_enabled fstrim && return 0
	scheduled_job_files | xargs -r grep -lw fstrim >/dev/null 2>&1 && return 0
	echo "no discard mount option or periodic fstrim for: ${need[*]}"
	return 1
}

t_power_profiles() {
	dbus_name_available --system net.hadess.PowerProfiles && return 0
	dbus_name_available --system org.freedesktop.UPower.PowerProfiles && return 0
	proc_running tuned auto-cpufreq && return 0
	service_enabled tlp && return 0
	echo "no power management service (power-profiles-daemon/tuned/TLP)"
	return 1
}

# An acpid that acts on the power button itself (Alpine's busybox acpid
# runs poweroff) goes around logind, and so around the desktop's setting
# for what the button does.
t_power_button() {
	proc_running acpid || return 0
	if compgen -G "/etc/acpi/PWRF/*" >/dev/null ||
		grep -rqs 'button/power' /etc/acpi/events; then
		echo "acpid handles the power button itself, not logind"
		return 1
	fi
}

# cron runs daily and weekly jobs at a fixed time, often at night, when a
# laptop is off or asleep: something has to run the ones it missed later
# (anacron, fcron, or systemd timers with Persistent=true).
t_missed_jobs_catch_up() {
	if have systemctl && [[ -d /run/systemd/system ]]; then
		systemctl cat '*.timer' 2>/dev/null | grep -q '^Persistent=true' && return 0
	fi
	proc_running fcron && return 0
	if have anacron && [[ -r /etc/anacrontab ]]; then
		scheduled_job_files | xargs -r grep -lw anacron >/dev/null 2>&1 && return 0
		echo "anacron is installed but no cron job runs it"
		return 1
	fi
	echo "nothing runs periodic jobs missed while the machine was off" \
		"(no anacron, fcron or persistent timers)"
	return 1
}

t_coredump_handler() {
	local pat
	pat=$(cat /proc/sys/kernel/core_pattern)
	[[ $pat == '|'* ]] || { echo "core_pattern is '$pat' (no crash collector)"; return 1; }
}

t_mandatory_access_control() {
	if [[ -r /sys/fs/selinux/enforce ]]; then
		[[ $(cat /sys/fs/selinux/enforce) == 1 ]] && return 0
		echo "SELinux present but not enforcing"
		return 1
	fi
	[[ $(cat /sys/module/apparmor/parameters/enabled 2>/dev/null) == Y ]] && return 0
	grep -Eqs '(^|,)(smack|tomoyo)(,|$)' /sys/kernel/security/lsm && return 0
	echo "no MAC security module active (SELinux/AppArmor/Smack/TOMOYO)"
	return 1
}

t_memory_compression() {
	grep -q '^/dev/zram' /proc/swaps && return 0
	[[ $(cat /sys/module/zswap/parameters/enabled 2>/dev/null) == Y ]] && return 0
	echo "neither zram swap nor zswap enabled"
	return 1
}

# The kernel's OOM killer acts only after the system has thrashed, often
# for minutes; a user-space one kills a process before that.
t_userspace_oom_killer() {
	proc_running earlyoom systemd-oomd nohang oomd && return 0
	echo "no user-space OOM killer running (earlyoom, systemd-oomd, nohang)"
	return 1
}

t_firmware() {
	local mod fw f d ok missing=()
	have modinfo || { echo "no modinfo (kmod)"; return 2; }
	while read -r mod _; do
		fw=$(modinfo -F firmware "$mod" 2>/dev/null)
		[[ -n $fw ]] || continue
		ok=0
		while read -r f; do
			for d in /lib/firmware /usr/lib/firmware; do
				compgen -G "$d/$f" >/dev/null || compgen -G "$d/$f.zst" >/dev/null ||
					compgen -G "$d/$f.xz" >/dev/null || continue
				ok=1; break 2
			done
		done <<<"$fw"
		((ok)) || missing+=("$mod")
	done </proc/modules
	((${#missing[@]} == 0)) || {
		echo "no firmware for loaded drivers: ${missing[*]}"
		return 1
	}
}

t_cpu_microcode() {
	# The boot loader loads the CPU vendor's microcode image before the
	# initramfs, or on an atomic install it is in the version's unified
	# kernel image, before the initramfs, as an uncompressed cpio archive.
	# (A VM's CPU takes no updates, so check the configuration rather than
	# the kernel log.) The live ISO's boot configuration is on its boot
	# medium.
	local vendor img f id
	vendor=$(awk -F': ' '$1 ~ /^vendor_id/ { print $2; exit }' /proc/cpuinfo)
	case $vendor in
		GenuineIntel) img=intel-ucode.img ;;
		AuthenticAMD) img=amd-ucode.img ;;
		*) echo "no microcode updates for ${vendor:-this} CPU ($(uname -m))"; return 2 ;;
	esac
	[[ -f /boot/$img ]] || { echo "no /boot/$img"; return 1; }
	id=$(sed -n 's|.*rootflags=subvol=/roots/\([0-9]*\).*|\1|p' /proc/cmdline)
	f=/boot/efi/cervino/$id/linux.efi
	if [[ -n $id && -r $f ]]; then
		grep -qaF "kernel/x86/microcode/$vendor" "$f" && return 0
		echo "$f has no $img"
		return 1
	fi
	for f in /boot/grub/grub.cfg /boot/extlinux.conf \
		/media/*/boot/syslinux/syslinux.cfg /media/*/boot/grub/grub.cfg; do
		[[ -r $f ]] && grep -qF "$img" "$f" && return 0
	done
	echo "no boot loader configuration loads $img"
	return 1
}

# --------------------------------------------------------------------------
# Desktop integration
# --------------------------------------------------------------------------

t_pipewire_audio() {
	proc_running pipewire || { echo "PipeWire is not running"; return 1; }
	proc_running wireplumber pipewire-media-session ||
		{ echo "no PipeWire session manager (WirePlumber) running"; return 1; }
	proc_running pulseaudio && {
		echo "PulseAudio is running instead of PipeWire's replacement"
		return 1
	}
	proc_running pipewire-pulse || { echo "pipewire-pulse is not running"; return 1; }
	[[ -S ${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/pulse/native ]] ||
		{ echo "no PulseAudio-compatible socket in the runtime directory"; return 1; }
}

t_audio_sink() {
	grep -q '^ *[0-9]' /proc/asound/cards 2>/dev/null || {
		echo "no sound card present"
		return 2
	}
	have wpctl || { echo "wpctl missing"; return 1; }
	wpctl inspect @DEFAULT_AUDIO_SINK@ >/dev/null 2>&1 ||
		{ echo "sound card present but PipeWire has no audio sink"; return 1; }
}

# PipeWire's module-rt asks RealtimeKit for real-time scheduling of each
# daemon's data loop, the thread that drives the audio graph and network
# streams (WirePlumber's, AirPlay's); with normal scheduling a busy desktop
# delays it.
t_audio_realtime() {
	local f comm d t s policy found=0 slow=
	for f in /proc/[0-9]*/comm; do
		read -r comm <"$f" 2>/dev/null || continue
		[[ $comm == pipewire || $comm == pipewire-pulse || $comm == wireplumber ]] ||
			continue
		d=${f%/comm}
		[[ -O $d ]] || continue
		for t in "$d"/task/*; do
			read -r comm <"$t/comm" 2>/dev/null || continue
			[[ $comm == data-loop* ]] || continue
			found=1
			read -r s <"$t/stat" 2>/dev/null || continue
			# Field 41, the scheduling policy, counted after "(comm)"
			s=${s##*) }
			read -r -a s <<<"$s"
			policy=${s[38]}
			# SCHED_FIFO is 1, SCHED_RR 2
			[[ $policy == 1 || $policy == 2 ]] || slow+="${slow:+, }${d#/proc/}/${t##*/}"
		done
	done
	((found)) || { echo "no PipeWire data loop thread found"; return 1; }
	[[ -z $slow ]] || {
		echo "PipeWire data loop threads without real-time scheduling: $slow"
		return 1
	}
}

# AirPlay speakers are found through Avahi only while PipeWire's
# module-raop-discover is loaded, which the package's raop.lua does in
# WirePlumber.
t_airplay_discovery() {
	local f comm
	for f in /proc/[0-9]*/comm; do
		read -r comm <"$f" 2>/dev/null || continue
		[[ $comm == wireplumber ]] || continue
		grep -qs libpipewire-module-raop-discover "${f%/comm}/maps" && return 0
	done
	echo "WirePlumber is not looking for AirPlay speakers" \
		"(module-raop-discover not loaded)"
	return 1
}

t_xdg_open() {
	have xdg-open || { echo "xdg-utils not installed"; return 1; }
}

# The Zellij launcher runs zellij in foot, in a Nerd Font, which has the
# symbols Zellij's bars draw with; zellij reads its configuration (the
# system's, or the user's own) without errors; Neovim has AstroNvim's
# configuration; bat, rg, fd and GNU less are installed; foot's own
# launchers are hidden.
t_terminal() {
	local dir file= cmd font="DroidSansM Nerd Font"
	local -a dirs
	IFS=: read -ra dirs <<< "${XDG_DATA_HOME:-$HOME/.local/share}:${XDG_DATA_DIRS:-}"
	((${#dirs[@]} > 1)) || dirs+=(/usr/local/share /usr/share)
	for dir in "${dirs[@]}"; do
		[[ -f $dir/applications/zellij.desktop ]] || continue
		file=$dir/applications/zellij.desktop
		break
	done
	[[ -n $file ]] || { echo "no Zellij launcher"; return 1; }
	cmd=$(sed -n 's/^Exec=\([^ ]*\).*/\1/p' "$file")
	have "$cmd" || { echo "the launcher runs $cmd, which is not installed"; return 1; }
	have zellij || { echo "zellij not installed"; return 1; }
	[[ -n $(fc-list ":family=$font" family) ]] || { echo "no $font"; return 1; }
	zellij setup --check >/dev/null 2>&1 || { echo "zellij's configuration has errors"; return 1; }
	# Neovim's launcher runs it in foot too; nvim reads AstroNvim's
	# configuration, which compiles, and has Alpine's Tree-sitter parsers.
	for dir in "${dirs[@]}"; do
		file=$dir/applications/nvim.desktop
		[[ -f $file ]] && break
	done
	[[ -f $file ]] || { echo "no Neovim launcher"; return 1; }
	cmd=$(sed -n 's/^Exec=\([^ ]*\).*/\1/p' "$file")
	have "$cmd" || { echo "the Neovim launcher runs $cmd, which is not installed"; return 1; }
	have nvim || { echo "neovim not installed"; return 1; }
	local init lua='
		for _, dir in ipairs(vim.fn.stdpath("config_dirs")) do
			local init = dir .. "/init.lua"
			if vim.uv.fs_stat(init) then
				io.write(init, " ", tostring(loadfile(init) ~= nil), " ")
				break
			end
		end
		io.write(#vim.api.nvim_get_runtime_file("parser/python.so", false))'
	init=$(nvim --headless --clean +"lua $lua" +qa 2>&1)
	[[ $init == /etc/xdg/nvim/init.lua\ * ]] ||
		{ echo "nvim reads no AstroNvim configuration"; return 1; }
	[[ $init == *" true "* ]] || { echo "AstroNvim's configuration doesn't compile"; return 1; }
	[[ $init == *" 1" ]] || { echo "nvim has no Tree-sitter parser for Python"; return 1; }
	# The command line tools; less must be GNU less, not busybox's applet.
	for cmd in bat rg fd; do
		have "$cmd" || { echo "$cmd not installed"; return 1; }
	done
	less --version 2>/dev/null | grep -q '^less ' || { echo "GNU less not installed"; return 1; }
	# foot's own launchers stay out of the app grid.
	local name
	for name in foot footclient foot-server; do
		for dir in "${dirs[@]}"; do
			file=$dir/applications/$name.desktop
			[[ -f $file ]] || continue
			grep -Eqx '(NoDisplay|Hidden)=true' "$file" || {
				echo "$name.desktop shows in the app grid"
				return 1
			}
			break
		done
	done
}

# rygel_pid: the PID of a rygel process of this user's, if one runs.
rygel_pid() {
	local f comm
	for f in /proc/[0-9]*/comm; do
		[[ -O $f ]] && read -r comm <"$f" 2>/dev/null && [[ $comm == rygel ]] || continue
		f=${f%/comm}
		echo "${f#/proc/}"
		return 0
	done
	return 1
}

# rygel_listening: true if something listens on Rygel's port (8200, which
# cervino-upnp's media-sharing gives it), from /proc/net/tcp{,6}: local
# address field ending in :2008, state 0A (LISTEN).
rygel_listening() {
	awk '$2 ~ /:2008$/ && $4 == "0A" { found = 1 } END { exit !found }' \
		/proc/net/tcp /proc/net/tcp6 2>/dev/null
}

# GNOME Settings' Media Sharing switch starts Rygel and stops it again. The
# switch adds the current network (gsd-sharing's CurrentNetwork) to the
# rygel service's enabled-connections, as this does; Rygel then serves on
# its fixed port, sharing the folders the switch's page lists
# (MediaExport).
t_media_sharing() {
	local key=org.gnome.settings-daemon.plugins.sharing.service
	local path=/org/gnome/settings-daemon/plugins/sharing/rygel/
	local status network saved pid= err= i
	have rygel || { echo "rygel not installed"; return 1; }
	have gsettings && have gdbus || { echo "gsettings or gdbus missing"; return 2; }
	dbus_name_available --session org.gnome.SettingsDaemon.Sharing ||
		{ echo "gsd-sharing not running"; return 1; }
	status=$(gdbus call --session --dest org.gnome.SettingsDaemon.Sharing \
		--object-path /org/gnome/SettingsDaemon/Sharing \
		--method org.freedesktop.DBus.Properties.GetAll org.gnome.SettingsDaemon.Sharing)
	network=$(sed -n "s/.*'CurrentNetwork': <'\([^']*\)'>.*/\1/p" <<< "$status")
	[[ $status == *"'SharingStatus': <uint32 3>"* && -n $network ]] ||
		{ echo "gsd-sharing doesn't allow sharing on this network: $status"; return 1; }
	saved=$(gsettings get "$key:$path" enabled-connections)
	gsettings set "$key:$path" enabled-connections "['$network']"
	for ((i = 0; i < 30; i++)); do
		pid=$(rygel_pid)
		[[ -n $pid ]] && rygel_listening && break
		sleep 1
	done
	if [[ -z $pid ]]; then
		err="turning Media Sharing on started no Rygel"
	elif ! rygel_listening; then
		err="Rygel doesn't listen on port 8200"
	elif ! grep -qs media-export "/proc/$pid/maps"; then
		err="Rygel doesn't run its MediaExport plugin"
	fi
	gsettings set "$key:$path" enabled-connections "$saved"
	[[ -z $err ]] || { echo "$err"; return 1; }
	# Left on if it was on before.
	[[ $saved == *"'$network'"* ]] && return 0
	for ((i = 0; i < 30; i++)); do
		rygel_pid >/dev/null || return 0
		sleep 1
	done
	echo "turning Media Sharing off didn't stop Rygel"
	return 1
}

# Browsers and other apps keep their passwords in the Secret Service. Reading
# its collections never prompts; if the keyring daemon is not on the session
# bus, D-Bus activation hands the request to it and times out.
t_secret_service() {
	have gdbus || { echo "gdbus missing"; return 2; }
	dbus_name_available --session org.gnome.SessionManager || {
		echo "not in a GNOME session"
		return 2
	}
	gdbus call --session --timeout 15 --dest org.freedesktop.secrets \
		--object-path /org/freedesktop/secrets \
		--method org.freedesktop.DBus.Properties.Get \
		org.freedesktop.Secret.Service Collections >/dev/null 2>&1 ||
		{ echo "no Secret Service (org.freedesktop.secrets) on the session bus"; return 1; }
}

# An automatic login unlocks the login keyring with the passphrase the
# encrypted disk was opened with: pam_cryptsetup_keyring reads it from the
# kernel keyring, where the initramfs's disk-passphrase (on an encrypted
# atomic install's command line) left it, for pam_gnome_keyring.
t_autologin_keyring() {
	# PAM reads /etc/pam.d's over the package's, in /usr/lib/pam.d.
	local pam=/etc/pam.d/gdm-autologin mod=/usr/lib/security/pam_cryptsetup_keyring.so auth
	[[ -r $pam ]] || pam=/usr/lib/pam.d/gdm-autologin
	[[ -r $pam ]] || { echo "no gdm-autologin PAM service (GDM not installed)"; return 2; }
	auth=$(awk '$1 ~ /^-?auth$/ { print $3 }' "$pam" | tr '\n' ' ')
	[[ $auth == *"pam_cryptsetup_keyring.so "*"pam_gnome_keyring.so "* ]] ||
		{ echo "$pam has no pam_cryptsetup_keyring then pam_gnome_keyring in auth: $auth"; return 1; }
	grep -aq libkeyutils "$mod" 2>/dev/null ||
		{ echo "$mod not built with keyutils"; return 1; }
	case " $(cat /proc/cmdline) " in
	*" cryptroot="*) ;;
	*) echo "root not encrypted"; return 2 ;;
	esac
	[[ -f /etc/kernel/cmdline ]] || { echo "not an atomic install"; return 2; }
	case " $(cat /proc/cmdline) " in
	*" cryptkey=EXEC=/usr/libexec/cervino/disk-passphrase "*) ;;
	*) echo "the initramfs does not ask for the passphrase with disk-passphrase"; return 1 ;;
	esac
	grep -q '^features=.*[" ]cervino-passphrase[" ]' /etc/mkinitfs/mkinitfs.conf ||
		{ echo "mkinitfs.conf lacks the cervino-passphrase feature"; return 1; }
}

# tty1 showed boot-splash, not its login prompt, from the end of the boot
# until GDM's display server had the screen, and handed it over: what
# /run/cervino-boot-splash says.
t_boot_splash() {
	local how
	grep -q '^tty1:.*/usr/libexec/cervino/boot-splash ' /etc/inittab ||
		{ echo "inittab does not start tty1's getty through boot-splash"; return 1; }
	service_enabled gdm || { echo "gdm not enabled"; return 2; }
	how=$(cat /run/cervino-boot-splash 2>/dev/null) ||
		{ echo "boot-splash has not run this boot"; return 1; }
	case $how in
	"handed over on tty"* | "display server already up") return 0 ;;
	"no framebuffer" | "not on screen") echo "not shown: $how"; return 2 ;;
	*) echo "boot-splash: $how"; return 1 ;;
	esac
}

# The initramfs's passphrase prompt is on screen: the console had a frame
# buffer before the root, which the passphrase opens, was mounted. On a PC
# the firmware's does; a Pi's firmware leaves one only sometimes, so there
# the KMS driver (vc4: the initramfs's cervino-pi-display feature, and
# modules= on the command line, which loads it and what its HDMI waits for
# before the prompt) has to be up by then.
# Without one, the screen stays blank at the prompt and the boot looks hung.
t_passphrase_prompt_visible() {
	local log fb root pi=
	case " $(cat /proc/cmdline) " in
	*" cryptroot="*) ;;
	*) echo "root not encrypted"; return 2 ;;
	esac
	grep -q "Raspberry Pi" /proc/device-tree/model 2>/dev/null && pi=1
	log=$(dmesg 2>/dev/null) || { echo "cannot read the kernel log"; return 2; }
	# The kernel log's time stamps ([   71.276119]), in seconds.
	if [[ -n $pi ]]; then
		fb=$(sed -n 's/^\[ *\([0-9.]*\)\] \[drm\] Initialized vc4 .*/\1/p' <<<"$log" | head -n1)
	else
		fb=$(sed -n 's/^\[ *\([0-9.]*\)\] Console: switching to .*frame buffer device.*/\1/p' <<<"$log" | head -n1)
	fi
	root=$(sed -n 's/^\[ *\([0-9.]*\)\] BTRFS info .*: first mount of filesystem.*/\1/p' <<<"$log" | head -n1)
	[[ -n $root ]] || { echo "the root's mount is not in the kernel log"; return 2; }
	[[ -n $fb ]] || { echo "no frame buffer console"; return 1; }
	awk -v fb="$fb" -v root="$root" 'BEGIN { exit !(fb < root) }' && return 0
	if [[ -n $pi ]]; then
		echo "vc4 up at ${fb}s, after the root was mounted (${root}s): the prompt is shown only if the firmware left a framebuffer"
		grep -q '^features=.*[" ]cervino-pi-display[" ]' /etc/mkinitfs/mkinitfs.conf ||
			echo "mkinitfs.conf lacks the cervino-pi-display feature"
		local m
		for m in i2c-brcmstb snd-soc-hdmi-codec vc4; do
			grep -Eq "(^| )modules=([^ ]*,)?$m(,| |\$)" /proc/cmdline ||
				echo "the command line's modules= lacks $m"
		done
	else
		echo "frame buffer console at ${fb}s, after the root was mounted (${root}s): the prompt was not shown"
	fi
	return 1
}

t_app_store_sandbox() {
	have flatpak || { echo "Flatpak not installed"; return 1; }
	[[ -n $(flatpak remotes --columns=name 2>/dev/null) ]] || {
		echo "no Flatpak remote configured"
		return 1
	}
	umount -V 2>/dev/null | grep -q util-linux ||
		{ echo "umount is not util-linux's"; return 1; }
}

# apk checks package signatures, but over plain HTTP anyone on the path
# sees what is installed and can hold back updates. Local repositories
# (paths, like the install medium) and comments are fine. apk 3 also reads
# the repositories.d lists (where cervino-desktop puts its repo).
t_package_repos_https() {
	local f plain=
	[[ -r /etc/apk/repositories ]] || { echo "no /etc/apk/repositories"; return 1; }
	for f in /etc/apk/repositories /etc/apk/repositories.d/*.list; do
		[[ -r $f ]] || continue
		plain+=" $(grep -Ev '^[[:space:]]*(@[^[:space:]]+[[:space:]]+)?(#|/|https://|$)' "$f")"
	done
	[[ -z ${plain// /} ]] && return 0
	# shellcheck disable=SC2086
	echo "repositories not fetched over HTTPS:" $plain
	return 1
}

t_app_store_distro_packages() {
	# GNOME Software lists the distribution's packages through a packaging
	# plugin (PackageKit, apk, ...) and the distribution's AppStream catalog.
	# gnome-software-cmd runs the same plugins as the app, so a search there
	# finds what a search in the app would. Before searching it refreshes
	# every plugin's metadata, which the app does in the background; fwupd's
	# (firmware from LVFS, not packages) can take minutes to fail when LVFS
	# is slow, so that plugin is left out.
	have gnome-software || { echo "GNOME Software not installed"; return 2; }
	dbus_name_available --session org.gnome.SessionManager || {
		echo "not in a GNOME session"
		return 2
	}
	# An image-based system (a read-only btrfs root) installs apps only from
	# Flatpak, as Fedora Silverblue's GNOME Software does.
	if have btrfs && [[ $(btrfs property get -ts / ro 2>/dev/null) == ro=true ]]; then
		echo "the system is read-only: apps come from Flatpak"
		return 2
	fi
	local cmd out why
	cmd=$(first_have /usr/libexec/gnome-software-cmd /usr/lib/gnome-software/gnome-software-cmd) ||
		{ echo "no gnome-software-cmd"; return 2; }
	# --verbose logs to stdout too, which shows why a plugin failed
	out=$(timeout 120 "$cmd" --verbose --plugin-blocklist=fwupd --show-results \
		--refine-flags=origin search gimp 2>&1)
	# apk-polkit reports an up-to-date index as an error: not the cause
	why=$(grep -Eo "Failed to (refresh|setup) plugin .*" <<<"$out" |
		grep -v "file is unchanged" | head -n1)
	grep -Eq '^bundle-kind: +package$' <<<"$out" && return 0
	echo "GNOME Software finds no distribution package for 'gimp'${why:+ ($why)}"
	return 1
}

t_app_store_firmware_updates() {
	# GNOME Software offers OEM firmware updates (UEFI, SSDs, docks, ...)
	# through its fwupd plugin, which asks the fwupd daemon over D-Bus; fwupd
	# downloads them from the LVFS. A VM has no device fwupd can update, so
	# this checks the pieces are in place, not that an update is offered.
	have gnome-software || { echo "GNOME Software not installed"; return 2; }
	compgen -G "/usr/lib*/gnome-software/plugins-*/libgs_plugin_fwupd.so" >/dev/null ||
		compgen -G "/usr/lib/*-linux-gnu/gnome-software/plugins-*/libgs_plugin_fwupd.so" >/dev/null ||
		{ echo "GNOME Software has no fwupd plugin"; return 1; }
	# Reading a property starts the daemon if D-Bus activates it on demand
	have gdbus || { echo "gdbus missing"; return 1; }
	timeout 30 gdbus call --system --dest org.freedesktop.fwupd --object-path / \
		--method org.freedesktop.DBus.Properties.Get org.freedesktop.fwupd DaemonVersion \
		>/dev/null 2>&1 ||
		{ echo "fwupd daemon does not answer on the system bus"; return 1; }
	have fwupdmgr || { echo "fwupdmgr missing"; return 1; }
	timeout 30 fwupdmgr get-remotes --json 2>/dev/null |
		awk -F'"' '
			$2 == "Id" { id = $4 }
			$2 == "Enabled" && id == "lvfs" && /true/ { found = 1 }
			END { exit !found }' ||
		{ echo "LVFS remote not enabled in fwupd"; return 1; }
}

t_logout_not_blocked_by_shell() {
	# Starts a real logout and cancels it again. gnome-session asks every
	# registered client whether the session may end, and lists a client that
	# does not answer within a second as a "Not responding" inhibitor, so the
	# logout dialog waits out its 60 s countdown. This registers its own client
	# that refuses the logout (so the session never actually ends), reads the
	# inhibitors while the dialog is up, then presses Escape on the dialog
	# through Mutter's RemoteDesktop API, which cancels the logout.
	have gjs || { echo "gjs missing"; return 2; }
	dbus_name_available --session org.gnome.SessionManager || {
		echo "not in a GNOME session"
		return 2
	}
	dbus_name_available --session org.gnome.Mutter.RemoteDesktop || {
		echo "no Mutter RemoteDesktop API to cancel the logout"
		return 2
	}
	timeout 60 gjs "$(dirname "${BASH_SOURCE[0]}")/logout-probe.js"
}

t_video_acceleration() {
	# VA-API is available when libva and at least one VA driver are
	# installed. Only a GPU whose kernel driver has VA support (Intel, AMD,
	# NVIDIA via nouveau) must also answer vainfo: a VM without GPU access has
	# no render node, or one (virtio-gpu, ...) that VA-API cannot use.
	local lib drv node kdrv drivers=() bad=()
	for lib in /usr/lib/libva.so.2 /usr/lib64/libva.so.2 /usr/lib/*-linux-gnu/libva.so.2; do
		[[ -e $lib ]] && break
		lib=
	done
	[[ -n $lib ]] || { echo "libva not installed"; return 1; }
	for drv in /usr/lib/dri/*_drv_video.so /usr/lib64/dri/*_drv_video.so \
				/usr/lib/*-linux-gnu/dri/*_drv_video.so; do
		[[ -e $drv ]] && drivers+=("$(basename "$drv" _drv_video.so)")
	done
	((${#drivers[@]} > 0)) || { echo "no VA-API drivers installed"; return 1; }
	for node in /dev/dri/renderD*; do
		[[ -e $node ]] || continue
		kdrv=$(basename "$(readlink -f "/sys/class/drm/${node##*/}/device/driver")")
		case $kdrv in
			i915 | xe | amdgpu | radeon | nouveau) ;;
			*) continue ;;
		esac
		have vainfo || { echo "vainfo missing"; return 1; }
		timeout 20 vainfo --display drm --device "$node" >/dev/null 2>&1 || bad+=("$node ($kdrv)")
	done
	((${#bad[@]} == 0)) || { echo "VA-API does not work on ${bad[*]}"; return 1; }
}

t_media_decoders() {
	# GStreamer (Showtime, the file previews, WebKit's media) has a decoder
	# for the formats of the usual video files: H.264, HEVC, AV1 and AAC, and
	# the AC-3, E-AC-3 and DTS sound tracks, which only gst-libav decodes.
	# AV1 needs dav1d's decoder: libaom's is too slow for 1080p on a Pi.
	have gjs || { echo "gjs missing"; return 2; }
	local missing
	missing=$(timeout 60 gjs -c '
		imports.gi.versions.Gst = "1.0";
		const Gst = imports.gi.Gst;
		Gst.init(null);
		const formats = {
			"H.264": "video/x-h264", "HEVC": "video/x-h265",
			"AV1": "video/x-av1", "AAC": "audio/mpeg, mpegversion=(int)4",
			"AC-3": "audio/x-ac3", "E-AC-3": "audio/x-eac3", "DTS": "audio/x-dts",
		};
		const decoders = Gst.ElementFactory.list_get_elements(
			Gst.ELEMENT_FACTORY_TYPE_DECODER, Gst.Rank.MARGINAL);
		const missing = Object.keys(formats).filter(name => !decoders.some(f =>
			f.can_sink_any_caps(Gst.Caps.from_string(formats[name]))));
		if (!Gst.ElementFactory.find("dav1ddec"))
			missing.push("AV1 (dav1d)");
		print(missing.join(" "));
	') || { echo "could not query GStreamer"; return 1; }
	[[ -z $missing ]] || { echo "no decoder for $missing"; return 1; }
}

t_vlc_hevc_hardware_decoding() {
	# VLC (Raspberry Pi OS's patches) decodes HEVC on the Pi's decoder,
	# rpi-hevc-dec (Pi 4 and 5), through FFmpeg's V4L2 request hwaccel,
	# handing the frames on as DRM PRIME buffers. This plays a short clip in
	# the session's video output: VLC logs the DRM PRIME path only if the
	# output takes those frames, FFmpeg the hwaccel only if it opened the
	# decoder (its buffers come from /dev/dma_heap, which udev gives the
	# seat's user), and the decoder's interrupts show it decoded frames.
	local n dev="" irq="" before=0 after=0 log
	for n in /sys/class/video4linux/video*/name; do
		[[ -r $n && $(<"$n") == rpi-hevc-dec ]] || continue
		dev=$(basename "$(readlink -f "${n%/name}/device")")
		break
	done
	[[ -n $dev ]] || { echo "no HEVC decoder hardware (rpi-hevc-dec)"; return 2; }
	have cvlc || { echo "VLC not installed"; return 2; }
	[[ -n ${WAYLAND_DISPLAY:-}${DISPLAY:-} ]] || {
		echo "not in a graphical session"
		return 2
	}
	# The driver names its interrupt after its device
	for n in /sys/kernel/irq/*/actions; do
		[[ ,$(<"$n"), == *",$dev,"* ]] && { irq=${n%/actions}/per_cpu_count; break; }
	done
	[[ -n $irq ]] && before=$(($(tr , + <"$irq")))
	log=$(timeout 60 cvlc -vv --play-and-exit --no-audio --no-video-title-show \
		"$(dirname "${BASH_SOURCE[0]}")/hevc-probe.mp4" 2>&1) ||
		{ echo "VLC could not play the HEVC clip"; return 1; }
	[[ -n $irq ]] && after=$(($(tr , + <"$irq")))
	grep -q 'Using DRM Video Accel for hardware decoding' <<<"$log" ||
		{ echo "VLC decoded HEVC in software"; return 1; }
	grep -q 'Hwaccel V4L2 HEVC' <<<"$log" ||
		{ echo "FFmpeg's V4L2 request hwaccel did not start"; return 1; }
	[[ -z $irq ]] || ((after > before)) ||
		{ echo "the HEVC decoder ($dev) decoded no frames"; return 1; }
}

t_gstreamer_hevc_hardware_decoding() {
	# GStreamer (Raspberry Pi OS's patches) decodes HEVC on the Pi's decoder,
	# rpi-hevc-dec, with v4l2codecs' v4l2slh265dec, which outranks
	# gst-libav's software decoder, so Showtime and WebKit use it. This
	# decodes a short clip and converts it to I420 in system memory, which
	# needs the decoder's SAND format (NV12_128C8) in both gst-plugins-bad
	# and gst-plugins-base; the decoder's interrupts show it decoded frames.
	local n dev="" irq="" before=0 after=0 err
	for n in /sys/class/video4linux/video*/name; do
		[[ -r $n && $(<"$n") == rpi-hevc-dec ]] || continue
		dev=$(basename "$(readlink -f "${n%/name}/device")")
		break
	done
	[[ -n $dev ]] || { echo "no HEVC decoder hardware (rpi-hevc-dec)"; return 2; }
	have gjs || { echo "gjs missing"; return 2; }
	for n in /sys/kernel/irq/*/actions; do
		[[ ,$(<"$n"), == *",$dev,"* ]] && { irq=${n%/actions}/per_cpu_count; break; }
	done
	[[ -n $irq ]] && before=$(($(tr , + <"$irq")))
	err=$(timeout 60 gjs -c '
		imports.gi.versions.Gst = "1.0";
		const Gst = imports.gi.Gst;
		Gst.init(null);
		let problem = "";
		if (!Gst.ElementFactory.find("v4l2slh265dec")) {
			problem = "GStreamer has no v4l2slh265dec";
		} else {
			const pipeline = Gst.parse_launch(`filesrc location="${ARGV[0]}" !
				qtdemux ! h265parse ! v4l2slh265dec ! videoconvert !
				video/x-raw,format=I420 ! fakesink`);
			pipeline.set_state(Gst.State.PLAYING);
			const msg = pipeline.get_bus().timed_pop_filtered(50 * Gst.SECOND,
				Gst.MessageType.EOS | Gst.MessageType.ERROR);
			pipeline.set_state(Gst.State.NULL);
			if (!msg)
				problem = "GStreamer did not finish decoding the HEVC clip";
			else if (msg.type === Gst.MessageType.ERROR)
				problem = "GStreamer could not decode the HEVC clip: " +
					msg.parse_error()[0].message;
		}
		print(problem);
	' "$(dirname "${BASH_SOURCE[0]}")/hevc-probe.mp4" 2>&1) ||
		{ echo "could not run GStreamer: $err"; return 1; }
	[[ -z $err ]] || { echo "$err"; return 1; }
	[[ -n $irq ]] && after=$(($(tr , + <"$irq")))
	[[ -z $irq ]] || ((after > before)) ||
		{ echo "the HEVC decoder ($dev) decoded no frames"; return 1; }
}

t_browser_drm() {
	# Streaming services (Netflix, Spotify, Disney+, ...) need Widevine,
	# which Firefox downloads from Google the first time a page asks for it,
	# where Mozilla offers it (not Linux on aarch64: there the system has to
	# provide it, through MOZ_GMP_PATH). The CDM is built for glibc: on musl
	# it needs gcompat. This opens the probe page in a headless Firefox with
	# a new profile, which gets the CDM and has it make a license request.
	local ff dir i result crashes=0
	ff=$(first_have firefox firefox-esr) || { echo "Firefox not installed"; return 2; }
	have pkill || { echo "pkill missing"; return 2; }
	dir=$(mktemp -d) || return 1
	mkdir "$dir/profile"
	# The probe's console lines go to stdout. On Linux Firefox asks before
	# it plays DRM video: media.eme.enabled is what its "Enable DRM" button
	# turns on.
	printf 'user_pref("%s", %s);\n' devtools.console.stdout.content true \
		media.eme.enabled true browser.shell.checkDefaultBrowser false \
		datareporting.policy.dataSubmissionEnabled false >"$dir/profile/user.js"
	# TMPDIR: where Firefox downloads the CDM to, deleted with the rest
	TMPDIR=$dir "$ff" --headless --no-remote --profile "$dir/profile" \
		"file://$(realpath "$(dirname "${BASH_SOURCE[0]}")")/widevine-probe.html" >"$dir/out" 2>&1 &
	# The page retries for over a minute while Firefox downloads the CDM,
	# which is no use once the CDM's process keeps crashing
	for ((i = 0; i < 150; i++)); do
		result=$(sed -n 's/^console\.log: "widevine-probe: \(.*\)"$/\1/p' "$dir/out" | tail -n1)
		[[ $result == ok* || $result == error* ]] && break
		crashes=$(grep -c 'exited on signal' "$dir/out")
		((crashes < 3)) || break
		sleep 1
	done
	# The launcher may be a script that keeps running: end Firefox itself
	pkill -f -- "--profile $dir/profile"
	wait
	if [[ $result == ok* ]]; then
		rm -rf "$dir"
		return 0
	fi
	# Firefox answers NotSupportedError both when Widevine is turned off in
	# its preferences and when it has none
	if ((crashes >= 3)); then
		echo "Firefox's Widevine process crashes (IFUNCs or glibc symbols" \
			"musl lacks?): ${result:-no result}"
	elif [[ ! -d $dir/profile/gmp-widevinecdm && -z ${MOZ_GMP_PATH:-} ]]; then
		echo "Firefox has no Widevine: turned off in its preferences," \
			"or not downloaded and MOZ_GMP_PATH not set (${result:-no result})"
	elif [[ $result == *NotSupportedError* ]]; then
		echo "Firefox does not offer Widevine (turned off in its preferences?)"
	else
		echo "Firefox has Widevine but it does not run (gcompat on musl?): ${result:-no result}"
	fi
	rm -rf "$dir"
	return 1
}

t_spice_agent() {
	[[ -e /dev/virtio-ports/com.redhat.spice.0 ]] || { echo "not a SPICE VM"; return 2; }
	proc_running spice-vdagent spice-vdagentd ||
		{ echo "SPICE channel present but spice-vdagent not running"; return 1; }
}

# --------------------------------------------------------------------------

echo "== Shell and command line =="
run_test "Full-featured interactive login shell"       t_interactive_shell
run_test "Privilege escalation for admin users"        t_privilege_escalation
run_test "Home directory private to its user"          t_private_home
run_test "Root password login locked"                  t_root_locked
run_test "Rootless containers: subordinate IDs, tun"    t_rootless_containers
run_test "Standard CLI tools installed"                t_cli_tools
run_test "glibc programs can run (gcompat on musl)"    t_glibc_programs
run_test "Manual pages installed"                      t_man_pages
run_test "Command-not-found handler in shell"          t_command_not_found
run_test "bash completes update-alpine"                 t_update_alpine_completion
run_test "Default editor set"                          t_default_editor
# shellcheck disable=SC2088
run_test "~/.local/bin first in PATH"                  t_local_bin_first_in_path

echo
echo "== Localisation and fonts =="
run_test "UTF-8 locale active"                         t_utf8_locale
run_test "English spell-check dictionary"              t_spell_dictionary
run_test "Emoji font installed"                        t_fonts_emoji
run_test "CJK fonts installed"                         t_fonts_cjk

echo
echo "== System services =="
run_test "Network management daemon running"           t_network_manager
run_test "Per-connection DNS (VPN split DNS)"           t_split_dns
run_test "Network time synchronisation"                t_time_sync
run_test "hostname1/timedate1/locale1 D-Bus services"  t_settings_dbus_services
run_test "Bluetooth service enabled"                   t_bluetooth
run_test "Printing available"                          t_printing
run_test "mDNS hostname published"                      t_mdns
run_test "Firewall active"                             t_firewall
run_test "Firewall forwards container and VM traffic"  t_firewall_forwarding
run_test "IPv6 reverse path filter"                     t_ipv6_rpfilter
run_test "Wi-Fi region follows the time zone"          t_wifi_region
run_test "SSH installed, server disabled by default"  t_sshd_disabled
run_test "Power management service"                    t_power_profiles
run_test "Power button left to logind"                 t_power_button
run_test "System log keeps enough history"             t_log_retention
run_test "Crash dump collector configured"             t_coredump_handler
run_test "Old core dumps removed"                      t_coredump_cleanup
run_test "Missed periodic jobs run later"              t_missed_jobs_catch_up
run_test "Mandatory access control active"             t_mandatory_access_control
run_test "Compressed swap (zram or zswap)"             t_memory_compression
run_test "User-space OOM killer running"               t_userspace_oom_killer
run_test "SSD TRIM enabled or scheduled"               t_ssd_trim
run_test "Device firmware installed"                   t_firmware
run_test "CPU microcode loaded at boot"                t_cpu_microcode

echo
echo "== Desktop integration =="
run_test "PipeWire is the sound server"                t_pipewire_audio
run_test "Audio output device available"               t_audio_sink
run_test "Audio threads run with real-time priority"   t_audio_realtime
run_test "AirPlay speaker discovery enabled"           t_airplay_discovery
run_test "xdg-open available"                          t_xdg_open
run_test "Terminal (Zellij in foot, AstroNvim)"        t_terminal
run_test "Media sharing (Rygel) from GNOME Settings"    t_media_sharing
run_test "Password storage (Secret Service)"           t_secret_service
run_test "Autologin unlocks keyring (disk passphrase)"  t_autologin_keyring
run_test "Disk passphrase prompt on screen"             t_passphrase_prompt_visible
run_test "Boot splash until GDM, not a login prompt"    t_boot_splash
run_test "Sandboxed app store (Flatpak)"               t_app_store_sandbox
run_test "Package repositories fetched over HTTPS"     t_package_repos_https
run_test "Distribution packages in GNOME Software"     t_app_store_distro_packages
run_test "Firmware updates in GNOME Software"          t_app_store_firmware_updates
run_test "VA-API video acceleration available"         t_video_acceleration
run_test "Decoders for common video and audio formats" t_media_decoders
run_test "Hardware HEVC decoding in VLC"               t_vlc_hevc_hardware_decoding
run_test "Hardware HEVC decoding in GStreamer"         t_gstreamer_hevc_hardware_decoding
run_test "DRM video in the browser (Widevine)"         t_browser_drm
run_test "SPICE guest agent (VM clipboard/resize)"     t_spice_agent
run_test "Logout not blocked by GNOME Shell"           t_logout_not_blocked_by_shell

echo
printf 'Passed: %d  Failed: %d  Skipped: %d\n' "$PASS" "$FAIL" "$SKIP"
exit "$FAIL"
