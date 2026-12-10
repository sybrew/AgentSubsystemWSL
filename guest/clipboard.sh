#!/bin/bash
# SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
# SPDX-License-Identifier: MIT

# Convert a WSLg clipboard bitmap without retaining screenshots or unbounded input.
set -euo pipefail
umask 077
export WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-wayland-0}"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/mnt/wslg/runtime-dir}"
[[ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]] || exit 0
tmp=$(mktemp -d)
trap 'rm -f -- "$tmp/bmp" "$tmp/png"; rmdir -- "$tmp"' EXIT
trap 'exit 0' TERM INT
last=

while sleep 1; do
	[[ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]] || exit 0
	types=$(timeout 3 wl-paste --list-types 2>/dev/null) || continue
	grep -qx 'image/bmp' <<<"$types" || continue

	if grep -qx 'image/png' <<<"$types"; then continue; fi

	if (ulimit -f 65536; timeout 10 wl-paste --type image/bmp >"$tmp/bmp") 2>/dev/null; then
		sum=$(sha256sum "$tmp/bmp")

		if [[ "$sum" != "$last" ]] &&
			(ulimit -f 65536; timeout 15 convert -limit memory 64MiB -limit map 128MiB -limit disk 128MiB "bmp:$tmp/bmp" "png:$tmp/png") 2>/dev/null &&
			timeout 5 wl-copy --type image/png < "$tmp/png"; then
			last=$sum
		fi
	fi
	rm -f -- "$tmp/bmp" "$tmp/png"
done
