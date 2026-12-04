#!/usr/bin/env bash
#
# ci/vm-test.sh ISO [PACKAGES]
#
# Tests the ISO end to end in QEMU/KVM, driven over the serial console, in
# the boots README.md (Prebuilt ISOs) describes: install (as an atomic or a
# sys install, $INSTALL_MODE, on an encrypted disk with $ENCRYPT), packages
# (adds the build's packages the image leaves out, from PACKAGES, the
# build's out/repo; default: repo next to the ISO), test and, for atomic
# installs, upgrade (ci/guest/upgrade.sh).
#
# Exits non-zero if any boot or any test fails. The serial console
# output of each boot is streamed to stdout and kept in $WORKDIR/<stage>.log.
#
# The guest gets test/ and ci/guest/, and the packages in pkgs/, as a tar
# archive on a second virtual disk, /dev/vdb.
#
# An atomic install needs UEFI, so its VM has OVMF, with variables kept
# across its boots in $WORKDIR/efivars.fd (the boot entries the install
# makes, the one-time BootNext of an update), and is a q35 machine: on
# QEMU's default i440fx, OVMF leaves the PIIX IDE bus so that the kernel
# never finds the CD drive on it. A sys install's has the default machine
# and BIOS.
#
# An aarch64 ISO (the arm64 target's, *-aarch64.iso) runs on an aarch64
# host, in QEMU's virt machine with AAVMF, UEFI's only firmware there, for
# both install modes. The CD drive is on virtio-scsi (the machine has no
# IDE), the serial console is ttyAMA0, and the display a virtio GPU (the
# machine has none of its own).
#
# An encrypted install (atomic only) is given its passphrase, $passphrase
# below, on the serial console: at the install, where setup-disk asks for
# it, and at each boot after, where the initramfs's disk-passphrase does
# (cervino-desktop's passphrase-prompt, which draws on the VM's display,
# writes its prompt on the serial console too).
#
# Environment overrides:
#   INSTALL_MODE  atomic or sys, setup-disk's -m (default: atomic)
#   ENCRYPT     1 to encrypt the disk, setup-disk's -e (default: not)
#   WORKDIR     disk image, logs etc. (default: ./vm-test)
#   VM_MEMORY   guest RAM; the live system runs from RAM (default: 8G)
#   VM_CPUS     guest CPUs (default: all host CPUs)
#   OVMF_CODE, OVMF_VARS  OVMF's (or AAVMF's) firmware and variable store
#               templates (default: found in /usr/share)

set -euo pipefail
export LC_ALL=C

ISO=${1:?usage: $0 ISO [PACKAGES]}
PACKAGES=${2:-$(dirname "$ISO")/repo}
REPO=$(dirname "$(dirname "$(realpath "$0")")")
WORKDIR=$(realpath -m "${WORKDIR:-./vm-test}")
VM_MEMORY=${VM_MEMORY:-8G}
VM_CPUS=${VM_CPUS:-$(nproc)}
INSTALL_MODE=${INSTALL_MODE:-atomic}
ENCRYPT=${ENCRYPT:-}
passphrase=cervino-ci

die() { echo "error: $*" >&2; exit 1; }

case $INSTALL_MODE in atomic | sys) ;; *) die "INSTALL_MODE must be atomic or sys" ;; esac
case $ENCRYPT in "" | 0) ENCRYPT= ;; 1) ;; *) die "ENCRYPT must be 1 or empty" ;; esac
[[ -z $ENCRYPT || $INSTALL_MODE == atomic ]] || die "ENCRYPT needs an atomic install"

arch=x86_64
[[ $ISO == *-aarch64.iso ]] && arch=aarch64

qemu_pid=
vm_user=root
tee_pid=
cleanup() {
	[[ -n $qemu_pid ]] && kill "$qemu_pid" 2>/dev/null
	[[ -n $tee_pid ]] && kill "$tee_pid" 2>/dev/null
	return 0
}
trap cleanup EXIT

