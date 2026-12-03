#!/bin/sh
# ci/update-test.sh REPO_DIR
#
# Tests update-alpine, from the cervino-desktop package the build wrote to
# REPO_DIR (laid out as <branch>/<arch>/, as in out/repo), in containers of
# plain Alpine (CONTAINER: podman, else docker), where it runs in seconds:
# - on the package's release: it upgrades the packages and checks for a
#   newer release;
# - on the release before, with a stand-in cervino-desktop installed from a
#   signed repo served over HTTP in the container, whose cervino.list names
#   that repo: while the repo has no packages for the newer release, it
#   offers nothing and changes nothing; once it has, it offers the newer
#   release, and turning that down changes nothing; then, accepted, it
#   upgrades the system to it, cervino-desktop and cervino.list included,
#   and installs GRUB again;
# - cervino-desktop's grub-install (which installs GRUB again), against
#   stand-ins for the EFI system partition, fstab and /sys.
# The stand-in holds only cervino.list, so this doesn't install GNOME.
# Prints results as test/features.sh does and exits with the number of
# failed tests.

set -eu

passed=0 failed=0
pass() {
	passed=$((passed + 1))
	printf '[PASS] %s\n' "$1"
}
# fail DESCRIPTION REASON
fail() {
	failed=$((failed + 1))
	printf '[FAIL] %s\n' "$1"
	printf '%s\n' "$2" | sed 's/^/       /'
}

# Inside the container, as root.

repos=/etc/apk/repositories
list=/etc/apk/repositories.d/cervino.list
cervino=http://127.0.0.1:8080

# run ANSWERS: runs update-alpine with ANSWERS (printf %b) as its input, into
# $out and $rc.
run() {
	rc=0
	out=$(printf '%b' "$1" | timeout 600 update-alpine 2>&1) || rc=$?
}
# run_fail DESCRIPTION REASON: fails a test with update-alpine's last output.
run_fail() {
	fail "$1" "$2; update-alpine exited with $rc:
$(printf '%s\n' "$out" | tail -n 8)"
}
# left_to_upgrade: prints what apk would still upgrade.
left_to_upgrade() {
	apk upgrade --simulate 2>&1 | grep -E '^\([0-9]+/[0-9]+\) (Upgrading|Replacing)' || true
}

