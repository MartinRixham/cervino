# shellcheck shell=sh
# Sourced (POSIX sh): Alpine's container image for a release.
#
# Docker Hub's alpine:<release> lags a new release by days. Until it is
# there, a container starts from alpine:latest (the release before) and
# runs "$(alpine_upgrade RELEASE)" first to move to RELEASE.

# alpine_image RUNTIME RELEASE [PLATFORM]: pulls the image for RELEASE
# (3.25, ...) and prints its name.
alpine_image() {
	_alpine_img=docker.io/library/alpine:$2
	# shellcheck disable=SC2086 # no --platform without one
	if ! "$1" pull --quiet ${3:+--platform "$3"} "$_alpine_img" > /dev/null 2>&1; then
		echo ">>> Docker Hub has no alpine:$2 yet: using alpine:latest, upgraded to $2" >&2
		_alpine_img=docker.io/library/alpine:latest
		# shellcheck disable=SC2086
		"$1" pull --quiet ${3:+--platform "$3"} "$_alpine_img" > /dev/null || return
	fi
	echo "$_alpine_img"
}

# alpine_upgrade RELEASE: prints a command, for a container's sh (as root),
# that upgrades it to RELEASE if its image is of another.
alpine_upgrade() {
	printf '%s' "case \$(cat /etc/alpine-release) in $1.*) ;; *)
	sed -i -E 's#/v[0-9]+\\.[0-9]+/#/v$1/#' /etc/apk/repositories &&
	apk upgrade --quiet --update --available ;; esac"
}