# vm_start NAME [QEMU ARGS...]: boots the VM with its serial console on a
# pair of FIFOs; output goes to $WORKDIR/NAME.log, input through fd 3.
vm_start() {
	vm=$1
	shift
	log=$WORKDIR/$vm.log
	mark=0
	rm -f "$WORKDIR"/serial.in "$WORKDIR"/serial.out
	mkfifo "$WORKDIR"/serial.in "$WORKDIR"/serial.out
	: > "$log"

	echo ">>> [$vm] starting VM"
	qemu-system-"$arch" \
		-enable-kvm -cpu host -m "$VM_MEMORY" -smp "$VM_CPUS" \
		-display none -monitor none \
		-serial pipe:"$WORKDIR"/serial \
		-nic user,model=virtio-net-pci \
		-drive file="$WORKDIR"/disk.qcow2,if=virtio,format=qcow2 \
		-drive file="$WORKDIR"/share.tar,if=virtio,format=raw,readonly=on \
		-audiodev none,id=snd0 -device intel-hda -device hda-output,audiodev=snd0 \
		-device virtio-serial -chardev null,id=vdagent \
		-device virtserialport,chardev=vdagent,name=com.redhat.spice.0 \
		"${firmware[@]}" "$@" &
	qemu_pid=$!
	tee "$log" < "$WORKDIR"/serial.out &
	tee_pid=$!
	exec 3<>"$WORKDIR"/serial.in
	[[ -z $ENCRYPT || $vm == install ]] || unlock
}

# unlock: gives the initramfs the encrypted disk's passphrase, once it asks:
# passphrase-prompt's prompt (on the serial console as well as the screen),
# or disk-passphrase's own, when there is no framebuffer to draw on.
unlock() {
	wait_for 'Enter the passphrase to start the system: |Enter passphrase for [^ ]*: ' 600
	echo
	echo ">>> [$vm] unlocking the disk"
	send "$passphrase"
}

# vm_stop: powers the VM off and waits for QEMU to exit.
vm_stop() {
	echo ">>> [$vm] powering off"
	# The test boot is logged in as tester, who needs doas.
	# From ~, which localmount kills processes in: the console is hung up
	# before the shutdown runlevel, which must still switch to an update
	# (its output is lost).
	if [[ $vm_user == root ]]; then send poweroff; else send "doas poweroff"; fi
	local end=$((SECONDS + 300))
	while kill -0 "$qemu_pid" 2>/dev/null; do
		((SECONDS < end)) || {
			echo ">>> [$vm] did not power off; killing QEMU"
			kill "$qemu_pid"
		}
		sleep 2
	done
	wait "$qemu_pid" || true
	wait "$tee_pid" || true
	qemu_pid= tee_pid=
	exec 3>&-
}

send() { printf '%s\r' "$*" >&3; }