# On the package's release: the packages are upgraded and a newer release
# looked for (and offered, when the image was built on an older branch).
t_current() {
	desc="update-alpine upgrades the packages"
	run ''
	[ "$rc" = 0 ] || { run_fail "$desc" "it failed"; return 1; }
	printf '%s\n' "$out" | grep -Eq 'is the latest release|is available' ||
		{ run_fail "$desc" "it did not check for a newer release"; return 1; }
	left=$(left_to_upgrade)
	[ -z "$left" ] || { fail "$desc" "packages left to upgrade:
$left"; return 1; }
	pass "$desc"
}

# cervino_repo BRANCH VERSION: publishes a stand-in cervino-desktop VERSION,
# which holds only a cervino.list naming its own repo, as BRANCH's repo
# under $cervino, signed with a key apk trusts.
cervino_repo() {
	dir=/srv/$1/$(apk --print-arch)
	mkdir -p /stand-in/"$1"/etc/apk/repositories.d "$dir"
	echo "$cervino/$1" > /stand-in/"$1"/etc/apk/repositories.d/cervino.list
	apk mkpkg -F /stand-in/"$1" -I name:cervino-desktop -I version:"$2" \
		-I arch:"$(apk --print-arch)" -I description:stand-in -I license:none \
		--sign-key /cervino-test.rsa -o "$dir"/cervino-desktop-"$2".apk &&
		apk mkndx --sign-key /cervino-test.rsa -o "$dir"/APKINDEX.tar.gz "$dir"/*.apk > /dev/null
}

# Installs the stand-in cervino-desktop from its repo for this release, served
# on $cervino.
setup_cervino() {
	release=$(cut -d. -f1,2 /etc/alpine-release)
	apk add -q openssl busybox-extras &&
		openssl genrsa -out /cervino-test.rsa 2048 2> /dev/null &&
		openssl rsa -in /cervino-test.rsa -pubout \
			-out /etc/apk/keys/cervino-test.rsa.pub 2> /dev/null &&
		cervino_repo "v$release" 1-r0 &&
		busybox-extras httpd -p "${cervino#http://}" -h /srv &&
		apk add -q -X "$cervino/v$release" cervino-desktop &&
		[ "$(cat "$list")" = "$cervino/v$release" ]
}

# save: keeps copies of the repository lists; unchanged DESCRIPTION: fails
# DESCRIPTION if they changed since.
save() {
	cp "$repos" /repositories.orig
	cp "$list" /cervino.list.orig
}
unchanged() {
	cmp -s "$repos" /repositories.orig && cmp -s "$list" /cervino.list.orig && return 0
	fail "$1" "the repository lists changed:
$(diff /repositories.orig "$repos"; diff /cervino.list.orig "$list")"
	return 1
}

# On the release before the package's: while cervino-desktop's repo has no
# packages for the newer release, it is not offered.
t_unpublished() {
	desc="update-alpine waits for cervino-desktop's repo to have the newer release"
	save
	run ''
	[ "$rc" = 0 ] || { run_fail "$desc" "it failed"; return 1; }
	new=$(printf '%s\n' "$out" |
		sed -n 's/^Alpine Linux \([0-9]*\.[0-9]*\) is out, but Cervino.*/\1/p')
	[ -n "$new" ] || {
		run_fail "$desc" "it did not say the repo has no packages for a newer release"
		return 1
	}
	unchanged "$desc" || return 1
	pass "$desc"
}

# Then, with the repo published, it is offered, and turning it down leaves
# the repository lists alone.
t_offer() {
	desc="update-alpine offers a newer release; turning it down changes nothing"
	cervino_repo "v$new" 2-r0 || {
		fail "$desc" "could not publish the stand-in for v$new"
		return 1
	}
	save
	run ''
	[ "$rc" = 0 ] || { run_fail "$desc" "it failed"; return 1; }
	printf '%s\n' "$out" | grep -q "Alpine Linux $new is available (this system runs $release)" ||
		{ run_fail "$desc" "it offered no newer release"; return 1; }
	unchanged "$desc" || return 1
	pass "$desc"
}

# Then, accepted (and the restart turned down), the system is upgraded to it.
t_upgrade() {
	desc="update-alpine upgrades to the newer release"
	run 'y\nn\n'
	[ "$rc" = 0 ] || { run_fail "$desc" "it failed"; return 1; }
	printf '%s\n' "$out" | grep -q "^The system now runs Alpine Linux $new\\." ||
		{ run_fail "$desc" "it did not say it upgraded to $new"; return 1; }
	case $(cat /etc/alpine-release) in "$new".*) ;; *)
		fail "$desc" \
			"it said it upgraded to $new, but /etc/alpine-release is $(cat /etc/alpine-release)"
		return 1
	esac
	grep -q "/v$new/main" "$repos" && ! grep -q "/v$release/" "$repos" ||
		{ fail "$desc" "$repos not moved to v$new:
$(cat "$repos")"; return 1; }
	[ "$(cat "$list")" = "$cervino/v$new" ] ||
		{ fail "$desc" "$list not moved to v$new: $(cat "$list")"; return 1; }
	[ ! -e "$list.apk-new" ] ||
		{ fail "$desc" "$list.apk-new left behind"; return 1; }
	apk list --installed cervino-desktop 2> /dev/null | grep -q '^cervino-desktop-2-r0 ' || {
		fail "$desc" \
			"cervino-desktop not upgraded to v$new's: $(apk list --installed cervino-desktop 2>&1)"
		return 1
	}
	[ -e /grub-install-ran ] ||
		{ fail "$desc" "it did not install GRUB again ($grub)"; return 1; }
	left=$(left_to_upgrade)
	[ -z "$left" ] || { fail "$desc" "packages left to upgrade:
$left"; return 1; }
	pass "$desc"
}

# The GRUB reinstall (cervino-desktop's grub-install), run against a stand-in
# EFI system partition, fstab and /sys, with stand-ins for grub-install
# (which logs its arguments and writes a GRUB 2.16 loader), mount and
# umount, which log theirs.
grub=/usr/libexec/cervino/grub-install
g=/grub-test
case $(uname -m) in
x86_64) gtarget=x86_64-efi gfwa=x64 ;;
aarch64) gtarget=arm64-efi gfwa=aa64 ;;
esac

# grub_setup: an empty stand-in system; grub_run: runs grub-install in it,
# into $out and $rc, with $g/log what the stand-ins were run with.
grub_setup() {
	# In a throwaway container: its /boot and GRUB modules are the stand-ins.
	# shellcheck disable=SC2114
	rm -rf "$g" /boot /usr/lib/grub
	mkdir -p "$g"/bin "$g"/sys/class/block /boot /usr/lib/grub
	: > "$g"/mounts
	: > "$g"/fstab
	: > "$g"/log
	cat > "$g"/bin/grub-install <<-'EOF'
	#!/bin/sh
	echo "grub-install $*" >> /grub-test/log
	[ ! -e /grub-test/fail ] || { echo "grub-install: error: $(cat /grub-test/fail)" >&2; exit 1; }
	for a; do case $a in --efi-directory=*) esp=${a#*=} ;; esac; done
	if [ -n "${esp:-}" ]; then
		if grep -q 'iocharset=utf8' /grub-test/fstab; then
			echo "grub-install: error: failed to make directory: $esp/EFI/alpine" >&2
			exit 1
		fi
		echo grub-2.16 > "$esp"/EFI/alpine/grub$GFWA.efi
	fi
	EOF
	printf '#!/bin/sh\necho "%s $*" >> /grub-test/log\n' mount > "$g"/bin/mount
	printf '#!/bin/sh\necho "%s $*" >> /grub-test/log\n' umount > "$g"/bin/umount
	chmod +x "$g"/bin/*
}
grub_run() {
	rc=0
	out=$(PATH="$g/bin:$PATH" GFWA=$gfwa CERVINO_MOUNTS="$g"/mounts \
		CERVINO_FSTAB="$g"/fstab CERVINO_SYS="$g"/sys "$grub" 2>&1) || rc=$?
}
grub_fail() {
	fail "$1" "$2; grub-install exited with $rc:
$(printf '%s\n' "$out" | tail -n 8)
It ran: $(cat "$g"/log)"
}

# A UEFI sys install, its ESP at /boot/efi mounted with iocharset=utf8 and a
# GRUB 2.14 fallback loader in EFI/BOOT, next to another system's.
t_grub_efi() {
	desc="grub-install installs GRUB again on a UEFI system, fixing iocharset=utf8"
	grub_setup
	mkdir -p /usr/lib/grub/"$gtarget" /boot/efi/EFI/alpine /boot/efi/EFI/BOOT /boot/efi/EFI/other
	echo grub-2.14 > /boot/efi/EFI/alpine/grub"$gfwa".efi
	echo grub-2.14 > /boot/efi/EFI/BOOT/BOOT"$(echo "$gfwa" | tr '[:lower:]' '[:upper:]')".EFI
	echo windows > /boot/efi/EFI/other/boot"$gfwa".efi
	echo '/dev/vda1 /boot/efi vfat rw,relatime,iocharset=utf8 0 0' > "$g"/mounts
	printf '%s\n' 'UUID=1234-ABCD	/	ext4	rw,relatime 0 1' \
		'UUID=ABCD-1234	/boot/efi	vfat	rw,relatime,fmask=0022,iocharset=utf8,errors=remount-ro 0 2' \
		> "$g"/fstab
	cp "$g"/fstab "$g"/fstab.orig
	grub_run
	[ "$rc" = 0 ] || { grub_fail "$desc" "it failed"; return 1; }
	[ "$(grep -c "^grub-install --target=$gtarget --efi-directory=/boot/efi --bootloader-id=alpine --boot-directory=/boot --no-nvram\$" "$g"/log)" = 2 ] ||
		{ grub_fail "$desc" "it did not run grub-install for $gtarget twice (before and after the fix)"; return 1; }
	grep -q '^umount /boot/efi$' "$g"/log && grep -q '^mount /boot/efi$' "$g"/log ||
		{ grub_fail "$desc" "it did not mount /boot/efi again"; return 1; }
	grep -q '^UUID=ABCD-1234 /boot/efi vfat rw,relatime,fmask=0022,iocharset=ascii,utf8,errors=remount-ro 0 2$' "$g"/fstab &&
		grep -q '^UUID=1234-ABCD	/	ext4	rw,relatime 0 1$' "$g"/fstab ||
		{ grub_fail "$desc" "fstab not fixed as it should be:
$(cat "$g"/fstab)"; return 1; }
	cmp -s "$g"/fstab.orig "$g"/fstab.cervino-grub ||
		{ grub_fail "$desc" "the old fstab was not kept"; return 1; }
	grep -q grub-2.16 /boot/efi/EFI/BOOT/BOOT"$(echo "$gfwa" | tr '[:lower:]' '[:upper:]')".EFI ||
		{ grub_fail "$desc" "the GRUB fallback loader was not updated"; return 1; }
	grep -q windows /boot/efi/EFI/other/boot"$gfwa".efi ||
		{ grub_fail "$desc" "another system's loader was changed"; return 1; }
	pass "$desc"
}

# A BIOS sys install on a RAID 1 of two disks' second partitions.
t_grub_bios() {
	desc="grub-install installs GRUB again on each disk of a BIOS system"
	grub_setup
	mkdir -p /usr/lib/grub/i386-pc /boot/grub/i386-pc
	: > /boot/grub/i386-pc/core.img
	echo '/dev/md0 / ext4 rw,relatime 0 0' > "$g"/mounts
	b=$g/sys/devices/block
	mkdir -p "$b"/sda/sda2 "$b"/sdb/sdb2 "$b"/md0/slaves
	: > "$b"/sda/sda2/partition
	: > "$b"/sdb/sdb2/partition
	for p in sda/sda2 sdb/sdb2 md0; do ln -s "$b"/$p "$g"/sys/class/block/"${p##*/}"; done
	ln -s "$b"/sda/sda2 "$b"/md0/slaves/sda2
	ln -s "$b"/sdb/sdb2 "$b"/md0/slaves/sdb2
	grub_run
	[ "$rc" = 0 ] || { grub_fail "$desc" "it failed"; return 1; }
	[ "$(cat "$g"/log)" = "grub-install --boot-directory=/boot --target=i386-pc /dev/sda
grub-install --boot-directory=/boot --target=i386-pc /dev/sdb" ] ||
		{ grub_fail "$desc" "it did not install GRUB on /dev/sda and /dev/sdb"; return 1; }
	pass "$desc"
}