# wait_for REGEX SECONDS: waits for console output after the previous match
# to match the extended regex, and leaves the matched text in $match.
wait_for() {
	local re=$1 end=$((SECONDS + $2)) hit
	while ((SECONDS < end)); do
		hit=$(tail -c +$((mark + 1)) "$log" | grep -aEob -m1 -- "$re" | head -n1) || true
		if [[ -n $hit ]]; then
			match=${hit#*:}
			mark=$((mark + ${hit%%:*} + ${#match}))
			return 0
		fi
		kill -0 "$qemu_pid" 2>/dev/null || die "[$vm] VM exited while waiting for /$re/"
		sleep 2
	done
	die "[$vm] timed out after $2s waiting for /$re/"
}

# vm_run USER COMMAND SECONDS: logs in as USER (with an empty password) on
# the serial console, runs the command there and sets $rc to its exit status.
vm_run() {
	vm_send "$1" "$2"
	vm_wait "$3"
}

# vm_send USER COMMAND: vm_run's first half, which logs in and starts the
# command; vm_wait SECONDS, its second, which waits for its exit status.
vm_send() {
	wait_for 'login: ' 1200
	vm_user=$1
	send "$1"
	# bash's prompt (cervino-terminal's, once packages.sh has added it) has
	# colour sequences after the ~.
	wait_for '~('$'\e''\[[0-9;]*m)*[#$] ' 120
	# The marker is printed with printf so that the echoed command line
	# cannot match it.
	send "$2; printf '@@RC=%s@@\\n' \$?"
}

vm_wait() {
	wait_for '@@RC=[0-9]+@@' "$1"
	rc=${match//[!0-9]/}
	echo
	echo ">>> [$vm] exit status $rc"
}

unpack_share='rm -rf /tmp/ci && mkdir /tmp/ci && tar -xf /dev/vdb -C /tmp/ci'

command -v qemu-system-"$arch" >/dev/null || die "need qemu-system-$arch"
command -v xorriso >/dev/null || die "need xorriso"
[[ -r /dev/kvm && -w /dev/kvm ]] || die "need access to /dev/kvm"
[[ $(uname -m) == "$arch" ]] || die "an $arch ISO needs an $arch host, for KVM"

firmware=()
uefi=
[[ $INSTALL_MODE == atomic || $arch == aarch64 ]] && uefi=1
if [[ -n $uefi && $arch == aarch64 ]]; then
	for f in /usr/share/AAVMF/AAVMF_CODE.fd /usr/share/qemu-efi-aarch64/QEMU_EFI.fd \
		/usr/share/edk2/aarch64/QEMU_EFI-pflash.raw /usr/share/qemu/edk2-aarch64-code.fd; do
		[[ -n ${OVMF_CODE:-} ]] || [[ ! -f $f ]] || OVMF_CODE=$f
	done
	[[ -f ${OVMF_CODE:-} ]] || die "need AAVMF (qemu-efi-aarch64), or OVMF_CODE and OVMF_VARS"
	if [[ -z ${OVMF_VARS:-} ]]; then
		case $OVMF_CODE in
		*/QEMU_EFI-pflash.raw) OVMF_VARS=${OVMF_CODE%/*}/vars-template-pflash.raw ;;
		*/QEMU_EFI.fd) OVMF_VARS=/usr/share/AAVMF/AAVMF_VARS.fd ;;
		*) OVMF_VARS=${OVMF_CODE/CODE/VARS} OVMF_VARS=${OVMF_VARS/-code./-vars.} ;;
		esac
	fi
	[[ -f $OVMF_VARS ]] || die "no AAVMF variable store next to $OVMF_CODE; set OVMF_VARS"
elif [[ -n $uefi ]]; then
	for f in /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd \
		/usr/share/edk2/ovmf/OVMF_CODE.fd /usr/share/qemu/ovmf-x86_64-code.bin; do
		[[ -n ${OVMF_CODE:-} ]] || [[ ! -f $f ]] || OVMF_CODE=$f
	done
	[[ -f ${OVMF_CODE:-} ]] || die "need OVMF (the ovmf package), or OVMF_CODE and OVMF_VARS"
	OVMF_VARS=${OVMF_VARS:-${OVMF_CODE/CODE/VARS}}
	OVMF_VARS=${OVMF_VARS/-code./-vars.}
	[[ -f $OVMF_VARS ]] || die "no OVMF variable store next to $OVMF_CODE; set OVMF_VARS"
fi

mkdir -p "$WORKDIR"
rm -f "$WORKDIR"/*.log "$WORKDIR"/disk.qcow2 "$WORKDIR"/efivars.fd
if [[ -n $uefi ]]; then
	cp "$OVMF_VARS" "$WORKDIR"/efivars.fd
	chmod u+w "$WORKDIR"/efivars.fd
	# AAVMF's flash devices are 64 MiB, which some distributions' files
	# are not padded to.
	if [[ $arch == aarch64 ]]; then
		cp "$OVMF_CODE" "$WORKDIR"/efi-code.fd
		chmod u+w "$WORKDIR"/efi-code.fd
		truncate -s 64M "$WORKDIR"/efi-code.fd "$WORKDIR"/efivars.fd
		OVMF_CODE=$WORKDIR/efi-code.fd
	fi
	machine=q35
	[[ $arch == aarch64 ]] && machine=virt,gic-version=host
	# shellcheck disable=SC2054 # commas are QEMU's
	firmware=(-machine "$machine"
		-drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE"
		-drive if=pflash,format=raw,file="$WORKDIR"/efivars.fd)
fi
if [[ $arch == aarch64 ]]; then
	firmware+=(-device virtio-gpu-pci -device virtio-scsi-pci)
	console=ttyAMA0
else
	console=ttyS0
fi
qemu-img create -q -f qcow2 "$WORKDIR"/disk.qcow2 32G
rm -rf "$WORKDIR"/pkgs
mkdir "$WORKDIR"/pkgs
for p in cervino-gstreamer cervino-terminal cervino-upnp; do
	find "$PACKAGES" -path "*/$arch/$p-[0-9]*.apk" -exec cp {} "$WORKDIR"/pkgs/ \;
	[[ -n $(ls "$WORKDIR"/pkgs/"$p"-* 2>/dev/null) ]] || die "no $arch $p package in $PACKAGES"
done
tar -C "$REPO" -cf "$WORKDIR"/share.tar --owner=0 --group=0 \
	test ci/guest
tar -C "$WORKDIR" -rf "$WORKDIR"/share.tar --owner=0 --group=0 pkgs

# The ISO's boot loaders have no serial console, so boot its kernel and
# initramfs directly (through OVMF, as UEFI would, for an atomic install),
# with its own command line plus a serial console; the initramfs still finds
# and boots from the ISO in the CD drive as usual. The aarch64 ISO has only
# GRUB, whose linux line has the kernel's path first.
if [[ $arch == aarch64 ]]; then
	bootcfg=/boot/grub/grub.cfg
	# shellcheck disable=SC2054 # commas are QEMU's
	cdrom=(-drive file="$ISO",if=none,id=cd,media=cdrom,readonly=on
		-device scsi-cd,drive=cd)
else
	bootcfg=/boot/syslinux/syslinux.cfg
	cdrom=(-cdrom "$ISO")
fi
xorriso -osirrox on -indev "$ISO" \
	-extract /boot/vmlinuz-lts "$WORKDIR"/vmlinuz-lts \
	-extract /boot/initramfs-lts "$WORKDIR"/initramfs-lts \
	-extract "$bootcfg" "$WORKDIR"/boot.cfg 2>/dev/null
chmod u+w "$WORKDIR"/vmlinuz-lts "$WORKDIR"/initramfs-lts "$WORKDIR"/boot.cfg
cmdline=$(awk '$1 == "APPEND" { $1 = ""; print; exit }
	$1 == "linux" { $1 = $2 = ""; print; exit }' "$WORKDIR"/boot.cfg)
[[ -n $cmdline ]] || die "no kernel command line in the ISO's $bootcfg"

vm_start install "${cdrom[@]}" \
	-kernel "$WORKDIR"/vmlinuz-lts -initrd "$WORKDIR"/initramfs-lts \
	-append "$cmdline console=$console,115200"
vm_send root "$unpack_share && /tmp/ci/ci/guest/install.sh $INSTALL_MODE${ENCRYPT:+ $passphrase}"
# setup-disk asks for an encrypted disk's passphrase, twice, after the
# other questions (answered by install.sh's answer file), unless the
# install fails before.
if [[ -n $ENCRYPT ]]; then
	wait_for 'Passphrase for the disk\? \(will not echo\)|@@RC=[0-9]+@@' 3600
fi
if [[ -n $ENCRYPT && $match == @@* ]]; then
	rc=${match//[!0-9]/}
	echo
	echo ">>> [$vm] exit status $rc, before the passphrase was asked for"
else
	if [[ -n $ENCRYPT ]]; then
		send "$passphrase"
		wait_for 'Passphrase for the disk\? \(again\)' 60
		send "$passphrase"
	fi
	vm_wait 3600
fi
vm_stop
((rc == 0)) || die "installing with setup-alpine failed"

# The installed system's root is locked, so log in as the user created
# during the install, whom install.sh lets log in and use doas without a
# password.
vm_start packages
vm_run tester "doas sh -c '$unpack_share && /tmp/ci/ci/guest/packages.sh $INSTALL_MODE'" 1200
vm_stop
((rc == 0)) || die "adding the packages the image leaves out failed"

vm_start test
vm_run tester "doas sh -c '$unpack_share && /tmp/ci/ci/guest/test.sh $INSTALL_MODE'" 1500
vm_stop
((rc == 0)) || die "$rc test(s) failed"
echo ">>> All OS feature tests passed"

[[ $INSTALL_MODE == atomic ]] || exit 0

# Updating the atomic install: an update is staged, the shutdown switches to
# it, a rollback goes back, and an update that does not start is dropped.
for step in stage check rollback fallback; do
	vm_start "upgrade-$step"
	vm_run tester "doas sh -c '$unpack_share && /tmp/ci/ci/guest/upgrade.sh $step'" 1200
	vm_stop
	((rc == 0)) || die "updating the atomic install failed at: $step"
done
echo ">>> Atomic update and rollback passed"