# No GRUB (an atomic install: a FAT /boot/efi, no GRUB modules or loader).
t_grub_none() {
	desc="grub-install does nothing on a system without GRUB"
	grub_setup
	mkdir -p /boot/efi/EFI/Linux
	echo '/dev/vda1 /boot/efi vfat rw 0 0' > "$g"/mounts
	grub_run
	[ "$rc" = 0 ] && [ ! -s "$g"/log ] && [ -z "$out" ] ||
		{ grub_fail "$desc" "it did something"; return 1; }
	pass "$desc"
}

# grub-install failing for another reason: an error, and fstab left alone.
t_grub_error() {
	desc="grub-install reports a failure it cannot fix"
	grub_setup
	mkdir -p /usr/lib/grub/"$gtarget" /boot/efi/EFI/alpine
	echo grub-2.14 > /boot/efi/EFI/alpine/grub"$gfwa".efi
	echo '/dev/vda1 /boot/efi vfat rw 0 0' > "$g"/mounts
	echo 'UUID=ABCD-1234 /boot/efi vfat rw 0 2' > "$g"/fstab
	echo 'disk full' > "$g"/fail
	grub_run
	[ "$rc" != 0 ] || { grub_fail "$desc" "it did not fail"; return 1; }
	printf '%s\n' "$out" | grep -q 'disk full' &&
		printf '%s\n' "$out" | grep -q 'the system may not start' ||
		{ grub_fail "$desc" "it did not say what failed"; return 1; }
	[ ! -e "$g"/fstab.cervino-grub ] || { grub_fail "$desc" "it changed fstab"; return 1; }
	pass "$desc"
}

# in_container current|older|grub PACKAGE
in_container() {
	tar -xzf "$2" -C / usr/sbin/update-alpine && [ -x /usr/sbin/update-alpine ] || {
		fail "update-alpine in the package" "$2 has no executable usr/sbin/update-alpine"
		exit 1
	}
	case $1 in
	current)
		t_current || true ;;
	older)
		setup_cervino || {
			fail "Stand-in cervino-desktop installed from a local repo" "setting it up failed"
			exit 1
		}
		# A stand-in for the GRUB reinstall, which the upgrade must run.
		mkdir -p "${grub%/*}"
		printf '#!/bin/sh\n: > /grub-install-ran\n' > "$grub"
		chmod +x "$grub"
		t_unpublished && t_offer && t_upgrade || true ;;
	grub)
		tar -xzf "$2" -C / "${grub#/}" && [ -x "$grub" ] || {
			fail "grub-install in the package" "$2 has no executable $grub"
			exit 1
		}
		t_grub_efi || true
		t_grub_bios || true
		t_grub_none || true
		t_grub_error || true ;;
	esac
	exit "$failed"
}

# On the host.

die() {
	echo "update-test.sh: $*" >&2
	exit 1
}

host_main() {
	repo=${1:?usage: ci/update-test.sh REPO_DIR}
	set -- "$repo"/v*/*/cervino-desktop-[0-9]*.apk
	[ -f "$1" ] || die "no cervino-desktop package in $repo"
	pkg=$(realpath "$1")
	branch=${1#"$repo"/}
	branch=${branch%%/*}
	minor=${branch#*.}
	runtime=${CONTAINER:-}
	if [ -z "$runtime" ]; then
		if command -v podman > /dev/null; then runtime=podman; else runtime=docker; fi
	fi

	# shellcheck source=ci/alpine-image.sh
	. "$(dirname "$(realpath "$0")")"/alpine-image.sh
	total=0
	# in_alpine RELEASE MODE: runs this script in an alpine:RELEASE container.
	in_alpine() {
		echo "== Alpine $1 =="
		rc=0
		image=$(alpine_image "$runtime" "$1") || die "could not pull Alpine's $1 image"
		"$runtime" run --rm --security-opt label=disable \
			-v "$(realpath "$0")":/update-test.sh:ro -v "$pkg":/cervino-desktop.apk:ro \
			"$image" \
			sh -c "$(alpine_upgrade "$1") && exec sh /update-test.sh --in-container $2 /cervino-desktop.apk" ||
			rc=$?
		total=$((total + rc))
		echo
	}
	release=${branch#v}
	in_alpine "$release" current
	in_alpine "$release" grub
	if [ "$minor" -gt 0 ]; then
		in_alpine "${release%.*}.$((minor - 1))" older
	else
		echo "No release before $release to upgrade from"
	fi
	echo "update-alpine tests failed: $total"
	exit "$total"
}

if [ "${1:-}" = --in-container ]; then
	shift
	in_container "$@"
fi
host_main "$@"
